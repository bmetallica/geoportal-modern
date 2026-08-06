# Handover

**Stand:** 2026-08-02 · **Repo:** https://github.com/bmetallica/geoportal-modern (privat)

Dieses Dokument macht die Arbeit in einer neuen Sitzung fortsetzbar, ohne den
gesamten Verlauf erneut zu lesen. Es beschreibt, wo das Projekt steht, wie man
es startet, welche Entscheidungen gefallen sind und was noch offen ist.

---

## 1. Was das Projekt ist

GeoPortal.rlp besteht aus **zwei untrennbaren Teilen**, die sich eine Datenbank
und eine Session teilen:

| Teil | Sprache | Umfang | Rolle |
|---|---|---|---|
| `app/geoportal` | Python / Django 5.2 | ~6.200 LOC | Portal-Frontend, Suchkatalog, Nutzerverwaltung |
| `app/mapbender` | PHP 8.4 | ~311.400 LOC in 1.124 Dateien | Kartenclient, OWS-Registrierung, Admin-Oberflächen, OWS-Proxy, Metadaten |

Dazu MediaWiki für Artikel-/Hilfeseiten, die das Portal serverseitig einbettet.

**Festlegung:** Mapbender bleibt bei **2.8**. Kein Wechsel auf Mapbender 3 —
GeoPortal.rlp greift direkt auf das MB-2.8-Schema zu.

---

## 2. Aktueller Zustand

| Bereich | Stand |
|---|---|
| Container-Stack | läuft (`portal`, `postgis`, `mariadb`, `mediawiki`) |
| Datenbank-Bootstrap | vollständig, 110 Tabellen, 36 GUIs, 3 Nutzer, 0 unerwartete Fehler |
| PHP 8.4 | 1.124 Dateien, **0 Syntaxfehler**, keine Laufzeit-Fatals in den Tests |
| Zielplattform | Debian 13 (PHP 8.4) **oder** Debian 12 (PHP 8.2) — einstellbar |
| Django 5.2 / Python 3.13 | läuft, Systemprüfung ohne Beanstandung |
| Session Django ↔ Mapbender | funktioniert, Ende-zu-Ende geprüft |
| Browsertests (Chromium/Playwright) | **101 Pruefungen** über *alle 36* Oberflächen (`tests/browser/run.sh`) |
| OWS-Tests mit echten Diensten | **23 von 23** (`tests/ows_test.sh`) |
| Funktionstests (HTTP) | **67 von 67** (`tests/functional_test.py`) |
| Migrationswerkzeuge | fertig, real geprüft |
| Native Installation ohne Docker | fertig, in frischem `debian:trixie` geprüft |
| Cronjobs | alle 13 Aufgaben übertragen; laufen jetzt auch **im Container** (`CRON_ENABLED`) |
| Dokumentation | fertig |

Der Stack wurde **von leeren Volumes aus neu aufgebaut** und die Browser- und
OWS-Tests liefen danach fehlerfrei durch.

### Offen

**1. Kosmetik: Dialog „Bestätigung" rechts abgeschnitten**

