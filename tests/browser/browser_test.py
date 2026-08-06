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
import os
import re
import sys
from contextlib import contextmanager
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
    downloads: int = 0
    max_repeat: int = 0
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
            # Downloads muessen angenommen werden, damit sie ueberhaupt als
            # Ereignis auftauchen — sonst bleibt ein unerwuenschter Download
            # unsichtbar statt aufzufallen.
            accept_downloads=True,
        )
        self.page = self.ctx.new_page()
        self._console = []
        self._warnings = []
        self._failed = []
        self._navs = []
        self._downloads = []
        self._requests = []
        self.page.on("download", lambda d: self._downloads.append(d.suggested_filename))
        self.page.on("request", lambda r: self._requests.append(r.url))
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
        self._downloads = []
        self._requests = []

    # -- Prüfungen ------------------------------------------------------------
    def visit(self, name, path, min_text=120, min_elements=25, expect_text=None,
              wait=None, allow_failed=(), screenshot=False, expect_login=False,
              expect_map=False, allow_console=()):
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

        res.console = [c for c in self._console
                       if not any(a in c for a in allow_console)]
        res.warnings = list(self._warnings)

        # Eine Seite, die sich immer wieder selbst neu laedt, sieht bei einer
        # Momentaufnahme voellig normal aus. Erkennbar ist sie nur daran, dass
        # der Hauptrahmen mehrfach navigiert.
        res.navigations = len(self._navs)
        if res.navigations > 2:
            res.ok = False
            res.notes.append(f"RELOADSCHLEIFE: {res.navigations} Navigationen")

        # Eine Seite darf beim blossen Aufrufen nichts herunterladen. Passiert
        # das doch, wird meist eine Fehlerantwort irgendwo eingebettet, deren
        # Inhaltstyp der Browser nicht darstellen kann.
        if self._downloads:
            res.ok = False
            res.downloads = len(self._downloads)
            res.notes.append(
                f"DOWNLOAD ausgeloest: {len(self._downloads)}x "
                f"{sorted(set(self._downloads))[:3]}")

        # Anfragensturm: dieselbe Adresse immer wieder. Das ist der Abdruck
        # einer Schleife, die keine Navigation ausloest und deshalb von der
        # Zaehlung oben nicht erfasst wird.
        if self._requests:
            from collections import Counter
            # BBOX/WIDTH/HEIGHT wechseln bei jedem Zeichnen — fuer die
            # Erkennung sind sie zu entfernen, sonst wirkt jede Anfrage neu.
            norm = Counter(re.sub(r"[?&](BBOX|WIDTH|HEIGHT)=[^&]*", "", u)
                           for u in self._requests)
            url, n = norm.most_common(1)[0]
            res.max_repeat = n
            if n > 15:
                res.ok = False
                res.notes.append(f"ANFRAGENSTURM: {n}x {url[:70]}")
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

    # -- Bausteine für Abläufe ------------------------------------------------
    @contextmanager
    def step(self, name, url=""):
        """Eine Prüfung, die sich nicht auf "Seite aufrufen" reduzieren lässt.

        visit() deckt den Fall "Adresse aufrufen und nachsehen, ob etwas da
        ist" ab. Ein Ablauf über mehrere Seiten — Formular ausfüllen,
        abschicken, Ergebnis weiterverwenden — passt da nicht hinein. Diese
        Hülle zählt einen solchen Ablauf trotzdem wie jede andere Prüfung mit
        und fängt Ausnahmen ab, damit ein Fehlschlag den Rest nicht abwürgt.
        """
        res = Result(name=name, url=url or self.base)
        self._reset()
        try:
            yield res
        except Exception as exc:
            res.ok = False
            res.notes.append(f"Abbruch: {str(exc)[:180]}")
        res.console = list(self._console)
        res.failed_requests = list(self._failed)
        self.results.append(res)
        self._report(res)

    def frames_text(self):
        """Sichtbarer Text über alle Rahmen hinweg.

        Die Mapbender-Oberflächen bestehen aus mehreren iframes; ein
        inner_text() auf dem äußeren Dokument sieht davon nichts.
        """
        parts = []
        for frame in self.page.frames:
            try:
                parts.append(frame.inner_text("body"))
            except Exception:
                pass
        return "\n".join(parts)

    def visible_map_images(self, url_part=""):
        """Kartenbilder, die wirklich zu sehen sind.

        Ein <img> mit GetMap-Adresse beweist nichts: es kann leer geladen
        (naturalWidth 0) oder ausgeblendet sein. Gezählt wird nur, was
        tatsächlich Bildinhalt hat und im Fenster Platz einnimmt.
        """
        found = []
        for frame in self.page.frames:
            try:
                found += frame.evaluate(
                    "(part) => Array.from(document.querySelectorAll('img'))"
                    ".filter(i => /GetMap/i.test(i.src)"
                    " && (!part || i.src.indexOf(part) !== -1)"
                    " && i.naturalWidth > 200"
                    " && i.getBoundingClientRect().width > 200)"
                    ".map(i => i.src.slice(0, 120))", url_part)
            except Exception:
                pass
        return found

    # -- Anmeldung ------------------------------------------------------------
    def login(self, user=None, password=None):
        """Meldet sich über das echte Formular an — so wie ein Besucher."""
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
# ALLE Oberflaechen aus mapbender.gui — nicht nur die von GeoPortal.rlp.
#
# Die mitgelieferten Mapbender-Demo-Oberflaechen ("gui", "gui1", "wms_*", …)
# waren zuvor nicht im Test. Genau in einer davon trat die Endlosschleife auf,
# die der Auftraggeber gemeldet hat. Eine Oberflaeche, die ueber die Adresse
# erreichbar ist, gehoert in den Test — auch eine Demo-Oberflaeche.
GEOPORTAL_GUIS = [
    "Geoportal-RLP", "Geoportal-RLP_2019", "Geoportal-RLP_erwSuche2",
    "Administration", "Administration_DE", "PortalAdmin", "PortalAdmin_DE",
    "admin_metadata", "admin_wms_metadata", "admin_wfs_metadata",
    "admin_wmc_metadata", "admin_application_metadata", "admin_ows_scheduler",
    "admin1", "admin2_de", "admin2_en", "admin_de_services", "admin_en_services",
    "Owsproxy_csv",
]

