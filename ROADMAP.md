# Roadmap — Modernisierung GeoPortal.rlp

**Stand:** 2026-08-01 · **Ziel:** Vollständig lauffähiger, containerisierter GeoPortal.rlp-Stack
auf Debian 13 (Trixie) mit PHP 8.4, Python 3.13 / Django 5.2 LTS und PostgreSQL 17 / PostGIS 3.5 —
bei **unveränderter Fachmechanik**.

---

## 1. Ausgangslage (Analyse-Ergebnis)

### 1.1 Was das Projekt tatsächlich ist

GeoPortal.rlp ist **kein** einzelnes Django-Projekt, sondern ein zweiteiliger Verbund:

| Komponente | Sprache | Umfang | Rolle |
|---|---|---|---|
| **GeoPortal.rlp** (`app/geoportal`) | Python / Django 3.2 | ~6.200 LOC | Portal-Frontend: Startseite, Suchkatalog, Nutzerverwaltung, News, Artikel |
| **Mapbender 2.8** (`app/mapbender`) | PHP 7.4 | **~311.400 LOC** in **1.122 Dateien** | Kartenclient, OWS-Registrierung, Admin-GUIs, OWS-Security-Proxy, Metadaten, WMC/KML/Print |
| **MediaWiki** | PHP | extern | Liefert Artikel-/Hilfeseiten, die das Portal transparent einbettet |

Dazu ~3.085 JavaScript-Dateien in Mapbender.

> **Festlegung:** Mapbender bleibt bei **2.8**. Ein Wechsel auf Mapbender 3 ist ausgeschlossen —
> GeoPortal.rlp greift direkt auf das MB-2.8-Datenbankschema zu (`mapbender`-Schema, Modelle in
> `useroperations/models.py`), ein Schemawechsel wäre eine Neuentwicklung, keine Migration.

### 1.2 Die kritische Kopplung: Session-Sharing

Django und Mapbender teilen sich **eine PHP-Session**. Der Ablauf:

1. Mapbender (PHP) legt die Session an, Cookie-Name `MAPBENDER` (`SESSION_NAME` in `mapbender.conf`).
2. Django liest denselben Cookie und holt die **PHP-serialisierten** Session-Daten
   (`Geoportal/utils/php_session_data.py`) — bisher aus **memcached** über den Key
   `memc.sess.key.<sid>`, geparst mit `phpserialize`.
3. Schreibende Zugriffe aus Django laufen über einen HTTP-Rückkanal nach PHP:
   `mapbender/php/mod_sessionWrapper.php?operation=set&key=…`.

**Das ist die Sollbruchstelle beim PHP-Versionswechsel** — und exakt der vom Nutzer berichtete
Schmerzpunkt. Zwei belegte Ursachen:

- Die PECL-Extension **`memcache`** (nicht `memcached`), die `class_Mapbender_session.php` in
  `storageExists()` per `new Memcache` verwendet, **existiert für PHP 8 nicht mehr**.
- Der Session-Key-Präfix von `php-memcached` änderte sich zwischen Versionen
  (`memc.sess.` → `memc.sess.key.`). Der Code kommentiert das selbst als bekannte Fehlerquelle
  (`php_session_data.py`, Zeilen 22–25). Folge: Nutzer sind eingeloggt, das Portal zeigt es nicht.

**Lösung:** Umstellung auf **dateibasierte PHP-Sessions** auf einem gemeinsamen Volume.
Upstream existiert dafür bereits eine — nie nach `master` gemergte — Implementierung
(Commit `4c742b1`, Branche `file_based_sessions` / `file_based_session_support`). Diese wird als
Grundlage übernommen, auf PHP 8.4 gehoben und zum Standardpfad gemacht. Memcached entfällt damit
als Abhängigkeit vollständig.

### 1.3 PHP-8-Blocker im Altcode (gemessen)

Vorab-Scan über `app/mapbender`:

