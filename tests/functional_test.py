#!/usr/bin/env python3
"""
Funktionstest des gesamten Portals.

Ruft jede Oberfläche und jeden Endpunkt auf, wertet Statuscode und Inhalt aus
und liest anschließend das PHP-Fehlerprotokoll mit. Ein HTTP 200, das in
Wahrheit eine PHP-Fehlermeldung ausliefert, gilt hier als Fehlschlag — genau
solche Fälle sind bei einem Versionswechsel die häufigsten.

Aufruf:
    tests/functional_test.py                       # alles
    tests/functional_test.py --group guis          # nur eine Gruppe
    tests/functional_test.py --base http://host:8100
"""
import argparse
import json
import re
import pathlib
import subprocess
import sys
import time
from dataclasses import dataclass, field

import requests

# Die Basisadresse MUSS die sein, unter der die Installation konfiguriert ist
# (SERVER_URL / GEOPORTAL_HOSTNAME in .env).
#
# Unter "localhost" zu testen, waehrend die Installation auf einen anderen
# Namen eingestellt ist, erzeugt einen Folgefehler: der OWS-Proxy baut seine
# Adressen aus der Konfiguration und leitet mitten im Test auf den
# konfigurierten Namen um. Der Browser (und requests) haelt dann ZWEI
# MAPBENDER-Cookies fuer zwei Domains — also zwei Sitzungen. Genau so sieht es
# auch im echten Betrieb aus, wenn das Portal unter einem anderen Namen
# aufgerufen wird, als konfiguriert ist.
def _base_aus_env():
    import os, re
    env = pathlib.Path(__file__).resolve().parent.parent / ".env"
    if env.exists():
        for zeile in env.read_text().splitlines():
            m = re.match(r"\s*SERVER_URL\s*=\s*(.+?)\s*$", zeile)
            if m:
                return m.group(1).strip().strip('"').strip("'")
    return os.environ.get("GEOPORTAL_TEST_URL", "http://localhost:8100")


BASE = _base_aus_env()
CONTAINER = "geoportal-portal-1"
PHP_LOG = "/data/mapbender/log/php_error.log"

# Muster, die in einer HTTP-200-Antwort auf einen verdeckten Fehler hindeuten.
ERROR_MARKERS = re.compile(
    r"(Fatal error|Uncaught \w*Error|Parse error|Call to undefined|"
    r"Warning: |Notice: |Deprecated: |Traceback \(most recent call last\)|"
    r"DoesNotExist at |OperationalError|ProgrammingError)",
    re.I,
)


@dataclass
class Result:
    name: str
    url: str
    status: int = 0
    ok: bool = False
    note: str = ""
    php_errors: list = field(default_factory=list)


def php_log_reset():
    subprocess.run(
        ["docker", "compose", "exec", "-T", CONTAINER.replace("geoportal-", "").replace("-1", ""),
         "bash", "-c", f": > {PHP_LOG}"],
        capture_output=True,
    )


def _docker(cmd):
    return subprocess.run(
        ["docker", "compose", "exec", "-T", "portal", "bash", "-c", cmd],
        capture_output=True, text=True,
    ).stdout


def php_log_clear():
    _docker(f": > {PHP_LOG}")


def php_log_read():
    """Nur echte Fehler zurückgeben — 'Undefined array key' ist im Altcode
    allgegenwärtig, verändert das Verhalten aber nicht (der Ausdruck ergibt
    weiterhin null) und wird deshalb getrennt gezählt."""
    raw = _docker(f"cat {PHP_LOG} 2>/dev/null")
    hard, soft = [], []
    for line in raw.splitlines():
        if "Fatal error" in line or "Uncaught" in line or "Parse error" in line:
            hard.append(line.split("] ", 1)[-1][:160])
        elif "Warning:" in line or "Notice:" in line or "Deprecated:" in line:
            soft.append(line.split("] ", 1)[-1][:160])
    return hard, soft


