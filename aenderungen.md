# Änderungen

Fortlaufendes Protokoll aller Eingriffe gegenüber dem Ausgangsstand
(GeoPortal.rlp `master` @ `e1eaced` + Mapbender 2.8, Commit `d245d3d` in diesem Repo).

**Leitregel:** Die Fachmechanik bleibt unverändert. Geändert wird nur, was unter
Debian 13 / PHP 8.4 / Python 3.13 / PostgreSQL 17 sonst nicht liefe. Jede Änderung
steht hier mit Begründung.

---

## 1. Projektstruktur

| Was | Vorher | Jetzt | Warum |
|---|---|---|---|
| Ablage | Zwei getrennte Repos (`GeoPortal.rlp`, `Mapbender2.8`), zur Laufzeit per Skript zusammenkopiert | Ein Repo mit `app/geoportal` + `app/mapbender` | Die beiden Teile sind funktional untrennbar (gemeinsame Datenbank, gemeinsame Session). Getrennte Repos bedeuteten, dass keine Version des Gesamtsystems reproduzierbar war. |
| Installationslogik | `resources/maintenance/install.bash`, 72 KB, feste Pfade und Werte im Skriptkopf | `scripts/` (gemeinsam) + `docker/` + `deploy/bare-metal/` | Dieselbe Logik wird jetzt von Container **und** nativer Installation benutzt. Damit können die beiden Wege nicht mehr auseinanderlaufen. |
| Konfiguration | Variablen im Kopf von `install.bash`, danach per `sed` in Dateien geschrieben | Eine `.env` (bzw. `/etc/geoportal/geoportal.env`), ausgewertet von `scripts/lib/common.sh` | Anwendungs- und Datenbankserver sollen trennbar sein. `SQL_HOST` ist jetzt die einzige Stelle, an der das eingestellt wird. |

**Bewusst *nicht* geändert:** das Verzeichnislayout `/data/mapbender` und
`/data/GeoPortal.rlp`. Der Alt-Code verlässt sich darauf
(`Geoportal/settings.py: PROJECT_DIR = "/data/"`, `core/system.php` lädt
`../conf/mapbender.conf` relativ zum Mapbender-Wurzelverzeichnis). Ein
Layoutwechsel hätte Änderungen an vielen Stellen erzwungen, ohne Nutzen.

---

## 2. Laufzeitumgebung

| Komponente | Vorher | Jetzt | Anmerkung |
|---|---|---|---|
| Betriebssystem | Debian 11 | Debian 13 (Trixie) | |
| PHP | 7.4 (`libapache2-mod-php7.4`) | 8.4.24 (`libapache2-mod-php8.4`), Distributionspaket | Auf Wunsch Debian-nativ, keine Fremdquelle |
| Python | 3.11 | 3.13.5 | |
| Django | 3.2.11 | 5.2.7 LTS | |
| PostgreSQL / PostGIS | 13 / 3.1 | 17.5 / 3.5.2 | |
| MediaWiki | Debian-Paket (Bullseye) | 1.43 LTS, eigener Container | |
| Datenbanktreiber | `psycopg2` | `psycopg` 3 | `psycopg2` baut unter Python 3.13 nicht mehr zuverlässig |
| WSGI | `mod_wsgi` im Apache | `gunicorn`, von Apache per `mod_proxy` eingebunden | `mod_wsgi` ist für Python 3.13 unter Debian 13 nicht paketiert. Die URL-Struktur ist unverändert. |
| Sessionspeicher | memcached | Dateien (umschaltbar) | siehe Abschnitt 4 |
| Prozessverwaltung | systemd / Apache | `supervisord` im Container, systemd-Unit bei nativer Installation | |

Entfallene Pakete gegenüber `install.bash` Zeile 245: `php-memcache`,
`php-memcached`, `memcached` (Sessions sind dateibasiert), `subversion`
(Quellen kommen aus git), `phppgadmin` (in Debian 13 nicht mehr enthalten),
`default-mysql-server` und `mediawiki` (eigene Container).

---

## 3. Datenbank

### 3.1 PostGIS-Kompatibilitätsschicht — der eigentliche Blocker

Mapbender 2.8 ruft Geometriefunktionen durchgängig **ohne `ST_`-Präfix** auf:
`astext()`, `transform()`, `srid()`, `geomfromtext()`, `multi()`, `centroid()`,
`expand()`, `ndims()` und weitere. PostGIS lieferte diese Namen bis Version 2.x
über `legacy.sql` nach — genau diese Datei spielte die Altinstallation ein
(`install.bash` Zeile 345). PostGIS 3.x liefert sie nicht mehr aus.