| Muster | Treffer | Status in PHP 8.4 |
|---|---|---|
| `each()` | 68 Fundstellen | **entfernt** (fatal) |
| `split()` | 217 Fundstellen (roh, inkl. False Positives) | **entfernt** (fatal) |
| `create_function()` | 7 Fundstellen | **entfernt** (fatal) |
| `ereg`/`eregi` | 1 Fundstelle | **entfernt** (fatal) |
| `mysql_*` (alte Ext) | 225 Fundstellen | **entfernt** (fatal) |
| `utf8_encode` / `utf8_decode` | 14 / 20 Dateien | deprecated (8.2) |
| `$HTTP_*_VARS` | 4 Dateien | entfernt |
| `get_magic_quotes_*` | 5 Dateien | entfernt |
| `Memcache`-Klasse | Session-Layer | Extension nicht verfügbar |

Hinzu kommen die nicht per Grep zählbaren Klassen von Brüchen, die erst zur Laufzeit auffallen:
implizit nullable Parameter, dynamische Objekt-Properties (8.2 deprecated), geänderte
String↔Zahl-Vergleichssemantik (8.0), `curly brace` String-Offsets, geänderte
Default-Fehlerbehandlung (Warnings → Errors), `libxml`-Verhalten.

> **Konsequenz für die Arbeitsweise:** Ein reiner Syntax-Check (`php -l`) findet nur einen Bruchteil.
> Deshalb wird jede Funktionsgruppe zusätzlich **zur Laufzeit** gegen ein Voll-Setup getestet
> (Phase 8–10), mit `error_reporting = E_ALL` und Logauswertung auf Fatals/Warnings.

### 1.4 Abgelöste Alt-Infrastruktur

`resources/maintenance/install.bash` (72 KB) ist die faktische Systemdokumentation. Sie richtet ein:
Debian 11, Apache 2 + `mod_php7.4` + `mod_wsgi`, PostgreSQL 13/PostGIS 3.1, MySQL + MediaWiki,
memcached, phpPgAdmin, 13 Cronjobs, Digest-Auth für `/tools`, Rewrite-Regeln für persistente URIs
(`/layer/…`, `/wms/…`, `/wmc/…`, `/dataset/…`, `/registry/wfs/…`), OWS-Proxy und `http_auth`.
Diese Logik wird nach Docker überführt, **nicht** neu erfunden.

---

## 2. Zielarchitektur

```
                       Host-Port 8100
                             │
                 ┌───────────▼────────────┐
                 │  portal (Debian 13)    │
                 │  Apache 2.4            │
                 │   ├─ PHP 8.4 (FPM)     │──► Mapbender 2.8   /mapbender, /owsproxy,
                 │   │                    │                    /http_auth, /tools
                 │   └─ mod_wsgi/gunicorn │──► Django 5.2      /, /search, /news, /manage
                 └────┬──────────┬────────┘
                      │          │
      shared volume:  │          │  (PHP-Session-Dateien, tmp/wmc, Logs)
      php-sessions ───┘          │
                                 │
        ┌────────────────────────┼──────────────────────┐
        │                        │                      │
┌───────▼────────┐      ┌────────▼────────┐    ┌────────▼────────┐
│ postgis        │      │ mariadb         │    │ mediawiki       │
│ PG 17 / PostGIS│      │ (nur f. Wiki)   │◄───│ (Artikelseiten) │
│ 3.5            │      └─────────────────┘    └─────────────────┘
│ Schemas:       │
│  mapbender     │
│  django        │
│  public        │
└────────────────┘
```

**Festlegungen (mit Nutzer abgestimmt):**

- **PHP 8.4** aus Debian 13 nativ — keine Fremdquelle.
- **MediaWiki + MariaDB** als eigene Container, damit Artikelseiten real testbar sind.
- **Voll-Setup** der Datenbank wie `install.bash`: alle GUIs, alle Standardnutzer, echte
  externe Dienste — damit wirklich alle Oberflächen getestet werden können.
- Host-Port **8100** (geprüft frei; 8080/8086/8099/3000/5432 sind auf diesem Host belegt).
- Postgres wird **nicht** auf den Host veröffentlicht (nur intern), optional per Profil.

---

## 3. Phasen

Jede Phase endet mit einem lauffähigen Zustand und einem Eintrag in `aenderungen.md`.
Phasen mit ★ schließen mit einem `handover.md`-Meilenstein ab.