# Demo-Oberflaechen aus dem Mapbender-Lieferumfang. Sie zeigen auf oeffentliche
# Demo-Dienste, von denen mehrere seit Jahren abgeschaltet sind. Erwartet wird
# hier nicht, dass eine Karte erscheint — wohl aber, dass die Oberflaeche sich
# nicht aufhaengt.
DEMO_GUIS = [
    "gui", "gui1", "gui2", "gui_digitize",
    "layout_with_map_and_toolbar", "service_container1", "service_container1_free",
    "template_openlayers", "template_print", "toolbox_jquery",
    "wms_africa", "wms_australia", "wms_europe", "wms_gdi_de",
    "wms_germany", "wms_north_america", "wms_worldwide",
]

GUIS = GEOPORTAL_GUIS + DEMO_GUIS

# Oberflaechen ohne Besitzer und ohne Gruppe. Mapbender leitet dafuer immer zur
# Anmeldung — auch fuer root. Das ist die Zugriffskontrolle, kein Fehler:
# install.bash installiert nur die _DE-Varianten, die englischen Gegenstuecke
# stammen aus den Mapbender-Beispieldaten und bekamen nie einen Besitzer.
GUIS_OHNE_BESITZER = ["PortalAdmin", "layout_with_map_and_toolbar"]

# Reine Dienst-Container: Eintraege in mapbender.gui ohne ein einziges
# gui_element. Sie buendeln Dienste und haben bewusst keine Oberflaeche.
GUIS_OHNE_OBERFLAECHE = ["service_container1", "service_container1_free"]