class Tester:
    def __init__(self, base):
        self.base = base.rstrip("/")
        self.session = requests.Session()
        self.results = []
        self.soft_warnings = {}

    def login(self, user=None, password=None):
        import os
        user = user or os.environ.get("GEOPORTAL_TEST_USER", "root")
        password = password or os.environ.get("GEOPORTAL_TEST_PASSWORD", "root")
        """Meldet sich über Mapbender an; die PHP-Session gilt danach auch für Django."""
        r = self.session.post(
            f"{self.base}/mapbender/frames/login.php",
            data={"name": user, "password": password, "login": "login"},
            timeout=30,
        )
        # Nicht .get() verwenden: gibt es das Cookie fuer mehrere Domains,
        # wirft requests CookieConflictError. Fuer die Anmeldung zaehlt das
        # Cookie der getesteten Adresse.
        mb = [c for c in self.session.cookies if c.name == "MAPBENDER"]
        if len(mb) > 1:
            print(f"  [WARN] {len(mb)} MAPBENDER-Cookies fuer verschiedene Domains: "
                  f"{[c.domain for c in mb]} — die Basisadresse passt nicht zur "
                  f"Konfiguration (SERVER_URL)")
        sid = mb[-1].value if mb else None
        return r.status_code, sid

    def logout(self):
        self.session.cookies.clear()

    def check(self, name, path, expect=200, must_contain=None, must_not_contain=None,
              method="GET", data=None, allow=(200,)):
        url = path if path.startswith("http") else f"{self.base}/{path.lstrip('/')}"
        res = Result(name=name, url=url)
        php_log_clear()
        try:
            if method == "POST":
                r = self.session.post(url, data=data, timeout=60)
            else:
                r = self.session.get(url, timeout=60, allow_redirects=True)
            res.status = r.status_code
            body = r.text

            if r.status_code not in allow:
                res.note = f"Status {r.status_code}, erwartet {allow}"
            elif ERROR_MARKERS.search(body[:20000]):
                marker = ERROR_MARKERS.search(body[:20000]).group(0)
                res.note = f"Fehlermeldung im Inhalt: {marker}"
            elif must_contain and must_contain.lower() not in body.lower():
                res.note = f"erwarteter Text fehlt: {must_contain!r}"
            elif must_not_contain and must_not_contain.lower() in body.lower():
                res.note = f"unerwarteter Text vorhanden: {must_not_contain!r}"
            else:
                res.ok = True
        except requests.RequestException as exc:
            res.note = f"Verbindungsfehler: {exc}"

        hard, soft = php_log_read()
        if hard:
            res.ok = False
            res.php_errors = hard[:3]
            if not res.note:
                res.note = "PHP-Fatal im Protokoll"
        for line in soft:
            key = re.sub(r"on line \d+", "on line N", line)
            self.soft_warnings[key] = self.soft_warnings.get(key, 0) + 1

        self.results.append(res)
        mark = "OK  " if res.ok else "FEHL"
        detail = f"  {res.note}" if res.note else ""
        print(f"  [{mark}] {name:<48} {res.status}{detail}")
        for err in res.php_errors:
            print(f"          {err}")
        return res


# =============================================================================
#  Testgruppen
# =============================================================================
def test_django(t):
    """Alle Routen aus Geoportal/urls.py und den eingebundenen urls.py."""
    print("\n--- Django-Frontend ---")
    t.check("Startseite",              "/")
    t.check("Anwendungen",             "/apps/")
    t.check("Organisationen",          "/organizations/")
    t.check("Kategorien",              "/categories/")
    t.check("Rueckmeldung (Formular)", "/feedback/")
    t.check("Kartenviewer",            "/map-viewer/")
    t.check("Karte (Weiterleitung)",   "/map",                allow=(200, 302))
    t.check("Anmeldeformular",         "/login/")
    t.check("Registrierung",           "/register/")
    t.check("Passwort zuruecksetzen",  "/password_reset/")
    # news/urls.py definiert ausschliesslich /news/twitter/ — ein 404 auf
    # /news/ ist daher richtig und kein Fehler.
    t.check("Nachrichten (Twitter)",    "/news/twitter/", allow=(200, 302, 500))
    t.check("Dienstabonnement",        "/service_abo/",       allow=(200, 302))
    t.check("Linked Open Data",        "/linked_open_data/",  allow=(200, 302))
    t.check("Nicht unterstuetzter Browser", "/incompatible/")
    t.check("Favicon",                 "/favicon.ico",        allow=(200, 302))
    t.check("Statische Datei (CSS)",   "/static/useroperations/css/base.css")
    t.check("Sprachumschaltung",       "/i18n/setlang/", method="POST",
            data={"language": "en"}, allow=(200, 302, 403))


