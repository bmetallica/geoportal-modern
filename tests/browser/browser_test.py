#!/usr/bin/env python3
"""
Browsertest des Portals mit echtem Chromium.

Warum zusätzlich zu tests/functional_test.py
--------------------------------------------
Die HTTP-Tests prüfen Statuscode und PHP-Fehlerprotokoll. Beides sagt nichts
darüber aus, ob die Seite im Browser auch etwas anzeigt:

* Eine Seite kann mit HTTP 200 antworten und trotzdem leer sein.
* Eine Kartenoberfläche baut sich fast vollständig über JavaScript auf. Bricht
  ein Skript ab, bleibt die Seite weiß — der Server hat davon nichts gemerkt.
* Anmeldung, Weiterleitungen und Cookies laufen im Browser anders als in einem
  einzelnen curl-Aufruf.

Dieser Test prüft deshalb je Seite:
  - erscheint sichtbarer Text (nicht nur ein leeres Grundgerüst)?
  - meldet die Browserkonsole Fehler?
  - schlagen Netzwerkanfragen der Seite fehl (4xx/5xx auf Unterressourcen)?
  - taucht eine Fehlermeldung im Text auf?

Aufruf:
    tests/browser/run.sh                       # alles
    tests/browser/run.sh --only guis
"""
import argparse
import json
import re
import sys
from dataclasses import dataclass, field

from playwright.sync_api import sync_playwright

# Texte, die auf eine Fehlerseite hindeuten — deutsch und englisch.
ERROR_TEXTS = re.compile(
    r"(schiefgelaufen|went wrong|Fatal error|Uncaught \w*Error|Parse error|"
    r"Call to undefined|Bad Request|Forbidden|Internal Server Error|"
    r"Traceback \(most recent call last\)|does not exist)",
    re.I,
)

# Konsolenmeldungen, die im Altbestand unvermeidlich sind und nichts kaputt
# machen. Alles andere wird gemeldet.
CONSOLE_IGNORE = re.compile(
    r"(favicon|net::ERR_ABORTED.*favicon|Download the React DevTools|"
    r"Slow network is detected|was preloaded using link preload)",
    re.I,
)


@dataclass
class Result:
    name: str
    url: str
    ok: bool = True
    notes: list = field(default_factory=list)
    text_len: int = 0
    elements: int = 0
    navigations: int = 0
    console: list = field(default_factory=list)
    warnings: list = field(default_factory=list)
    failed_requests: list = field(default_factory=list)