# In den Demo-Oberflaechen verweisen Elemente auf Dateien, die Mapbender 2.8
# nie ausgeliefert hat — im Originalbaum fehlen sie genauso. Bestandsfehler
# der Beispieldaten, nicht der Migration.
DEMO_FEHLENDE_DATEIEN = ("mod_meetingPoint.php", "frames/theme/default/style.css")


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
        if gui in GUIS_OHNE_OBERFLAECHE:
            t.visit(f"GUI {gui} (Dienst-Container)",
                    f"/mapbender/frames/index.php?gui_id={gui}",
                    min_text=0, min_elements=0)
            continue
        if gui in GUIS_OHNE_BESITZER:
            t.visit(f"GUI {gui} (ohne Besitzer)",
                    f"/mapbender/frames/index.php?gui_id={gui}",
                    min_text=400, expect_login=True)
            continue
        if not logged_in and gui not in MAP_GUIS:
            t.visit(f"GUI {gui}", f"/mapbender/frames/index.php?gui_id={gui}",
                    min_text=400, expect_login=True)
            continue
        # Die Oberflächen bauen sich über JavaScript auf; 800 Zeichen sichtbarer
        # Text ist die Untergrenze für ein bedienbares Fenster.
        demo = gui in DEMO_GUIS
        t.visit(f"GUI {gui}",
                f"/mapbender/frames/index.php?gui_id={gui}",
                # Manche Demo-Oberflaechen zeigen bewusst fast nichts
                # (toolbox_jquery ist eine reine Themen-Vorschau).
                min_text=5 if demo else 150,
                min_elements=3 if demo else 25,
                screenshot=not demo,
                # Die Demo-Dienste sind teils abgeschaltet — ein fehlendes
                # Kartenbild ist dort kein Fehler unserer Installation.
                allow_failed=(("ERR_BLOCKED_BY_ORB", "ERR_NAME_NOT_RESOLVED",
                               "ERR_CONNECTION", "ERR_CERT", "ERR_TIMED_OUT")
                              + DEMO_FEHLENDE_DATEIEN) if demo else (),
                # Zu den oben geduldeten 404ern gehoert je eine
                # Konsolenmeldung. Sie nennt die Datei nicht, deshalb laesst
                # sie sich nur pauschal fuer die Demo-Oberflaechen dulden.
                allow_console=("Failed to load resource",) if demo else (),
                expect_map=(gui in ("Geoportal-RLP", "Geoportal-RLP_2019")))


def group_authenticated(t):
    print("\n--- Angemeldeter Bereich ---")
    t.visit("Startseite (angemeldet)", "/", min_text=300, expect_text="root", screenshot=True)
    t.visit("Profil aendern",          "/change-profile/", min_text=200)
    t.visit("Dienstabonnement",        "/service_abo/",    min_text=80)


# =============================================================================
#  Dienst registrieren und die Kette bis zur Karte pruefen
# =============================================================================
# Derselbe oeffentliche Dienst wie in tests/ows_test.sh, damit beide Tests an
# derselben Quelle haengen und nicht an zweien.
WMS_TEST_URL = ("https://sgx.geodatenzentrum.de/wms_topplus_open"
                "?SERVICE=WMS&REQUEST=GetCapabilities&VERSION=1.3.0")
WMS_TEST_TITLE = "TopPlusOpen"
WMS_TEST_HOST = "sgx.geodatenzentrum.de"
REGISTRIER_GUI = "Geoportal-RLP"

WFS_TEST_URL = ("https://sgx.geodatenzentrum.de/wfs_vg250"
                "?SERVICE=WFS&REQUEST=GetCapabilities&VERSION=2.0.0")
WFS_TEST_TITLE = "Verwaltungsgebiete"
WFS_TEST_FEATURETYPE = "vg250:vg250_lan"