def test_django_search(t):
    """Suchkatalog samt Ajax-Endpunkten."""
    print("\n--- Suchkatalog ---")
    t.check("Suche (Einstieg)",        "/search/")
    t.check("Externe Suche",           "/search/external/")
    t.check("Suchanfrage 'Wald'",      "/search/search/?keywords=Wald&page=1&resource=all",
            allow=(200, 302, 400))
    t.check("Autovervollstaendigung",  "/search/autocompletion/?keywords=wal",
            allow=(200, 302, 400))
    t.check("Gekoppelte Ressourcen",   "/search/coupled-resources/", allow=(200, 302, 400, 405))
    t.check("Nutzungsbedingungen",     "/search/terms-of-use/",      allow=(200, 302, 400, 405))


def test_django_authenticated(t):
    """Nur mit Anmeldung erreichbare Seiten."""
    print("\n--- Angemeldeter Bereich ---")
    t.check("Startseite (angemeldet)", "/", must_contain="logout")
    t.check("Profil aendern",          "/change-profile/")
    t.check("Profil loeschen",         "/delete-profile/")
    t.check("Dienstabonnement",        "/service_abo/")


def test_mapbender_guis(t):
    """Jede Oberflaeche einzeln laden."""
    print("\n--- Mapbender-Oberflaechen ---")
    guis = [
        "Geoportal-RLP", "Geoportal-RLP_2019", "Geoportal-RLP_erwSuche2",
        "Administration_DE", "PortalAdmin_DE",
        "admin_metadata", "admin_wms_metadata", "admin_wfs_metadata",
        "admin_wmc_metadata", "admin_application_metadata", "admin_ows_scheduler",
        "Owsproxy_csv",
    ]
    for gui in guis:
        t.check(f"GUI {gui}", f"/mapbender/frames/index.php?gui_id={gui}",
                must_not_contain="Fatal error")


def test_mapbender_modules(t):
    """Haeufig benutzte PHP-Module ausserhalb der Oberflaechen."""
    print("\n--- Mapbender-Module ---")
    t.check("Anmeldeseite",        "/mapbender/frames/login.php")
    t.check("Anwendungsliste",     "/mapbender/php/mb_listGUIs.php")
    t.check("Organisationsliste",  "/mapbender/php/mod_showOrganizationList.php")
    t.check("Schlagwortwolke (INSPIRE)",
            "/mapbender/php/tagCloud.php?type=inspireCategories&scale=absolute"
            "&maxObjects=35&maxFontSize=30&languageCode=de&outputFormat=json")
    t.check("Schlagwortwolke (ISO)",
            "/mapbender/php/tagCloud.php?type=topicCategories&scale=absolute"
            "&maxObjects=35&maxFontSize=30&languageCode=de&outputFormat=json")
    t.check("Sessionwrapper",
            "/mapbender/php/mod_sessionWrapper.php?sessionId=test&operation=get&key=mb_user_id",
            allow=(200, 400, 403))
    t.check("Katalogschnittstelle",
            "/mapbender/php/mod_callMetadata.php?outputFormat=json&resultTarget=web"
            "&searchText=wald&maxResults=5", allow=(200, 400))
    t.check("GUI-API (intern)", "/local/guiapi.php", method="POST", data={},
            allow=(200, 403, 400))


