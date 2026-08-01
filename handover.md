# Handover

**Stand:** 2026-08-01 · **Repo:** https://github.com/bmetallica/geoportal-modern (privat)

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
| Django 5.2 / Python 3.13 | läuft, Systemprüfung ohne Beanstandung |
| Session Django ↔ Mapbender | funktioniert, Ende-zu-Ende geprüft |
| Funktionstests (HTTP) | **67 von 67** (`tests/functional_test.py`) |
| Browsertests (Chromium) | **36 von 36** (`tests/browser/run.sh`) |
| OWS-Tests mit echten Diensten | **19 von 19** (`tests/ows_test.sh`) |
| Migrationswerkzeuge | fertig, real geprüft |
| Native Installation ohne Docker | fertig, in frischem `debian:trixie` geprüft |
| Cronjobs | alle 13 Aufgaben übertragen, einzeln geprüft |
| Dokumentation | fertig |

Der gesamte Stack wurde zuletzt **von leeren Volumes aus neu aufgebaut** und
beide Testsuiten liefen danach fehlerfrei durch.

### Offen

Nichts Blockierendes. Sinnvolle nächste Schritte, falls gewünscht:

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
| Portal / Mapbender (Superadmin) | `root` | `root` |
| Portal (Bereichsadmin) | `bereichsadmin1` | `bereichsadmin1` |
| Datenbank (Anwendung) | `mapbenderdbuser` | siehe `.env` |
| Datenbank (Administration) | `postgres` | siehe `.env` |
| `/tools` (Digest-Auth) | `mbtools` | siehe `.env` |

### Tests

```bash
python3 tests/functional_test.py          # alle Oberflächen und Routen
python3 tests/functional_test.py --group guis
./tests/ows_test.sh                       # echte externe WMS/WFS (braucht Internet)
```

### Migration einer Altinstanz

```bash
migration/migrate-application.sh analyze --src-ssh root@altserver:/data
migration/migrate-database.sh    full --src-host altserver --dst-docker postgis --drop
migration/migrate-application.sh full --src-ssh root@altserver:/data --dst-docker portal
```

Ausführlich in `migration/MIGRATION.md`. Die Altinstanz wird nicht verändert.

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

Alle sind **string- und kommentarbewusst** — ohne das hätten sie beim ersten
Lauf zwei Dateien zerstört (String-Interpolation `"$a{$b->c()}"` und die
Closure-Bindung `use (&$x)`).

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