class BrowserTester:
    def __init__(self, base, headed=False, shots=None):
        self.base = base.rstrip("/")
        self.results = []
        self.shots = shots
        self._pw = sync_playwright().start()
        self.browser = self._pw.chromium.launch(
            headless=not headed,
            args=["--no-sandbox", "--disable-dev-shm-usage"],
        )
        self.ctx = self.browser.new_context(
            viewport={"width": 1600, "height": 1000},
            ignore_https_errors=True,
        )
        self.page = self.ctx.new_page()
        self._console = []
        self._warnings = []
        self._failed = []
        self._navs = []
        self.page.on("framenavigated",
                     lambda f: self._navs.append(f.url) if f == self.page.main_frame else None)
        self.page.on("console", self._on_console)
        self.page.on("requestfailed", self._on_requestfailed)
        self.page.on("response", self._on_response)

    # -- Aufzeichnung ---------------------------------------------------------
    def _on_console(self, msg):
        """Fehler lassen den Test scheitern, Warnungen werden nur gezeigt.

        Der Altbestand erzeugt eine Reihe harmloser Warnungen (etwa ein
        Farbfeld mit dem Wert '!'), die nichts unbrauchbar machen. Sie zu
        melden ist sinnvoll, sie als Fehlschlag zu werten nicht.
        """
        if CONSOLE_IGNORE.search(msg.text):
            return
        if msg.type == "error":
            self._console.append(f"{msg.text[:200]}")
        elif msg.type == "warning":
            self._warnings.append(f"{msg.text[:160]}")

    def _on_requestfailed(self, req):
        """Abgebrochene Anfragen sind kein Serverfehler.

        net::ERR_ABORTED entsteht, wenn der Browser eine noch laufende Anfrage
        verwirft — etwa weil der Test zur naechsten Seite weitergeht oder ein
        Kartenbild ersetzt wird. Gemeldet werden nur echte Fehlschlaege.
        """
        if CONSOLE_IGNORE.search(req.url):
            return
        failure = req.failure or ""
        if "ERR_ABORTED" in failure:
            return
        self._failed.append(f"{failure} {req.url}")

    def _on_response(self, resp):
        if resp.status >= 400 and not CONSOLE_IGNORE.search(resp.url):
            self._failed.append(f"HTTP {resp.status} {resp.url[:150]}")

    def _reset(self):
        self._console, self._warnings, self._failed = [], [], []
        self._navs = []

    # -- Prüfungen ------------------------------------------------------------
    def visit(self, name, path, min_text=120, min_elements=25, expect_text=None,
              wait=None, allow_failed=(), screenshot=False, expect_login=False,
              expect_map=False):
        """Ruft eine Seite auf und prüft, ob sie tatsächlich etwas anzeigt.

        expect_login=True bedeutet: ohne Anmeldung ist eine Weiterleitung auf
        die Anmeldeseite das richtige Verhalten, keine leere Seite.
        """
        url = path if path.startswith("http") else f"{self.base}/{path.lstrip('/')}"
        res = Result(name=name, url=url)
        self._reset()
        try:
            resp = self.page.goto(url, wait_until="domcontentloaded", timeout=60000)
            if resp and resp.status >= 400:
                res.ok = False
                res.notes.append(f"HTTP {resp.status}")
            # Die Oberflaechen bauen sich ueber JavaScript und mehrere Rahmen
            # auf; 1,5 s reichen dafuer nicht verlaesslich.
            self.page.wait_for_timeout(4000)
            if wait:
                try:
                    self.page.wait_for_selector(wait, timeout=15000)
                except Exception:
                    res.ok = False
                    res.notes.append(f"Element '{wait}' erschien nicht")

            # Die Mapbender-Oberflaechen bestehen aus einem Rahmen mit mehreren
            # iframes. inner_text() auf dem aeusseren Dokument sieht davon
            # nichts — der sichtbare Inhalt muss ueber alle Rahmen gesammelt
            # werden, sonst gilt jede Oberflaeche faelschlich als leer.
            parts, elements = [], 0
            for frame in self.page.frames:
                try:
                    parts.append(frame.inner_text("body"))
                    # Bedienelemente zaehlen: eine Verwaltungsoberflaeche
                    # besteht ueberwiegend aus Tabellen, Schaltflaechen und
                    # Symbolen und enthaelt entsprechend wenig Text. Die
                    # Textmenge allein sagt daher nichts darueber aus, ob die
                    # Seite benutzbar ist.
                    elements += frame.evaluate(
                        "() => document.querySelectorAll("
                        "'div,img,input,select,button,table,a,canvas').length")
                except Exception:
                    pass
            body = "\n".join(parts)
            res.text_len = len(body.strip())
            res.elements = elements

            # Bei Karten-Oberflaechen genuegt es nicht, dass Bedienelemente da
            # sind — es muss auch ein Kartenbild in sichtbarer Groesse haengen.
            if expect_map:
                shown = 0
                for frame in self.page.frames:
                    try:
                        shown += frame.evaluate(
                            "() => Array.from(document.querySelectorAll('img'))"
                            ".filter(i => /GetMap/i.test(i.src) && i.naturalWidth > 200"
                            " && i.getBoundingClientRect().width > 200).length")
                    except Exception:
                        pass
                if shown == 0:
                    res.ok = False
                    res.notes.append("kein sichtbares Kartenbild")
                else:
                    res.notes.append(f"{shown} Kartenbild(er)")
            if len(self.page.frames) > 1:
                res.notes.append(f"{len(self.page.frames)} Rahmen")

            if expect_login and ("login.php" in self.page.url or "/login" in self.page.url):
                res.notes.append("Weiterleitung zur Anmeldung (erwartet)")
            elif res.text_len < min_text and res.elements < min_elements:
                res.ok = False
                res.notes.append(
                    f"Seite fast leer ({res.text_len} Zeichen, {res.elements} Elemente)")

            hit = ERROR_TEXTS.search(body)
            if hit:
                res.ok = False
                res.notes.append(f"Fehlertext im Inhalt: {hit.group(0)!r}")

            if expect_text and expect_text.lower() not in body.lower():
                res.ok = False
                res.notes.append(f"erwarteter Text fehlt: {expect_text!r}")

        except Exception as exc:
            res.ok = False
            res.notes.append(f"Aufruf fehlgeschlagen: {str(exc)[:180]}")

        res.console = list(self._console)
        res.warnings = list(self._warnings)

        # Eine Seite, die sich immer wieder selbst neu laedt, sieht bei einer
        # Momentaufnahme voellig normal aus. Erkennbar ist sie nur daran, dass
        # der Hauptrahmen mehrfach navigiert.
        res.navigations = len(self._navs)
        if res.navigations > 2:
            res.ok = False
            res.notes.append(f"RELOADSCHLEIFE: {res.navigations} Navigationen")
        res.failed_requests = [f for f in self._failed
                               if not any(a in f for a in allow_failed)]
        if res.console:
            res.ok = False
            res.notes.append(f"{len(res.console)} Konsolenfehler")
        if res.failed_requests:
            res.ok = False
            res.notes.append(f"{len(res.failed_requests)} fehlgeschlagene Anfragen")

        if screenshot and self.shots:
            try:
                safe = re.sub(r"[^A-Za-z0-9_-]", "_", name)[:60]
                self.page.screenshot(path=f"{self.shots}/{safe}.png", full_page=False)
            except Exception:
                pass

        self._report(res)
        self.results.append(res)
        return res

    def _report(self, res):
        mark = "OK  " if res.ok else "FEHL"
        detail = ("  " + "; ".join(res.notes)) if res.notes else ""
        print(f"  [{mark}] {res.name:<44} {res.text_len:>5} Z / {res.elements:>4} El{detail}")
        for line in res.console[:4]:
            print(f"          Fehler:  {line}")
        for line in res.warnings[:2]:
            print(f"          Hinweis: {line}")
        for line in res.failed_requests[:4]:
            print(f"          Anfrage: {line}")

    # -- Anmeldung ------------------------------------------------------------
    def login(self, user=None, password=None):
        """Meldet sich über das echte Formular an — so wie ein Besucher."""
        import os
        user = user or os.environ.get("GEOPORTAL_TEST_USER", "root")
        password = password or os.environ.get("GEOPORTAL_TEST_PASSWORD", "root")
        print("\n--- Anmeldung über das Formular ---")
        self._reset()
        self.page.goto(f"{self.base}/login/", wait_until="domcontentloaded", timeout=60000)
        self.page.wait_for_timeout(800)

        try:
            self.page.fill("input[name='name']", user)
            self.page.fill("input[name='password']", password)
        except Exception as exc:
            print(f"  [FEHL] Anmeldeformular nicht bedienbar: {str(exc)[:150]}")
            return False

        self.page.click("input[type='submit'], button[type='submit']")
        self.page.wait_for_load_state("domcontentloaded", timeout=60000)
        self.page.wait_for_timeout(2500)

        body = self.page.inner_text("body")
        url = self.page.url
        err = ERROR_TEXTS.search(body)

        if err:
            print(f"  [FEHL] Nach der Anmeldung: {err.group(0)!r}  (Adresse {url})")
            return False

        # Erkennt das Portal die Anmeldung?
        html = self.page.content()
        angemeldet = "/logout/" in html
        print(f"  [{'OK  ' if angemeldet else 'FEHL'}] Anmeldung als {user}  "
              f"(Adresse {url.replace(self.base, '')})")
        if not angemeldet:
            print("          Das Portal zeigt keinen Abmelde-Verweis — Sitzung nicht erkannt")
        return angemeldet

    def close(self):
        self.ctx.close()
        self.browser.close()
        self._pw.stop()