Bei Diensten mit Nutzungsbedingungen läuft der Text über den rechten Rand
(„Die Daten werden geldleistu…"). Der Text entsteht in
`app/mapbender/http/javascripts/initWmcObj.php:1027`
(`$resultObj["wmcTou"]["message"]`); die Breite wird dort **nicht** gesetzt,
sondern in dem JavaScript, das `wmcTou` anzeigt — diese Stelle ist noch nicht
gefunden. Der Dialog ist mit der Maus vergrößerbar und funktionsfähig.

**2. Betriebsregel, kein Fehler: Portal nur unter dem konfigurierten Namen aufrufen**

Wird das Portal unter einem anderen Namen erreicht als in `SERVER_URL` /
`GEOPORTAL_HOSTNAME` steht, leitet der OWS-Proxy beim ersten Aufruf auf den
konfigurierten Namen um. Ab da liegen **zwei** `MAPBENDER`-Cookies für zwei
Domains vor — also zwei Sitzungen, und der Nutzer gilt als abgemeldet.

Das war die Ursache des `CookieConflictError`, der den funktionalen Test
abbrechen ließ. Der Test liest die Basisadresse jetzt aus `.env`.

**3. Verbesserungsvorschläge**

Was bewusst **nicht** umgesetzt wurde, weil es vom Altverhalten abweichen
würde, steht gesammelt in `verbesserungsvorschlaege.md` — mit Nachweis, dass
es jeweils schon im Altsystem so war. Leitlinie: nur reparieren, was durch
PHP 8 oder Debian 13 kaputtgegangen ist.

**4. Sonstiges, falls gewünscht**

- TLS einrichten (im VHost vorgesehen, aber nicht Teil des Auftrags)
- Deprecation-Meldungen abarbeiten (siehe Abschnitt 9) — betrifft die
  Fachlogik und war deshalb ausgenommen
- `SESSION_BACKEND=memcached` testen, falls mehrere Anwendungsserver geplant sind

---

## 3. Starten

```bash
cd /opt/geoportal-ai/geoportal-modern
cp .env.example .env          # falls noch nicht vorhanden
# DJANGO_SECRET_KEY und SQL_ADMIN_PASSWORD ersetzen!
docker compose up -d
```

Portal: **http://192.168.66.23:8100** · Wiki: **http://192.168.66.23:8100/mediawiki**

### Zugriff aus dem Netz

`TRUSTED_NETWORKS` in `.env` legt fest, aus welchen Netzen zugegriffen werden
darf — komma-getrennt, CIDR erlaubt:

```ini
TRUSTED_NETWORKS=192.168.66.0/24
GEOPORTAL_HOSTNAME=192.168.66.23:8100     # Adresse, unter der das Portal erreichbar ist
GEOPORTAL_SERVERNAME=192.168.66.23
SERVER_URL=http://192.168.66.23:8100
WIKI_SERVER=http://192.168.66.23:8100
```

Diese eine Angabe versorgt vier Stellen, die sonst einzeln gepflegt werden
müssten:

| Ziel | Wirkung, wenn er fehlt |
|---|---|
| `ALLOWED_HOSTS` (Django) | **HTTP 400 Bad Request** |
| `CSRF_TRUSTED_ORIGINS` (Django) | Formulare werden mit 403 abgewiesen |
| `HOSTNAME_WHITELIST` (`mapbender.conf`) | WMC-Export und Metadatenanzeige brechen ab |
| `NOT_PROXY_HOSTS` (`mapbender.conf`) | interne Aufrufe laufen über den externen Proxy |

Die beiden Mapbender-Listen vergleichen exakt (`in_array`), deshalb wird ein
Netz automatisch in Einzeladressen aufgelöst. Netze größer als /22 werden
abgelehnt — eine Whitelist mit 65.000 Einträgen wäre bei jedem Aufruf spürbar;
für solche Fälle gehört die Beschränkung in die Firewall.

Nach jeder Änderung:

```bash
docker compose exec portal bash -c 'MB_FORCE_CONFIG=1 /opt/geoportal/scripts/render-config.sh'
docker compose restart portal mediawiki
```

`mediawiki` muss mit neu gestartet werden: MediaWiki schreibt die Serveradresse
bei der Installation in `LocalSettings.php` und baut daraus alle Links. Der
Entrypoint zieht sie bei jedem Start aus `WIKI_SERVER` nach.

Standardzugänge (nach Erstinstallation ändern):

| Zugang | Nutzer | Passwort |
|---|---|---|
| Portal / Mapbender (Superadmin) | `root` | `root` — in der laufenden Instanz vom Auftraggeber auf `123456789` geändert |
| Portal (Bereichsadmin) | `bereichsadmin1` | `bereichsadmin1` |
| Datenbank (Anwendung) | `mapbenderdbuser` | siehe `.env` |
| Datenbank (Administration) | `postgres` | siehe `.env` |
| `/tools` (Digest-Auth) | `mbtools` | siehe `.env` |

### Tests

```bash
python3 tests/functional_test.py          # alle Oberflächen und Routen (HTTP)
python3 tests/functional_test.py --group guis
./tests/ows_test.sh                       # echte externe WMS/WFS (braucht Internet)

# Browsertest (Chromium). Zugangsdaten über die Umgebung, damit ein geändertes
# Passwort nicht im Test steht:
GEOPORTAL_TEST_PASSWORD=123456789 ./tests/browser/run.sh
GEOPORTAL_TEST_PASSWORD=123456789 ./tests/browser/run.sh --only guis --no-login

# Nur die Dienstregistrierung: Capabilities ins Formular, abschicken, den
# Dienst in der Karte wiederfinden. Braucht Internet und meldet sich selbst an.
GEOPORTAL_TEST_PASSWORD=123456789 ./tests/browser/run.sh --only dienste

# Einzelne Gruppen: portal | guis | search | anmeldung | zeit | dienste
GEOPORTAL_TEST_PASSWORD=123456789 ./tests/browser/run.sh --only zeit --no-login
```

`run.sh` entfernt den dabei registrierten Testdienst nach dem Lauf wieder
(`shots/registrierte_dienste.txt`). Ein doppelt registrierter Dienst lässt die
Karte weiß werden — siehe `aenderungen.md`.

Der Browsertest ist der einzige, der die Fehler findet, um die es hier ging.
Statuscodes und PHP-Protokoll melden eine leere Seite als „in Ordnung". Er
prüft deshalb zusätzlich:

| Prüfung | Findet |
|---|---|
| Text- und Elementzahl über **alle** Rahmen | leere oder halb aufgebaute Oberflächen |
| Zahl der Navigationen des Hauptrahmens (> 2 = Fehler) | **Reloadschleifen** |
| sichtbares `GetMap`-Bild mit `naturalWidth > 200` | weiße Karte trotz geladener Bedienelemente |
| fehlgeschlagene Netzwerkanfragen, getrennt von Warnungen | abgewiesene Dienstanfragen |
| `download`-Ereignisse | ungewollte Downloads |
| gleiche Adresse > 15× | Anfragenstürme ohne Navigation |
| Dienst registrieren und in der Karte wiederfinden (`--only dienste`) | tote Verweise im Weg Formular → Metadaten → Karte |
| WFS registrieren, Capabilities und GeoJSON abholen (`--only dienste`) | abgestuerzte Downloadschnittstelle |
| Fehlerwege der Anmeldung (`--only anmeldung`) | leere 500-Seite statt Meldung |
| Zeitdimension WMS-T (`--only zeit`) | Uhrensymbol im Ebenenbaum antwortet mit 500 |
| Bildschirmfotos unter `tests/browser/shots/` | alles, was nur mit dem Auge auffällt |

Geprüft werden **alle 36 Einträge aus `mapbender.gui`** — auch die
mitgelieferten Mapbender-Demo-Oberflächen. In einer davon (`gui`) trat die vom
Auftraggeber gemeldete Endlosschleife auf; sie war zuvor nicht im Test.

### Migration einer Altinstanz

Es gibt sieben Wege, je nach Ziel (nativ oder Docker), Aufteilung (Anwendung
und Datenbank zusammen oder getrennt) und Rechner (derselbe mit
Debian-Upgrade oder ein neuer). Welcher der richtige ist, zeigt:

```bash
migration/migrate.sh --help          # Übersicht der sieben Fälle
migration/migrate.sh <fall>          # Schritte anzeigen (ändert nichts)
migration/migrate.sh <fall> run      # ausführen, was auf diesem Rechner läuft
```

| | Ziel | Anwendung + DB | Rechner | Szenario |
|---|---|---|---|---|
| **A** | nativ | zusammen | derselbe, mit Debian-Upgrade | `inplace-single` |
| **B** | nativ | getrennt | dieselben, mit Debian-Upgrade | `inplace-split` |
| **C** | nativ | zusammen | neuer Rechner | `newhost-native` |
| **D** | nativ | getrennt | neue Rechner | `newhost-native-split` |
| **E** | Docker | ein Stack | neuer Rechner | `newhost-docker` |
| **F** | Docker | Portal im Container, DB außerhalb | neuer Rechner | `newhost-docker-extdb` |
| **G** | Docker | zusammen | derselbe Rechner | `inplace-to-docker` |

Aktualisierung auf demselben Rechner läuft zweiphasig um das Debian-Upgrade
herum:

```bash
migration/upgrade-inplace.sh prepare     # auf dem ALTEN System
#   ... Debian anheben, Release für Release ...
migration/upgrade-inplace.sh finish      # auf dem NEUEN System
```

Bei getrennten Rechnern jeweils mit `--role db` bzw. `--role app`; beim
Abschließen zuerst die Datenbank.

Ausführlich in `migration/MIGRATION.md`. Bei C–F wird die Altinstanz nicht
verändert; bei A, B und G ist die Sicherung unter
`/var/backups/geoportal-upgrade` der Rückweg.

### Ohne Docker installieren

```bash
cp .env.example /etc/geoportal/geoportal.env    # Werte anpassen
sudo deploy/bare-metal/install.sh               # --no-database bei externem DB-Server
```

### Fehlersuche

```bash
docker compose logs -f portal
docker compose exec portal tail -f /data/mapbender/log/php_error.log
docker compose exec postgis psql -U postgres -d mapbender
```

---

## 4. Architektur in Kürze

```
Host-Port 8100 → Apache 2.4 im Container "portal"
   ├─ /mapbender, /owsproxy, /http_auth, /tools  → PHP 8.4 (mod_php)
   ├─ /mediawiki                                 → Proxy auf Container "mediawiki"
   ├─ /static                                    → Dateien von Django
   └─ alles Übrige                               → gunicorn 127.0.0.1:8001 (Django)
```

**Verzeichnislayout im Container** — bewusst identisch zur Altinstallation:

- `/data/mapbender` — Mapbender 2.8
- `/data/GeoPortal.rlp` — Django
- `/data/sessions` — PHP-Sessions (Django liest mit)

Der Alt-Code setzt das voraus (`PROJECT_DIR = "/data/"`,
`conf/mapbender.conf` relativ zum Mapbender-Wurzelverzeichnis).

---

## 5. Die drei Dinge, die man wissen muss

### 5.1 Sessions — der Punkt, an dem es bisher scheiterte

Django und Mapbender teilen sich **eine** PHP-Session (Cookie `MAPBENDER`).
Mapbender schreibt, Django liest mit `phpserialize`.

Zwei Gründe, warum das beim PHP-Wechsel bricht:

1. Die Erweiterung `memcache` (ohne d), die `class_Mapbender_session.php`
   benutzte, gibt es für PHP 8 nicht mehr.
2. PHP schreibt Sessions voreingestellt im Format `key|wert;` — **kein**
   serialisiertes Array. `phpserialize.loads()` scheitert daran. Die
   Altinstallation stellte deshalb `session.serialize_handler = php_serialize`
   um (`install.bash` Zeile ~975); wer das übersieht, bekommt eine Anmeldung,
   die das Portal nicht anzeigt.

**Jetzt:** dateibasierte Sessions unter `/data/sessions`, und
`php_session_data.py` versteht **beide** Formate. `SESSION_BACKEND=memcached`
bleibt für mehrere Anwendungsserver verfügbar.

### 5.2 Die Kompatibilitätsschicht

`app/mapbender/core/php8-compat.php`, eingebunden über `auto_prepend_file`
(gilt auch für alle Kommandozeilenwerkzeuge und Cronjobs). Stellt bereit:

- `each()`, `split()`, `spliti()`, `ereg`-Familie, `create_function()`,
  `get_magic_quotes_*()` — von PHP entfernt, im Bestand ~230 Aufrufstellen
- `mb_count()` — `count()` mit PHP-7-Verhalten (0 für null, 1 für Skalare)
- `mb_obj()` — legt ein Objekt an, wo PHP 7 es automatisch erzeugte
- `Memcache`-Platzhalter mit verständlicher Fehlermeldung
- Server-Variablen für den Kommandozeilenbetrieb

**Diese Datei nicht löschen.** `scripts/php84-scan.py` zeigt, wie viele
Aufrufstellen noch darauf angewiesen sind.

### 5.3 Die Werkzeuge

| Werkzeug | Zweck |
|---|---|
| `scripts/php84-scan.py` | Bestandsaufnahme PHP-8-Unverträglichkeiten je Kategorie |
| `scripts/php84-migrate.py` | mechanische Quelltextkorrekturen (`--objects`, `--counts`) |
| `scripts/php84-find-uninit-arrays.py` | `count()` auf nie angelegten Arrays |
| `scripts/bootstrap-db.sh` | Datenbank aufsetzen (ersetzt den DB-Teil von `install.bash`) |
| `scripts/render-config.sh` | `mapbender.conf` & Co. aus den `-dist`-Vorlagen erzeugen |
| `scripts/install-app-files.sh` | PHP-Helfer aus GeoPortal.rlp in den Mapbender-Baum verteilen |
| `scripts/register-initial-services.sh` | Startdienst je Karten-Oberfläche registrieren, Mehrfachregistrierungen entfernen |
| `scripts/qualify-guis.sh` | Kartenausschnitt, Koordinatensystem und Fenstergröße je Oberfläche setzen |

Alle sind **string- und kommentarbewusst** — ohne das hätten sie beim ersten
Lauf zwei Dateien zerstört (String-Interpolation `"$a{$b->c()}"` und die
Closure-Bindung `use (&$x)`).

### 5.4 Warum die Karten-Oberflächen leer blieben

Die Meldung „keine einzige GUI lädt richtig" hatte **vier** voneinander
unabhängige Ursachen. Sie sind alle behoben, aber sie erklären, warum ein
Statuscode-Test nichts davon bemerkt hat — jede Seite lieferte HTTP 200.

| Ursache | Wirkung | Behoben durch |
|---|---|---|
| `install.bash` Zeile 658-668 („qualify the main gui") war nie übertragen | Ausschnitt kam aus den Capabilities → Maßstab 1:50.000.000, weiße Fläche | `scripts/qualify-guis.sh` |
| Kartenfenster fest auf 1000 × 600 begrenzt | großer grauer Rand, Karte füllte das Fenster nicht | `MAP_MAX_WIDTH` / `MAP_MAX_HEIGHT`, Vorgabe `false` |
| PHP-Dateien, die JavaScript ausliefern, kamen als `text/html` | Browser verwarf sie wegen `nosniff` → Oberfläche blieb leer | `default_mimetype` je `<Directory>` im VHost |
| Startdienst mehrfach in derselben Oberfläche registriert | Layerliste stand mehrfach im `LAYERS`-Parameter, Dienst wies die Anfrage ab (`ERR_BLOCKED_BY_ORB`) | Prüfung auf **die konkrete Dienstadresse** statt „hat irgendeinen Dienst", plus Aufräumschritt in `register-initial-services.sh` |

Der letzte Punkt ist der subtilste: Mapbender fasst Layer mit gleicher
GetMap-Adresse zu **einer** Anfrage zusammen. Ist derselbe Dienst dreimal
zugeordnet, steht seine komplette Layerliste dreimal im `LAYERS`-Parameter. Die
Anfrage bleibt syntaktisch gültig, wird aber abgewiesen. Da alle
Fremdschlüssel auf `wms` `ON DELETE CASCADE` sind, genügt zum Aufräumen ein
`DELETE FROM mapbender.wms WHERE wms_id IN (…)`.

### 5.5 Die Reloadschleife — Endlosschleife bei nicht erreichbarem WMS

Gemeldet als „Browser dreht durch, lädt etwas herunter, Popup springt im
Sekundentakt". Reproduziert: 500 Anfragen in 15 s, 25 ungewollte Downloads.

`imgerror()` in `mod_treefolderPlain.php` reagiert auf ein fehlgeschlagenes
Kartenbild, indem es die Ebene abschaltet — das löst `onclick` aus, der eine
**neue** Kartenanfrage stellt, die wieder fehlschlägt. Die vorhandene
Wiedereintrittssperre (`state[wms]!=-1`) war wirkungslos, weil
`checkComplete()` `state[wms]=0` zurücksetzt, sobald ein neues Bild angelegt
wird.

Behoben über eine Merkliste `wmsFailed`, die nicht zurückgesetzt wird. Der
Fehlerdialog verlinkt die Adresse jetzt, statt sie als `<iframe>` einzubetten —
das Einbetten löste die Downloads aus, sobald der Dienst etwas anderes als ein
Bild lieferte.

**Bestandsfehler von Mapbender 2.8, nicht durch die Migration entstanden** (der
Vergleich mit dem Erstimport zeigt an dieser Datei nur `count()` →
`mb_count()`). Er trifft jeden nicht erreichbaren WMS, also auch einen echten
Dienst, der ausfällt.

**Nicht unser Fehler:** Umlaute wie „StraÃen" in Layernamen stammen vom
externen Dienst `lbm-geo.rlp.de`, der doppelt kodiertes UTF-8 (`c3 83 c2 9f`)
ausliefert und dabei `encoding="UTF-8"` angibt. Mapbender speichert, was es
bekommt; der XML-Parser wurde geprüft und arbeitet korrekt.

---

## 6. Wichtige Entscheidungen und ihre Begründung

| Entscheidung | Warum |
|---|---|
| Kompatibilitätsschicht statt 230 Einzeländerungen | Jede Aufrufstelle einzeln umzuschreiben hieße 230-mal POSIX-Regex nach PCRE zu übersetzen — jedes Mal mit der Möglichkeit einer stillen Verhaltensänderung |
| `mb_count()` / `mb_obj()` statt Initialisierung | Die richtige Einfügestelle hängt von Gültigkeitsbereich und Schleifenschachtelung ab; beide Funktionen sind für gültige Eingaben deckungsgleich mit dem Original, ein Fehlalarm bleibt folgenlos |
| gunicorn statt `mod_wsgi` | `mod_wsgi` ist für Python 3.13 in Debian 13 nicht paketiert; URL-Struktur unverändert |
| Rollenmodell `postgres` + `mapbenderdbuser` | Die Schemadateien enthalten ~40 `OWNER TO postgres`; ohne die Rolle 39 Fehler. Nebeneffekt: Alt-Dumps sind ohne Umschreiben importierbar |
| PostGIS-Kompatibilitätsschicht generativ erzeugt | 127 Aliase aus dem Funktionskatalog — Parametertypen und Rückgabetypen stimmen dadurch zwangsläufig |
| Docker nur für Entwicklung/Test | Auf Wunsch des Auftraggebers; die Installationslogik liegt deshalb in `scripts/` und wird von beiden Wegen benutzt |

---

## 7. Gefundene Fehler, die schon vor der Migration bestanden

Diese sind in `aenderungen.md` ausführlich dokumentiert und waren **keine**
Folge der Modernisierung:

- `LOGIN` in `mapbender.conf-dist` fest auf `https://` — eine HTTP-Installation
  leitete bei jedem Zugriff auf eine geschützte Oberfläche ins Leere
- Platzhalter `<ip or name>` in `OWSPROXY` wurde von `install.bash` nie ersetzt
- `SERVERIP`/`SERVERNAME` in `wms.php`/`wfs.php` benutzt, aber nie definiert
- `Singleton` teilte eine Instanz zwischen allen Unterklassen
- `0THEN` in `update_2.7.4_to_2.8_pgsql_UTF-8.sql`
- Zeichenklasse `[A-Za-z0-9.-_]` in `resourceManager/views.py` war ein Bereich
  von `0x2E`–`0x5F` und erlaubte `/` und `\`

---

## 8. Wenn etwas nicht geht

| Symptom | Ursache | Prüfen |
|---|---|---|
| Anmeldung wird im Portal nicht angezeigt | Session-Brücke | `SESSION_NAME` in `.env` **und** `mapbender.conf`; `ls /data/sessions/` |
| Angemeldete Nutzer sehen nur die Standardoberfläche | `guiapi.php` fehlt | `curl -X POST http://127.0.0.1/local/guiapi.php` im Container |
| Oberfläche liefert HTTP 500 | PHP-Fatal | `docker compose exec portal tail -50 /data/mapbender/log/php_error.log` |
| Dienstregistrierung bricht ab | meist `count()`/`mb_obj()` in einem noch nicht berührten Pfad | Fehlerprotokoll; Muster siehe `scripts/php84-*` |
| Umleitung nach `https://` bei HTTP-Betrieb | `LOGIN` in `mapbender.conf` | `HTTP_OR_SSL` in `.env`, dann `MB_FORCE_CONFIG=1 scripts/render-config.sh` |
| Karte bleibt weiß, Bedienelemente sind da | Ausschnitt oder Startdienst | `scripts/qualify-guis.sh` und `scripts/register-initial-services.sh` erneut laufen lassen — beide sind idempotent |
| Browser lädt dauerhaft nach, lädt Dateien herunter | nicht erreichbarer WMS in der Oberfläche | behoben (Abschnitt 5.5); tritt sonst bei jedem ausgefallenen Dienst auf |
| Nutzer gilt plötzlich als abgemeldet | Portal unter anderem Namen aufgerufen als konfiguriert | `SERVER_URL` / `GEOPORTAL_HOSTNAME` in `.env` |

Nach jeder Änderung an `.env` oder an einer `-dist`-Vorlage:

```bash
docker compose exec portal bash -c 'MB_FORCE_CONFIG=1 /opt/geoportal/scripts/render-config.sh'
docker compose restart portal
```

---

## 9. Verbleibende Meldungen im Protokoll

Die Testläufe erzeugen noch PHP-Warnungen und Deprecations. Sie ändern das
Verhalten **nicht** und sind bewusst nicht angefasst:

| Meldung | Anzahl | Bewertung |
|---|---|---|
| `Creation of dynamic property ElementVar::$success` | ~1.055 | PHP 8.2 Deprecation; wirkt bis mindestens PHP 9 |
| `Constant SID is deprecated` | ~290 | PHP 8.1; Ersatz wäre eine Umstellung des GUI-Aufbaus |
| `Undefined array key "..."` | verteilt | War bis PHP 7 eine Notiz; der Ausdruck ergibt weiterhin `null` |

Ein Umbau dieser Stellen wäre ein Eingriff in die Fachlogik und stünde im
Widerspruch zur Vorgabe, die Mechanik unverändert zu lassen. Das
Fehlerprotokoll läuft deshalb mit `error_reporting = E_ALL`, damit echte Fehler
sichtbar bleiben; für den Produktivbetrieb kann in
`docker/portal/php/99-geoportal.ini` auf `E_ALL & ~E_DEPRECATED & ~E_NOTICE`
reduziert werden.