### Phase 0 — Analyse & Projektaufsatz ★
- [x] Quellen beschafft (GeoPortal.rlp `master`, Mapbender 2.8), Architektur verstanden
- [x] PHP-8-Blocker quantifiziert, Session-Kopplung analysiert
- [x] Netz-Egress zu externen OWS-Diensten verifiziert (geoportal.rlp.de, sgx.geodatenzentrum.de → HTTP 200)
- [ ] Repo-Struktur `geoportal-modern/`, GitHub-Repo unter `bmetallica`, Initial-Push
- [ ] `ROADMAP.md` (dieses Dokument)

### Phase 1 — Docker-Basisinfrastruktur
- [ ] `docker/portal/Dockerfile`: Debian 13, Apache 2.4, PHP 8.4-FPM + Extensions
      (pgsql, gd, curl, mbstring, xml, zip, intl, imagick, apcu), Python 3.13 venv,
      GDAL, mapserver-CGI
- [ ] Apache-VHost aus `geoportal-apache.conf` überführt: alle Rewrites, Aliase,
      OWS-Proxy, `http_auth`, Digest-Auth, WSGI/FPM-Anbindung
- [ ] `postgis/postgis:17-3.5`, `mariadb`, `mediawiki` Container
- [ ] `docker-compose.yml` + `.env.example`, Port 8100, benannte Volumes
- [ ] Healthchecks + geordnete Startreihenfolge (ersetzt `wait_db.sh`)

### Phase 2 — Datenbank-Bootstrap
- [ ] Idempotentes Init-Skript ersetzt den DB-Teil von `install.bash`
- [ ] PostGIS-Extensions statt der alten `postgis.sql`/`legacy.sql`-Dateien (PG17-tauglich)
- [ ] MB-2.8-Basisschema + **alle** Update-SQLs 2.5 → 2.8 in korrekter Reihenfolge
- [ ] `geoportal_database_adoption_1.sql` / `_2.sql` mit Variablensubstitution
- [ ] Alle GUI-SQLs einspielen
- [ ] Django-Migrationen, Navigation-Fixture, Superuser

### Phase 3 — Session-Handling ★
- [ ] Dateibasierte PHP-Sessions als Standard (Upstream-Commit `4c742b1` als Basis)
- [ ] `class_Mapbender_session.php`: `Memcache` raus, `storageExists()` neu, Start/Close-Semantik
      gegen PHP 8.4 geprüft
- [ ] `php_session_data.py`: Datei-Parser, robuste Fehlerbehandlung
- [ ] `mod_sessionWrapper.php` verifizieren
- [ ] **Explizit getestet:** Login → Sessionübergabe → Anzeige im Django-Frontend → GUI-Wechsel → Logout

### Phase 4 — Mapbender auf PHP 8.4
- [ ] `php -l` über alle 1.122 Dateien, alle Syntaxfehler beseitigt
- [ ] `each()`, `split()`, `create_function()`, `ereg*`, `mysql_*`, `$HTTP_*_VARS`,
      `get_magic_quotes_*` ersetzt
- [ ] `utf8_encode`/`utf8_decode` → `mb_convert_encoding`
- [ ] Dynamische Properties, implizite Nullables, String-Offsets, Vergleichssemantik
- [ ] Laufzeitfehler-Jagd über Logauswertung bei `E_ALL`

### Phase 5 — Django 5.2 LTS auf Python 3.13
- [ ] `requirements.txt` neu, `psycopg` 3, crispy-forms 2 + Bootstrap-Template-Pack
- [ ] Breaking Changes: `url()`, `ugettext*`, `USE_L10N`, `DEFAULT_AUTO_FIELD`,
      Storages-API, `django-user-agents`-Ersatz falls inkompatibel
- [ ] Settings auf ENV umgestellt, `SECRET_KEY` aus ENV, `DEBUG` schaltbar

### Phase 6 — MediaWiki-Integration
- [ ] Wiki-Container, `LocalSettings.php`, Geoportal-Skin
- [ ] Artikelseiten `/article/<name>`, `INTERNAL_PAGES_CATEGORY`, Navigation