**Symptom ohne Schicht:** Das Schema-Update 2.7rc1 → 2.7rc2 bricht mit
`function ndims(geometry) does not exist` ab. In der Folge wird die Tabelle
`mb_metadata` nie angelegt, und ~25 weitere Anweisungen scheitern. Die gesamte
Metadatenverwaltung fehlt, ohne dass die Installation es meldet.

**Lösung:** `scripts/sql/postgis-legacy-compat.sql` erzeugt die Aliase
**generativ** aus dem Funktionskatalog: für jeden Altnamen wird die passende
`ST_`-Funktion gesucht und für jede ihrer Signaturen ein Wrapper angelegt
(127 Funktionen). Dadurch stimmen Parametertypen, Rückgabetypen und
Volatilität zwangsläufig. Sonderfälle (`collect_garray`, `st_line_substring`,
Aggregate `extent`/`accum`) sind einzeln ergänzt.

Die Alternative — 311.000 Zeilen Altcode auf `ST_`-Namen umzuschreiben — wäre
ein Umbau der Fachlogik gewesen.

### 3.2 Rollenmodell

Wiederhergestellt wie in der Altinstallation: Superuser `postgres` für
Einrichtung und Migration, Anwendungsnutzer `mapbenderdbuser` für den Betrieb.

Der erste Entwurf ließ den Container die Datenbank direkt unter
`mapbenderdbuser` anlegen. Das erzeugte **39 Fehler**, weil die mitgelieferten
Schemadateien rund 40 `ALTER TABLE ... OWNER TO postgres`-Anweisungen enthalten.
Nebeneffekt des korrigierten Modells: Dumps einer Altinstanz lassen sich ohne
Umschreiben einspielen.

### 3.3 Behobener Fehler im Mapbender-SQL

`resources/db/pgsql/UTF-8/update/update_2.7.4_to_2.8_pgsql_UTF-8.sql`, Zeile 2316:

```diff
-IF i_resp_orga_id IS NULL OR i_resp_orga_id = 0THEN
+IF i_resp_orga_id IS NULL OR i_resp_orga_id = 0 THEN
```

PostgreSQL akzeptierte `0THEN` bis Version 14 stillschweigend; ab 15 ist es ein
Syntaxfehler (`trailing junk after numeric literal`). Ohne die Korrektur wird die
Funktion `f_get_responsible_organization_for_ressource` nicht angelegt — sie
ermittelt die verantwortliche Stelle zu einer Ressource und wird von der
Metadatenausgabe benutzt.

### 3.4 Ersetzte Einspielmethode

`postgis.sql`, `spatial_ref_sys.sql`, `topology.sql` wurden als Dateien
eingespielt. Diese Dateien liefert PostGIS 3.5 nicht mehr aus; ersetzt durch
`CREATE EXTENSION postgis` / `postgis_topology`. Ergebnis ist identisch.

### 3.5 Ehrliche Fehlerauswertung

Die mitgelieferten Schemadateien sind **Update**-Skripte, keine
Installationsskripte. Auf einer leeren Datenbank erzeugen sie zwangsläufig
Meldungen (`DROP` auf noch nicht existierende Views, doppelte Spalten,
GUI-Elemente vor ihrer GUI) — das war in der Altinstallation genauso.

`scripts/bootstrap-db.sh` sammelt alle Datenbankfehler und trennt sie in
**erwartet** und **unerwartet**. Anschließend prüft es verbindlich, dass alle
elf GUIs und die drei Standardnutzer vorhanden sind, und bricht sonst ab.
Vorher war ein unvollständiger Bootstrap nicht von einem vollständigen zu
unterscheiden.

Aktueller Stand: **79 erwartete Meldungen, 0 unerwartete**,
110 Tabellen, 36 GUIs, 3 Nutzer.

---

## 4. Sessions — die Kopplung Django ↔ Mapbender

Django und Mapbender teilen sich **eine** PHP-Session (Cookie `MAPBENDER`).
Mapbender schreibt sie, Django liest sie PHP-serialisiert mit `phpserialize`.

**Warum das beim PHP-Wechsel bricht** (der vom Auftraggeber berichtete Punkt):