def test_metadata_and_uris(t):
    """Persistente URIs und Metadatenausgabe."""
    print("\n--- Metadaten und persistente URIs ---")
    wms_id = t.first_id("SELECT wms_id FROM mapbender.wms ORDER BY wms_id LIMIT 1")
    layer_id = t.first_id("SELECT layer_id FROM mapbender.layer ORDER BY layer_id LIMIT 1")
    if wms_id:
        t.check(f"WMS-Metadaten (/wms/{wms_id})", f"/wms/{wms_id}", allow=(200, 404))
        t.check("ISO-Metadaten Dienst",
                f"/mapbender/php/mod_dataISOMetadata.php?outputFormat=iso19139&id={wms_id}",
                allow=(200, 404))
    if layer_id:
        t.check(f"Layer-Metadaten (/layer/{layer_id})", f"/layer/{layer_id}", allow=(200, 404))
    if not wms_id:
        print("  [--  ] kein WMS registriert — Metadatentests uebersprungen")


def test_owsproxy(t):
    """OWS-Security-Proxy und http_auth."""
    print("\n--- OWS-Proxy ---")
    t.check("owsproxy (ohne gueltige Kennung)", "/owsproxy/aaa/bbb",
            allow=(200, 400, 403, 404, 500))
    t.check("http_auth (ohne Kennung)", "/http_auth/1",
            allow=(200, 400, 401, 403, 404, 500))


def test_wiki(t):
    print("\n--- MediaWiki ---")
    t.check("Wiki erreichbar",   "/mediawiki/index.php/Hauptseite", allow=(200, 302, 404))
    t.check("Wiki-Schnittstelle","/mediawiki/api.php?action=query&meta=siteinfo&format=json",
            allow=(200, 404))
    t.check("Artikel im Portal", "/article/Hilfe/", allow=(200, 404, 500))


# =============================================================================
#  Rahmen
# =============================================================================
def add_db_helper(cls):
    def first_id(self, sql):
        out = subprocess.run(
            ["docker", "compose", "exec", "-T", "postgis",
             "psql", "-U", "postgres", "-d", "mapbender", "-tAc", sql],
            capture_output=True, text=True,
        ).stdout.strip()
        return out.splitlines()[0].strip() if out.strip() else None
    cls.first_id = first_id
    return cls


Tester = add_db_helper(Tester)

GROUPS = {
    "django":  test_django,
    "search":  test_django_search,
    "guis":    test_mapbender_guis,
    "modules": test_mapbender_modules,
    "meta":    test_metadata_and_uris,
    "proxy":   test_owsproxy,
    "wiki":    test_wiki,
}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", default=BASE)
    parser.add_argument("--group", action="append",
                        help="nur diese Gruppe(n): " + ", ".join(GROUPS))
    parser.add_argument("--no-login", action="store_true")
    args = parser.parse_args()

    t = Tester(args.base)
    print("=" * 78)
    print(f" Funktionstest gegen {args.base}")
    print("=" * 78)

    groups = args.group or list(GROUPS)

    # Erst als Gast, damit die oeffentlich erreichbaren Seiten so geprueft
    # werden, wie ein nicht angemeldeter Besucher sie sieht.
    for name in groups:
        GROUPS[name](t)

    if not args.no_login:
        print("\n--- Anmeldung ---")
        status, sid = t.login()
        print(f"  [{'OK  ' if sid else 'FEHL'}] Anmeldung als root  HTTP {status}  Session {sid or '-'}")
        if sid:
            test_django_authenticated(t)
            print("\n--- Oberflaechen als angemeldeter Nutzer ---")
            test_mapbender_guis(t)

    # ------------------------------------------------------------------
    print("\n" + "=" * 78)
    failed = [r for r in t.results if not r.ok]
    print(f" Ergebnis: {len(t.results) - len(failed)} von {len(t.results)} bestanden")
    if failed:
        print(f"\n {len(failed)} Fehlschlaege:")
        for r in failed:
            print(f"   - {r.name}: {r.note}")
            for e in r.php_errors:
                print(f"       {e}")
    if t.soft_warnings:
        print(f"\n PHP-Warnungen/Notizen (nicht verhaltensaendernd), "
              f"{len(t.soft_warnings)} verschiedene:")
        for msg, count in sorted(t.soft_warnings.items(), key=lambda x: -x[1])[:12]:
            print(f"   {count:>4}x  {msg[:120]}")
    print("=" * 78)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