# Das Formular haengt an der Verwaltungsoberflaeche; ohne guiID/elementID
# weist Mapbender den Aufruf ab und zeigt die Anmeldung.
CAPABILITIES_FORM = ("/mapbender/php/mod_loadCapabilities.php"
                     "?&guiID=Administration_DE&elementID=loadWMS")
WFS_CAPABILITIES_FORM = ("/mapbender/php/mod_loadWFSCapabilities.php"
                         "?&guiID=Administration_DE&elementID=loadWFS")


def group_dienste(t):
    """Einen WMS im Browser registrieren und ihn bis zur Karte verfolgen.

    Die HTTP- und OWS-Tests registrieren ueber die Befehlszeile
    (registerOwsCli.php). Das prueft die Auswertung der Capabilities, nicht
    aber den Weg, den ein Betreiber tatsaechlich geht: Formular ausfuellen,
    abschicken, und danach den Dienst in der Karte wiederfinden.

    Genau in diesem Weg lag der zuletzt gemeldete Fehler: der Knopf
    "Karte anzeigen" in den Metadaten zeigte auf die abgeschaltete
    TYPO3-Seite /portal/karten.html und endete auf "Die angefragte Seite
    scheint nicht zu existieren".

    Die wms_id des angelegten Dienstes wird in die Datei
    <shots>/registrierte_dienste.txt geschrieben; tests/browser/run.sh raeumt
    danach auf. Ohne das sammelt jeder Lauf einen weiteren Dienst an, und
    mehrfach registrierte Dienste machen die Karte weiss (siehe ows_test.sh).
    """
    print("\n--- Dienst registrieren und in der Karte pruefen ---")
    B = t.base
    wms_id = None
    layer_url = None

    with t.step("Registrierungsformular erreichbar", B + CAPABILITIES_FORM) as res:
        t.page.goto(B + CAPABILITIES_FORM, wait_until="domcontentloaded", timeout=60000)
        t.page.wait_for_timeout(2000)
        if t.page.query_selector("select[name='guiList']") is None:
            res.ok = False
            res.notes.append("kein Formular — Anmeldung nicht durchgereicht?")
        else:
            res.notes.append("Formular vorhanden")

    if not t.results[-1].ok:
        print("  Registrierung uebersprungen — ohne Formular geht es nicht weiter")
        return

    with t.step("WMS ueber das Formular registriert", WMS_TEST_URL) as res:
        t.page.select_option("select[name='guiList']", REGISTRIER_GUI)
        t.page.fill("input[name='xml_file']", WMS_TEST_URL)
        t.page.click("input[name='loadCap']")
        # Capabilities holen, auswerten und alle Layer schreiben dauert.
        t.page.wait_for_timeout(35000)
        body = t.frames_text()
        res.text_len = len(body.strip())
        treffer = re.search(r"\bid:\s*(\d+)", body)
        if treffer:
            wms_id = treffer.group(1)
            res.notes.append(f"wms_id={wms_id}")
            if t.shots:
                # Aufraeumliste fuer run.sh
                with open(f"{t.shots}/registrierte_dienste.txt", "a") as fh:
                    fh.write("wms:" + wms_id + "\n")
        else:
            res.ok = False
            res.notes.append("keine wms_id in der Antwort")
        if WMS_TEST_TITLE not in body:
            res.ok = False
            res.notes.append(f"Titel {WMS_TEST_TITLE!r} fehlt in der Antwort")

    if not wms_id:
        print("  Weitere Pruefungen uebersprungen — kein Dienst angelegt")
        return

    meta = (f"/mapbender/php/mod_showMetadata.php"
            f"?languageCode=de&resource=wms&layout=tabs&id={wms_id}")
    t.visit("Metadaten des neuen Dienstes", meta,
            min_text=200, expect_text=WMS_TEST_TITLE)

    with t.step("Knopf 'Karte anzeigen' zeigt auf eine gueltige Adresse", B + meta) as res:
        # Der Knopf oeffnet ein neues Fenster per window.open(...). Geprueft
        # wird die Adresse selbst — ein Popup laesst sich schlechter
        # nachvollziehen als der Aufruf, den es ausloest.
        onclick = t.page.evaluate(
            "() => { const b = Array.from(document.querySelectorAll('button'))"
            ".find(x => /Karte anzeigen|Show map/i.test(x.textContent));"
            " return b ? b.getAttribute('onclick') : null; }")
        if not onclick:
            res.ok = False
            res.notes.append("Knopf 'Karte anzeigen' fehlt")
        else:
            treffer = re.search(r'window\.open\("([^"]+)"', onclick)
            layer_url = treffer.group(1) if treffer else None
            if not layer_url:
                res.ok = False
                res.notes.append("keine Adresse im Knopf")
            elif "karten.html" in layer_url:
                res.ok = False
                res.notes.append(f"zeigt auf die abgeschaltete TYPO3-Seite: {layer_url}")
            elif "LAYER[id]" not in layer_url:
                res.ok = False
                res.notes.append(f"ohne Ebenenkennung: {layer_url}")
            else:
                res.notes.append(layer_url.replace(B, ""))

    if not layer_url:
        return

    with t.step("'Karte anzeigen' laedt den Dienst wirklich", layer_url) as res:
        resp = t.page.goto(layer_url, wait_until="domcontentloaded", timeout=90000)
        if resp and resp.status >= 400:
            res.ok = False
            res.notes.append(f"HTTP {resp.status}")
        # Der Kartenclient baut sich ueber mehrere Rahmen und Anfragen auf.
        t.page.wait_for_timeout(15000)
        body = t.frames_text()
        res.text_len = len(body.strip())
        fehler = ERROR_TEXTS.search(body)
        if fehler:
            res.ok = False
            res.notes.append(f"Fehlertext: {fehler.group(0)!r}")
        if WMS_TEST_TITLE not in body:
            res.ok = False
            res.notes.append(f"{WMS_TEST_TITLE!r} steht nicht im Ebenenbaum")
        bilder = t.visible_map_images(WMS_TEST_HOST)
        if not bilder:
            res.ok = False
            res.notes.append("kein sichtbares Kartenbild des neuen Dienstes")
        else:
            res.notes.append(f"{len(bilder)} Kartenbild(er) vom Dienst")
        if t.shots:
            try:
                t.page.screenshot(path=f"{t.shots}/Karte_anzeigen.png")
            except Exception:
                pass

    group_wfs(t)