1. `lib/class_Mapbender_session.php` prüft in `storageExists()` per
   `new Memcache` — die PECL-Extension **`memcache`** (nicht `memcached`) ist
   unter PHP 8 nicht mehr nutzbar.
2. Der Session-Key-Präfix von `php-memcached` änderte sich zwischen Versionen
   (`memc.sess.` → `memc.sess.key.`). Der Code kommentiert das selbst als
   bekannte Fehlerquelle (`Geoportal/utils/php_session_data.py`, Zeilen 22–25).
   Folge: Nutzer sind angemeldet, das Portal zeigt es nicht.

**Umstellung auf dateibasierte Sessions.** Grundlage ist die upstream vorhandene,
nie nach `master` gemergte Implementierung (Commit `4c742b1`, Branch
`file_based_sessions`). PHP legt Sessions unter `SESSION_SAVE_PATH` ab, Django
liest dieselben Dateien. memcached entfällt als Abhängigkeit vollständig.

`SESSION_BACKEND=memcached` bleibt als Betriebsart erhalten — sie wird
gebraucht, wenn mehrere Anwendungsserver dieselbe Session sehen müssen. Dann
kommt `php8.4-memcached` zum Einsatz, nicht die tote `memcache`-Extension.

*(Umsetzungsdetails folgen in Abschnitt 6, sobald die Phase abgeschlossen ist.)*

---

## 5. Python-Abhängigkeiten

Entfallen: `captcha==0.3` (versehentliche Fremdbibliothek — die App `captcha`
in `INSTALLED_APPS` stammt aus `django-simple-captcha`), `psycopg2` +
`psycopg2-binary` (durch psycopg 3 ersetzt), `certifi`/`chardet`/`idna`/
`urllib3`/`six`/`pytz` (transitiv bzw. unter Python 3.13 überflüssig),
`debugpy` (Entwicklungswerkzeug, gehört nicht in die Laufzeitabhängigkeiten).

Ergänzt: `gunicorn`, `crispy-bootstrap4`.

Zu `crispy-forms`: geprüft, dass weder `|crispy`, `{% crispy %}` noch
`as_crispy_field` in irgendeinem Template benutzt werden — die Formulare werden
in `crispy_form_no_action.html` von Hand über `{% for field in form %}`
gerendert. Der Sprung auf crispy-forms 2.x ist daher risikolos; der
Template-Pack wird nur mitinstalliert, damit Djangos Systemprüfung durchläuft.

---

## 6. Webserver

`resources/systemconfigs/geoportal-apache.conf` → `docker/portal/apache/geoportal.conf`.

Übernommen: alle Rewrite-Regeln für persistente URIs (`/layer/`, `/wms/`,
`/wmc/`, `/dataset/`, `/registry/wfs/`, `/icons/maki/`), die mobilemap2-API,
OWS-Proxy, `http_auth`, Digest-Auth für `/tools`, Mapserver-CGI.

Geändert:

- **Apache-2.2-Syntax ersetzt.** `Order`/`Allow from` → `Require`. Die alten
  Direktiven mischen sich schlecht mit 2.4-Direktiven im selben Block.
- **Django-Anbindung.** `WSGIScriptAlias /` → `RewriteRule ... [P]` auf
  gunicorn, mit negativem Lookahead für alle PHP-Pfade. Funktional gleich:
  alles, was nicht Mapbender ist, geht an Django.
- **`/mediawiki` wird durchgereicht.** Der Django-Code holt Artikel fest über
  `127.0.0.1/mediawiki/index.php/<Titel>`
  (`useroperations_helper.get_wiki_body_content`), und die vom Wiki gelieferten
  Links zeigen ebenfalls dorthin. Statt den Code zu ändern, reicht der Portal-VHost
  den Pfad an den Wiki-Dienst weiter. Damit funktioniert das Wiki auch, wenn es
  auf einem anderen Server läuft.
- **`X-Frame-Options` wird bewusst nicht global gesetzt.** Das Portal bettet den
  Kartenclient per iframe ein; eine globale Regel würde den Viewer zerstören.
  Im Original war die Zeile aus demselben Grund auskommentiert.

---

## 7. Noch offen

Die folgenden Phasen laufen; dieses Dokument wird fortgeschrieben.

- Mapbender-Quelltext auf PHP 8.4 (Phase 4)
- Django-Quelltext auf 5.2 (Phase 5)
- MediaWiki-Integration (Phase 6)
- Funktionstests (Phasen 7–9)
- Migrationswerkzeuge (Phase 10)