### Phase 7 — Funktionstest Django-Frontend
- [ ] Jede Route einzeln: Statuscode, Rendering, keine Tracebacks
- [ ] Registrierung, Aktivierung, Login, Passwort-Reset, Profil ändern/löschen, Logout
- [ ] Suchkatalog inkl. Autocomplete, gekoppelte Ressourcen, Ajax-Endpunkte

### Phase 8 — Funktionstest Mapbender-GUIs
- [ ] `Geoportal-RLP`, `Geoportal-RLP_2019`, `Geoportal-RLP_erwSuche2`
- [ ] `Administration_DE`, `PortalAdmin_DE`
- [ ] `admin_metadata`, `admin_wms/wfs/wmc_metadata`, `admin_application_metadata`,
      `admin_ows_scheduler`
- [ ] Jedes GUI-Element lädt, Kartenframe rendert, Logs frei von Fatals

### Phase 9 — Funktionstest OWS mit echten Diensten
- [ ] Externe **WMS** registrieren (`registerOwsCli.php`), GetCapabilities/GetMap/GetFeatureInfo
- [ ] Externe **WFS** registrieren, WFS-Client, DescribeFeatureType/GetFeature
- [ ] OWS-Security-Proxy `/owsproxy`, `http_auth`
- [ ] WMC speichern/laden/mergen/publizieren, KML, Print/PDF
- [ ] Metadaten: `mod_showMetadata`, `mod_dataISOMetadata`, persistente URIs
- [ ] Suchschnittstelle, Monitoring-Jobs

### Phase 10 — Migrationswerkzeuge ★
- [ ] **Datenbank-Migration** (eigenes Tool): Dump von Altinstanz (PG13/Debian 11),
      PostGIS-Upgrade, Schema-Angleichung, Import nach PG17, Sequenzen, Django-Migrationsstand
- [ ] **Anwendungs-Migration** (eigenes Tool): `mapbender/conf`, `custom_files.txt`,
      Branding unter `http/geoportal`, `tmp/wmc`, KML, Metadatenverzeichnisse, MediaWiki-Dump
- [ ] `migration/MIGRATION.md`: Schritt-für-Schritt inkl. Rollback und Verifikation

### Phase 11 — Dokumentation & Abschluss ★
- [ ] `aenderungen.md` vollständig
- [ ] Code-Dokumentation des restrukturierten Stands (Architektur, Komponenten,
      Konfiguration, Betrieb, Troubleshooting)
- [ ] Abschließendes `handover.md`

---

## 4. Risiken und wie sie adressiert werden

| Risiko | Bewertung | Gegenmaßnahme |
|---|---|---|
| Session-Bruch PHP 7.4 → 8.4 | **hoch**, vom Nutzer bestätigt | Dateibasierte Sessions, memcached entfällt; expliziter End-to-End-Test in Phase 3 |
| 311k LOC Legacy-PHP, Fehler erst zur Laufzeit | **hoch** | Statischer Scan **plus** Laufzeittest jeder GUI und jedes Moduls bei `E_ALL` |
| PHP 8.4 strenger als 8.2/8.3 | mittel | Deprecations getrennt von Fatals behandelt; Deprecation-Logging bleibt aktiv, um Folgeprobleme sichtbar zu halten |
| Externe OWS-Dienste zeitweise nicht erreichbar | mittel | Tests gegen mehrere unabhängige Anbieter; Egress vorab verifiziert |
| Verhaltensänderung statt reiner Portierung | mittel | Regel: Mechanik bleibt. Jede inhaltliche Änderung wird in `aenderungen.md` begründet |
| PG13 → PG17 Migration Altdaten | mittel | Eigenes Migrationstool mit Verifikationsschritt und Rollback-Pfad |

---

## 5. Arbeitsregeln

1. **Mechanik bleibt.** Technologien werden gehoben, Abläufe nicht umgebaut.
2. **Jede Änderung wird dokumentiert** — `aenderungen.md`, mit Grund.
3. **Nichts gilt als fertig, bevor es zur Laufzeit getestet wurde.** Ein grüner `php -l`
   ist kein Funktionsnachweis.
4. Bei jedem ★-Meilenstein: `handover.md` aktualisieren, damit in einer neuen Session
   ohne Kontextverlust weitergearbeitet werden kann.