def group_wfs(t):
    """WFS registrieren und die Downloadwege daran pruefen.

    Der Downloadweg lief auf drei Fehler hintereinander: die Capabilities des
    ganzen Dienstes endeten in HTTP 500 (wfs.php las eine Zeichenkette wie ein
    Feld), die REST-Schnittstelle brach mit "Attempt to assign property on
    null" ab, und danach lief sie in "Allowed memory size exhausted".
    Alle drei sind nur zu sehen, wenn man den Weg wirklich geht.
    """
    print("\n--- WFS registrieren und herunterladen ---")
    B = t.base
    wfs_id = None

    with t.step("WFS ueber das Formular registriert", WFS_TEST_URL) as res:
        t.page.goto(B + WFS_CAPABILITIES_FORM, wait_until="domcontentloaded", timeout=60000)
        t.page.wait_for_timeout(2000)
        if t.page.query_selector("select[name='guiList']") is None:
            res.ok = False
            res.notes.append("kein Formular — Anmeldung nicht durchgereicht?")
        else:
            t.page.select_option("select[name='guiList']", REGISTRIER_GUI)
            t.page.fill("input[name='xml_file']", WFS_TEST_URL)
            t.page.click("input[name='loadCap']")
            t.page.wait_for_timeout(35000)
            body = t.frames_text()
            res.text_len = len(body.strip())
            treffer = re.search(r"\bid:\s*(\d+)", body)
            if treffer:
                wfs_id = treffer.group(1)
                res.notes.append(f"wfs_id={wfs_id}")
                if t.shots:
                    with open(f"{t.shots}/registrierte_dienste.txt", "a") as fh:
                        fh.write("wfs:" + wfs_id + "\n")
            else:
                res.ok = False
                res.notes.append("keine wfs_id in der Antwort")
            if WFS_TEST_TITLE not in body:
                res.ok = False
                res.notes.append(f"Titel {WFS_TEST_TITLE!r} fehlt in der Antwort")

    if not wfs_id:
        print("  Downloadpruefungen uebersprungen — kein WFS angelegt")
        return

    caps = f"/mapbender/php/wfs.php?WFS_ID={wfs_id}&REQUEST=GetCapabilities&SERVICE=WFS&VERSION=2.0.0"
    with t.step("Capabilities des ganzen WFS ueber den Portal-Proxy", B + caps) as res:
        antwort = t.page.request.get(B + caps, timeout=90000)
        koerper = antwort.text()
        res.text_len = len(koerper)
        if antwort.status != 200:
            res.ok = False
            res.notes.append(f"HTTP {antwort.status}")
        elif "WFS_Capabilities" not in koerper:
            res.ok = False
            res.notes.append("keine Capabilities im Ergebnis")
        else:
            res.notes.append(f"{len(koerper)} Zeichen Capabilities")

    liste = f"/mapbender/php/mod_linkedDataProxy.php?api={wfs_id}/collections&f=json"
    with t.step("Downloadschnittstelle: Liste der Sammlungen", B + liste) as res:
        antwort = t.page.request.get(B + liste, timeout=120000)
        koerper = antwort.text()
        res.text_len = len(koerper)
        if antwort.status != 200:
            res.ok = False
            res.notes.append(f"HTTP {antwort.status}")
        elif WFS_TEST_FEATURETYPE not in koerper:
            res.ok = False
            res.notes.append(f"{WFS_TEST_FEATURETYPE!r} fehlt in der Liste")
        else:
            res.notes.append("Sammlungen aufgelistet")

    geojson = (f"/mapbender/php/mod_linkedDataProxy.php"
               f"?api={wfs_id}/collections/{WFS_TEST_FEATURETYPE}&f=json")
    with t.step("Downloadschnittstelle: GeoJSON abholen", B + geojson) as res:
        # Der Abruf holt echte Geometrien und dauert entsprechend.
        antwort = t.page.request.get(B + geojson, timeout=180000)
        koerper = antwort.text()
        res.text_len = len(koerper)
        if antwort.status != 200:
            res.ok = False
            res.notes.append(f"HTTP {antwort.status}")
            return
        try:
            daten = json.loads(koerper)
        except ValueError:
            res.ok = False
            res.notes.append("Antwort ist kein JSON")
            return
        merkmale = daten.get("features")
        if not merkmale:
            res.ok = False
            res.notes.append("GeoJSON ohne features")
        else:
            mit_geometrie = [m for m in merkmale if m.get("geometry")]
            if not mit_geometrie:
                res.ok = False
                res.notes.append(f"{len(merkmale)} features, aber keine Geometrie")
            else:
                res.notes.append(
                    f"{len(merkmale)} features, {len(koerper)//1024} KiB")