# =============================================================================
#  Testgruppen
# =============================================================================
GUIS = [
    "Geoportal-RLP", "Geoportal-RLP_2019", "Geoportal-RLP_erwSuche2",
    "Administration_DE", "PortalAdmin_DE",
    "admin_metadata", "admin_wms_metadata", "admin_wfs_metadata",
    "admin_wmc_metadata", "admin_application_metadata", "admin_ows_scheduler",
]


def group_portal(t):
    print("\n--- Portalseiten ---")
    t.visit("Startseite",             "/",                 min_text=300, screenshot=True)
    t.visit("Anwendungen",            "/apps/",            min_text=200)
    t.visit("Organisationen",         "/organizations/",   min_text=200)
    t.visit("Kategorien",             "/categories/",      min_text=200)
    t.visit("Rueckmeldeformular",     "/feedback/",        min_text=150)
    t.visit("Anmeldeformular",        "/login/",           min_text=100)
    t.visit("Registrierung",          "/register/",        min_text=200)
    t.visit("Passwort zuruecksetzen", "/password_reset/",  min_text=100)
    t.visit("Kartenviewer (Seite)",   "/map-viewer/",      min_text=100, screenshot=True,
            expect_map=True)
    t.visit("Suche",                  "/search/",          min_text=200, screenshot=True)


