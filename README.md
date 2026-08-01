# GeoPortal.rlp — modernisiert

GeoPortal.rlp auf **Debian 13**, **PHP 8.4**, **Python 3.13 / Django 5.2 LTS**
und **PostgreSQL 17 / PostGIS 3.5**. Mapbender bleibt bei **2.8**.

Ausgangspunkt war der Stand von [mrmap-community/GeoPortal.rlp](https://github.com/mrmap-community/GeoPortal.rlp)
und [Mapbender 2.8](https://github.com/mrmap-community/Mapbender2.8) auf Debian 11
mit PHP 7.4. Die Fachlogik ist unverändert; geändert wurde nur, was unter den
neuen Versionen sonst nicht liefe. Jede Änderung ist in
[`aenderungen.md`](aenderungen.md) begründet.

---

## Schnellstart

```bash
git clone https://github.com/bmetallica/geoportal-modern.git
cd geoportal-modern
cp .env.example .env
```

In `.env` mindestens setzen:

```ini
DJANGO_SECRET_KEY=<python3 -c "import secrets;print(secrets.token_urlsafe(64))">
SQL_ADMIN_PASSWORD=<eigenes Passwort>
```

```bash
docker compose up -d
```

Nach etwa zwei Minuten:

- Portal — <http://localhost:8100>
- Kartenclient — <http://localhost:8100/mapbender/frames/login.php>
- Wiki — <http://localhost:8100/mediawiki>

Anmeldung `root` / `root` — **bitte sofort ändern.**

### Zugriff aus dem Netz

Voreingestellt ist nur `localhost`. Für den Zugriff aus einem Netz in `.env`:

```ini
TRUSTED_NETWORKS=192.168.66.0/24          # CIDR erlaubt, komma-getrennt
GEOPORTAL_HOSTNAME=192.168.66.23:8100     # Adresse, unter der das Portal erreichbar ist
GEOPORTAL_SERVERNAME=192.168.66.23
SERVER_URL=http://192.168.66.23:8100
WIKI_SERVER=http://192.168.66.23:8100
```

`TRUSTED_NETWORKS` versorgt vier Stellen gleichzeitig: `ALLOWED_HOSTS` und
`CSRF_TRUSTED_ORIGINS` von Django sowie `HOSTNAME_WHITELIST` und
`NOT_PROXY_HOSTS` in `mapbender.conf`. Ohne den Eintrag antwortet Django mit
**HTTP 400**.

```bash
docker compose exec portal bash -c 'MB_FORCE_CONFIG=1 /opt/geoportal/scripts/render-config.sh'
docker compose restart portal mediawiki
```

---

## Betriebsarten

Docker ist der Entwicklungs- und Testweg. Für den Produktivbetrieb gibt es die
native Installation; beide benutzen dieselben Skripte unter `scripts/` und
dieselbe Konfigurationsdatei, damit sie nicht auseinanderlaufen können.

### Ohne Docker

```bash
cp .env.example /etc/geoportal/geoportal.env
# Werte anpassen
sudo deploy/bare-metal/install.sh
```

### Anwendungs- und Datenbankserver getrennt

`SQL_HOST` ist die einzige Stelle, an der das eingestellt wird.

```bash
# Anwendungsserver, Datenbank liegt woanders
sudo deploy/bare-metal/install.sh --no-database
```

Im Docker-Stack: `SQL_HOST` in `.env` setzen und den `postgis`-Dienst nicht
mitstarten.

---

## Prüfen

```bash
python3 tests/functional_test.py     # alle Routen und Oberflächen (HTTP)
./tests/browser/run.sh               # echtes Chromium: zeigt die Seite auch etwas an?
./tests/ows_test.sh                  # echte externe WMS/WFS (braucht Internet)
```

Der Browsertest ist der wichtigste der drei: Statuscodes allein unterscheiden
eine leere Seite nicht von einer funktionierenden. Er prüft je Seite sichtbaren
Inhalt über alle Rahmen, Bedienelemente, Konsolenfehler und fehlgeschlagene
Unterressourcen — einmal als Gast und einmal angemeldet.

Beide Suiten prüfen nicht nur Statuscodes: Eine Antwort mit HTTP 200, die in
Wahrheit eine PHP-Fehlermeldung enthält, gilt als Fehlschlag, und nach jedem
Aufruf wird das PHP-Fehlerprotokoll ausgewertet.

Aktueller Stand: **67 von 67** HTTP-Tests, **36 von 36** Browsertests,
**19 von 19** OWS-Tests — geprüft nach vollständigem Neuaufbau von leeren
Volumes.

---

## Migration einer bestehenden Installation

Datenbank und Anwendung werden getrennt übertragen.

```bash
migration/migrate-application.sh analyze --src-ssh root@altserver:/data   # nur ansehen
migration/migrate-database.sh    full --src-host altserver --dst-docker postgis --drop
migration/migrate-application.sh full --src-ssh root@altserver:/data --dst-docker portal
```

Ausführlich: [`migration/MIGRATION.md`](migration/MIGRATION.md)

Die Altinstanz wird dabei zu keinem Zeitpunkt verändert.

---

## Aufbau des Repos

```
app/geoportal        Django-Anwendung
app/mapbender        Mapbender 2.8
scripts/             gemeinsame Installations- und Wartungsskripte
  bootstrap-db.sh        Datenbank aufsetzen
  render-config.sh       mapbender.conf aus den -dist-Vorlagen erzeugen
  install-app-files.sh   PHP-Helfer in den Mapbender-Baum verteilen
  php84-scan.py          Bestandsaufnahme PHP-8-Unverträglichkeiten
  php84-migrate.py       mechanische Quelltextkorrekturen
  sql/                   PostGIS-Kompatibilitätsschicht
docker/              Container (portal, mediawiki)
deploy/bare-metal/   Installation ohne Container
deploy/cron/         regelmäßige Aufgaben
migration/           Übernahme einer Altinstallation
tests/               Funktionstests
docs/                Architektur und Hintergründe
```

---

## Dokumentation

| Datei | Inhalt |
|---|---|
| [`ROADMAP.md`](ROADMAP.md) | Ausgangslage, Analyse, Vorgehen |
| [`aenderungen.md`](aenderungen.md) | **jede** Änderung mit Begründung |
| [`handover.md`](handover.md) | Fortsetzung in einer neuen Sitzung |
| [`docs/ARCHITEKTUR.md`](docs/ARCHITEKTUR.md) | Aufbau, Kopplungen, empfindliche Stellen |
| [`migration/MIGRATION.md`](migration/MIGRATION.md) | Übernahme einer Altinstallation |
| [`docs/wiki-legacy/`](docs/wiki-legacy/) | übernommene Wiki-Dokumentation |

---

## Die wichtigsten Änderungen in Kürze

| Bereich | Vorher | Jetzt |
|---|---|---|
| Betriebssystem | Debian 11 | Debian 13 |
| PHP | 7.4 | 8.4 |
| Python / Django | 3.11 / 3.2 | 3.13 / 5.2 LTS |
| PostgreSQL / PostGIS | 13 / 3.1 | 17 / 3.5 |
| Sessionspeicher | memcached | Dateien (umschaltbar) |
| WSGI | mod_wsgi | gunicorn hinter Apache |
| Konfiguration | Werte im Quelltext | eine `.env` |
| Installation | `install.bash`, 72 KB | gemeinsame Skripte für beide Wege |

Drei Dinge, ohne die nichts läuft:

1. **`core/php8-compat.php`** — stellt die von PHP entfernten Funktionen
   wieder her (~230 Aufrufstellen im Bestand)
2. **`scripts/sql/postgis-legacy-compat.sql`** — Mapbender ruft
   Geometriefunktionen ohne `ST_`-Präfix auf; PostGIS 3 liefert diese Namen
   nicht mehr mit
3. **Dateibasierte Sessions** — die `memcache`-Erweiterung gibt es für PHP 8
   nicht mehr

---

## Herkunft und Lizenz

Fortführung von [GeoPortal.rlp](https://github.com/mrmap-community/GeoPortal.rlp)
und [Mapbender 2.8](https://github.com/mrmap-community/Mapbender2.8).
Lizenz unverändert, siehe [`app/geoportal/LICENCE`](app/geoportal/LICENCE)
und [`app/mapbender/LICENSE`](app/mapbender/LICENSE).