def group_search(t):
    """Die Suche wirklich bedienen — nicht nur die Seite aufrufen.

    Der frühere Test rief "/search/?keywords=Wald" auf und zählte Text. Das
    bestand auch dann, als die Suche gar nichts fand: die Trefferliste wird
    per POST nachgeladen, und das Gerüst drumherum ist immer da.

    Deshalb wird jetzt in das echte Suchfeld getippt und geprüft, dass
    anschließend eine Trefferzahl größer null erscheint.
    """
    print("\n--- Suche mit echter Eingabe ---")
    t.visit("Suchseite", "/search/", min_text=200, screenshot=True)

    res = Result(name="Suche liefert Treffer", url=f"{t.base}/search/")
    t._reset()
    try:
        t.page.fill("#geoportal-search-field", "Verwaltungsgebiete")
        t.page.keyboard.press("Enter")
        t.page.wait_for_timeout(8000)
        body = t.page.inner_text("body")
        # Die Ergebnisliste zeigt je Ressourcentyp "Name (Anzahl)".
        zahlen = [int(n) for n in re.findall(r"\((\d+)\)", body)]
        treffer = max(zahlen) if zahlen else 0
        res.text_len = len(body.strip())
        if treffer > 0:
            res.notes.append(f"{treffer} Treffer")
        else:
            res.ok = False
            res.notes.append("0 Treffer — Katalog leer oder Suchadresse falsch")
        t.page.screenshot(path=f"{t.shots}/Suchtreffer.png") if t.shots else None
    except Exception as exc:
        res.ok = False
        res.notes.append(f"Suchfeld nicht bedienbar: {str(exc)[:120]}")
    t.results.append(res)
    t._report(res)