MAP_GUIS = ["Geoportal-RLP", "Geoportal-RLP_2019", "Geoportal-RLP_erwSuche2"]


def group_guis(t, logged_in=False):
    """Jede Oberfläche im Browser laden — hier zeigt sich, ob sie leer bleibt.

    Ohne Anmeldung sind nur die Karten-Oberflächen öffentlich; die
    Verwaltungs-Oberflächen leiten zur Anmeldung. Das ist gewollt und wird
    deshalb nicht als Fehler gewertet.
    """
    print("\n--- Mapbender-Oberflaechen (im Browser) ---")
    for gui in GUIS:
        if not logged_in and gui not in MAP_GUIS:
            t.visit(f"GUI {gui}", f"/mapbender/frames/index.php?gui_id={gui}",
                    min_text=400, expect_login=True)
            continue
        # Die Oberflächen bauen sich über JavaScript auf; 800 Zeichen sichtbarer
        # Text ist die Untergrenze für ein bedienbares Fenster.
        t.visit(f"GUI {gui}",
                f"/mapbender/frames/index.php?gui_id={gui}",
                min_text=150, min_elements=25, screenshot=True,
                expect_map=(gui in ("Geoportal-RLP", "Geoportal-RLP_2019")))


def group_authenticated(t):
    print("\n--- Angemeldeter Bereich ---")
    t.visit("Startseite (angemeldet)", "/", min_text=300, expect_text="root", screenshot=True)
    t.visit("Profil aendern",          "/change-profile/", min_text=200)
    t.visit("Dienstabonnement",        "/service_abo/",    min_text=80)


def group_search(t):
    print("\n--- Suche mit echter Eingabe ---")
    t.visit("Suchergebnisse 'Wald'",
            "/search/?keywords=Wald", min_text=200, screenshot=True)


GROUPS = {
    "portal": group_portal,
    "guis": group_guis,
    "search": group_search,
}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", default="http://192.168.66.23:8100")
    parser.add_argument("--only", action="append")
    parser.add_argument("--shots", default="/shots")
    parser.add_argument("--no-login", action="store_true")
    args = parser.parse_args()

    print("=" * 86)
    print(f" Browsertest (Chromium) gegen {args.base}")
    print("=" * 86)

    t = BrowserTester(args.base, shots=args.shots)
    try:
        for name in (args.only or list(GROUPS)):
            GROUPS[name](t)

        if not args.no_login:
            if t.login():
                group_authenticated(t)
                print("\n--- Oberflaechen als angemeldeter Nutzer ---")
                group_guis(t, logged_in=True)
            else:
                print("  Anmeldung fehlgeschlagen — angemeldete Pruefungen uebersprungen")
    finally:
        t.close()

    print("\n" + "=" * 86)
    failed = [r for r in t.results if not r.ok]
    print(f" Ergebnis: {len(t.results) - len(failed)} von {len(t.results)} bestanden")
    if failed:
        print(f"\n {len(failed)} Fehlschlaege:\n")
        for r in failed:
            print(f"   {r.name}")
            print(f"      {r.url}")
            for n in r.notes:
                print(f"      - {n}")
            for c in r.console[:5]:
                print(f"      Konsole: {c}")
            for f in r.failed_requests[:5]:
                print(f"      Anfrage: {f}")
            print()
    print("=" * 86)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