def group_anmeldung(t):
    """Die Fehlerwege der Anmeldung — sie waren alle blanko.

    class_user.php schrieb ihre Fehlermeldungen mit `->{__type} = ...`. Das
    war bis PHP 7 eine unbekannte Konstante, die stillschweigend zur
    Zeichenkette "__type" wurde; seit PHP 8 ist es ein Fatal. Damit endete
    JEDE fehlgeschlagene Anmeldung — falsches Passwort, unbekannter Name,
    nicht aktiviertes Konto — in einer leeren Seite mit HTTP 500 statt in
    einer Meldung. Der erfolgreiche Fall lief daran vorbei, deshalb fiel es
    nie auf.
    """
    print("\n--- Anmeldung: die Fehlerwege ---")
    faelle = [
        ("falsches Passwort", "root", "ganzSicherFalsch1!"),
        ("unbekannter Name", "gibtesnicht4711", "ganzSicherFalsch1!"),
    ]
    for name, benutzer, passwort in faelle:
        with t.step(f"Anmeldung mit {name} meldet den Fehler",
                    f"{t.base}/login/") as res:
            t.page.goto(f"{t.base}/logout/", wait_until="domcontentloaded", timeout=60000)
            t.page.wait_for_timeout(800)
            t.page.goto(f"{t.base}/login/", wait_until="domcontentloaded", timeout=60000)
            t.page.wait_for_timeout(800)
            t.page.fill("input[name='name']", benutzer)
            t.page.fill("input[name='password']", passwort)
            t.page.click("input[type='submit'], button[type='submit']")
            t.page.wait_for_load_state("domcontentloaded", timeout=60000)
            t.page.wait_for_timeout(2500)
            text = t.page.inner_text("body")
            res.text_len = len(text.strip())
            if "/logout/" in t.page.content():
                res.ok = False
                res.notes.append("angemeldet, obwohl die Zugangsdaten falsch sind")
            # Die 500-Seite des Portals traegt diese Ueberschrift.
            if "Wartungsarbeiten" in text or "Maintenance ongoing" in text:
                res.ok = False
                res.notes.append("Fehlerseite statt Meldung (PHP-Fatal?)")
            elif re.search(r"fehlgeschlagen|failed|nicht aktiv|not active", text, re.I):
                res.notes.append("Meldung erscheint")
            else:
                res.ok = False
                res.notes.append("weder Meldung noch Fehlerseite — Seite blanko?")


def group_zeit(t):
    """Die Zeitdimension (WMS-T) — das Uhrensymbol im Ebenenbaum.

    mod_transformTimeDimension.php kennt zwei Schreibweisen fuer den
    Zeitbereich: eine Liste einzelner Zeitpunkte und ein Intervall
    Start/Ende/Schritt. `$endTime` wurde aber nur fuer das Intervall gesetzt.
    Bei einer Werteliste — so liefern es etwa die Radarschleifen des DWD —
    lief `$endTime->format()` auf null und der Aufruf endete in HTTP 500.

    Geprueft wird ohne registrierten Dienst, mit beiden Schreibweisen direkt
    gegen die Schnittstelle.
    """
    print("\n--- Zeitdimension (WMS-T) ---")
    # Mehr als $maxEntries (200) Eintraege — nur dann nimmt die Schnittstelle
    # den Zweig, in dem $endTime fehlte. Mit einer kurzen Liste liefe der Test
    # an der reparierten Stelle vorbei.
    liste = ",".join(f"2026-08-{1 + m // 288:02d}T{(m // 12) % 24:02d}:{(m % 12) * 5:02d}:30.000Z"
                     for m in range(0, 300))
    intervall = "2026-07-26T21:55:00.000Z/2026-08-06T09:06:00.000Z/PT1M"
    faelle = [
        ("Werteliste, default=current", liste, "default=current"),
        ("Intervall, default=current", intervall, "default=current"),
        ("Intervall, auf das Raster einrasten", intervall,
         "operation=snapToGrid&userValue=2026-08-05T12:00:30Z"),
    ]
    for name, extent, abfrage in faelle:
        adresse = f"{t.base}/mapbender/php/mod_transformTimeDimension.php?{abfrage}"
        with t.step(f"Zeitdimension: {name}", adresse) as res:
            antwort = t.page.request.post(adresse, form={"extent": extent}, timeout=60000)
            koerper = antwort.text()
            res.text_len = len(koerper)
            if antwort.status != 200:
                res.ok = False
                res.notes.append(f"HTTP {antwort.status}")
                continue
            try:
                daten = json.loads(koerper)
            except ValueError:
                res.ok = False
                res.notes.append(f"kein JSON: {koerper[:80]!r}")
                continue
            eintraege = daten.get("data") or []
            if not eintraege:
                res.ok = False
                res.notes.append("Antwort ohne Zeitpunkte")
            elif (daten.get("result") or {}).get("error"):
                res.ok = False
                res.notes.append(f"Fehler gemeldet: {daten['result'].get('message')}")
            else:
                erster = eintraege[0]
                res.notes.append(str(erster.get("start") or erster.get("value"))[:32])


GROUPS = {
    "portal": group_portal,
    "guis": group_guis,
    "search": group_search,
    "anmeldung": group_anmeldung,
    "zeit": group_zeit,
}

# Gruppen, die eine Anmeldung voraussetzen und deshalb erst nach dem
# Anmeldeschritt laufen. Ueber --only sind sie trotzdem einzeln aufrufbar;
# dann meldet sich der Test vorher selbst an.
GROUPS_ANGEMELDET = {
    "dienste": group_dienste,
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

    gewaehlt = args.only or list(GROUPS) + list(GROUPS_ANGEMELDET)
    offen = [n for n in gewaehlt if n in GROUPS]
    angemeldet = [n for n in gewaehlt if n in GROUPS_ANGEMELDET]
    unbekannt = [n for n in gewaehlt if n not in GROUPS and n not in GROUPS_ANGEMELDET]
    if unbekannt:
        parser.error(f"unbekannte Gruppe(n): {', '.join(unbekannt)}")

    t = BrowserTester(args.base, shots=args.shots)
    try:
        for name in offen:
            GROUPS[name](t)

        if not args.no_login:
            if t.login():
                group_authenticated(t)
                print("\n--- Oberflaechen als angemeldeter Nutzer ---")
                group_guis(t, logged_in=True)
                # Zuletzt, weil hier ein zusaetzlicher Dienst in
                # Geoportal-RLP landet: die Oberflaechenpruefungen sollen den
                # Zustand vorher sehen.
                for name in angemeldet:
                    GROUPS_ANGEMELDET[name](t)
            else:
                print("  Anmeldung fehlgeschlagen — angemeldete Pruefungen uebersprungen")
        elif angemeldet:
            print("  --no-login schliesst die angemeldeten Gruppen aus: "
                  + ", ".join(angemeldet))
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
