# Migration einer bestehenden GeoPortal.rlp-Installation

Diese Anleitung führt eine laufende Altinstallation (Debian 11, PHP 7.4,
PostgreSQL 13 / PostGIS 3.1) auf den neuen Stand (Debian 13, PHP 8.4,
PostgreSQL 17 / PostGIS 3.5).

**Die Migration läuft in zwei getrennten Schritten:** Datenbank und Anwendung.
Beide sind unabhängig voneinander ausführbar und wiederholbar. Wenn einer
schiefgeht, bleibt der andere davon unberührt.

> **Die Altinstanz wird zu keinem Zeitpunkt verändert.** Beide Werkzeuge lesen
> nur. Ein Rückweg besteht deshalb immer darin, die alte Installation
> einfach weiterlaufen zu lassen.

---

## Überblick

| Schritt | Werkzeug | Dauer (Richtwert) | Ausfallzeit |
|---|---|---|---|
| 0. Vorbereitung | — | 30 min | keine |
| 1. Probelauf | beide | 1–3 h | keine |
| 2. Datenbank übertragen | `migrate-database.sh` | 10 min – 2 h | keine (Altinstanz läuft weiter) |
| 3. Anwendung übertragen | `migrate-application.sh` | 15 min | keine |
| 4. Prüfen | `tests/` | 30 min | keine |
| 5. Umschalten | DNS/Loadbalancer | Minuten | **kurz** |

Der eigentliche Wechsel ist nur der letzte Schritt. Alles davor geschieht
parallel zum laufenden Betrieb.

---

## Schritt 0 — Vorbereitung

### 0.1 Was Sie brauchen

- Zugang zur Altinstanz (SSH und Datenbank, lesend genügt)
- Einen Rechner für die Neuinstallation mit Docker **oder** Debian 13
- Ausgehenden Internetzugang für das Laden externer Dienste

### 0.2 Bestand der Altinstanz aufnehmen

Notieren Sie sich diese Zahlen — nach der Migration müssen sie übereinstimmen:

```sql
SELECT 'Nutzer',    count(*) FROM mb_user
UNION ALL SELECT 'Gruppen',       count(*) FROM mb_group
UNION ALL SELECT 'Oberflächen',   count(*) FROM gui
UNION ALL SELECT 'WMS',           count(*) FROM wms
UNION ALL SELECT 'Layer',         count(*) FROM layer
UNION ALL SELECT 'WFS',           count(*) FROM wfs
UNION ALL SELECT 'Featuretypes',  count(*) FROM wfs_featuretype
UNION ALL SELECT 'Kartenzusammenstellungen', count(*) FROM mb_user_wmc
UNION ALL SELECT 'Metadatensätze', count(*) FROM mb_metadata;
```

### 0.3 Eigene Anpassungen erfassen

Prüfen Sie, ob am **Programmcode** der Altinstanz etwas geändert wurde. Solche
Änderungen können nicht einfach zurückkopiert werden — die neuen Dateien
enthalten die PHP-8-Anpassungen.

```bash
# Falls die Altinstallation eine solche Liste pflegt:
cat /data/custom_files.txt

# Sonst gegen den Auslieferungsstand vergleichen:
cd /data/mapbender && git status --short 2>/dev/null
cd /data/GeoPortal.rlp && git status --short 2>/dev/null
```

Notieren Sie jede Abweichung. In Schritt 3 werden sie einzeln nachgezogen.

### 0.4 Neuinstallation aufsetzen

```bash
git clone https://github.com/bmetallica/geoportal-modern.git
cd geoportal-modern
cp .env.example .env
```

In `.env` **mindestens** setzen:

```ini
DJANGO_SECRET_KEY=<python3 -c "import secrets;print(secrets.token_urlsafe(64))">
SQL_ADMIN_PASSWORD=<eigenes Passwort>
SQL_PASSWORD=<Passwort der Altinstanz, siehe Schritt 3.1>
GEOPORTAL_HOSTNAME=<Hostname, unter dem das Portal erreichbar ist>
SERVER_URL=http://<Hostname>
```

```bash
docker compose up -d
```

Prüfen, dass die leere Neuinstallation läuft, **bevor** Daten übertragen werden:

```bash
python3 tests/functional_test.py
```

---

## Schritt 1 — Probelauf (dringend empfohlen)

Führen Sie die gesamte Migration einmal auf einem Testrechner durch. Damit
wissen Sie vor dem Ernstfall, wie lange es dauert und wo es hakt.

```bash
migration/migrate-application.sh analyze --src-ssh root@altserver:/data
```

Das ändert nichts und zeigt:

- welche Verzeichnisse übertragen werden und wie groß sie sind
- welche Werte aus der alten `mapbender.conf` in die `.env` gehören
- ob eigene Anpassungen am Programmcode vorliegen

---

## Schritt 2 — Datenbank übertragen

### 2.1 In einem Zug

```bash
migration/migrate-database.sh full \
    --src-host altserver.example.de \
    --src-user postgres \
    --src-db mapbender \
    --dst-docker postgis \
    --drop
```

`--drop` leert die Zieldatenbank vorher. Das ist bei einer frischen
Installation richtig — bei einem zweiten Anlauf ebenso, weil sonst Reste des
ersten Versuchs zurückbleiben.

### 2.2 Getrennt, wenn die Altinstanz von außen nicht erreichbar ist

```bash
# Auf dem Altserver
migration/migrate-database.sh dump --src-ssh root@altserver.example.de \
    --dump-file /tmp/geoportal.dump

# Datei übertragen, dann auf dem neuen Rechner
migration/migrate-database.sh restore --dst-docker postgis \
    --dump-file /tmp/geoportal.dump --drop
```

### 2.3 Was dabei geschieht

| Schritt | Warum |
|---|---|
| PostGIS in **Ziel**-Version anlegen | Die Tabellen enthalten Spalten vom Typ `geometry`; ohne die Erweiterung schlägt der Import fehl |
| `topology` und `spatial_ref_sys` **ausschließen** | Beides bringt PostGIS 3.5 selbst mit, in neuerer Fassung. Der alte Stand würde die neue Erweiterung überschreiben |
| Kompatibilitätsschicht einspielen | Mapbender ruft Geometriefunktionen ohne `ST_`-Präfix auf (`astext`, `transform`, `srid`, …). PostGIS lieferte diese bis 2.x über `legacy.sql`; 3.x nicht mehr |
| Eigentümer vereinheitlichen | Die Rollennamen der Altinstanz können abweichen |
| Sequenzen nachziehen | **Der häufigste Fehler nach einer Migration:** der Zähler steht unter dem höchsten vergebenen Wert, und das nächste Anlegen eines Dienstes bricht mit einer Schlüsselverletzung ab |
| Materialisierte Sichten neu aufbauen | Der Suchkatalog liest daraus; ein Abzug enthält die Definition, aber keinen Inhalt |

### 2.4 Django-Migrationen anwenden

```bash
docker compose exec portal python manage.py migrate
```

### 2.5 Ergebnis prüfen

```bash
migration/migrate-database.sh verify --dst-docker postgis
```

Vergleichen Sie die ausgegebenen Zahlen mit Schritt 0.2. **Sie müssen
übereinstimmen.**

---

## Schritt 3 — Anwendung übertragen

### 3.1 Einstellungen übernehmen

```bash
migration/migrate-application.sh analyze --src-ssh root@altserver:/data
```

Die Ausgabe unter *„Abweichende Einstellungen"* ist bereits im Format der
`.env`. Tragen Sie die Zeilen dort ein.

> **Die alte `mapbender.conf` wird bewusst nicht zurückkopiert.** Sie enthält
> Fehler, die in der neuen Vorlage behoben sind — unter anderem ein fest
> verdrahtetes `https://` in `LOGIN` (eine HTTP-Installation leitete damit bei
> jedem Zugriff auf eine geschützte Oberfläche ins Leere) und den nie ersetzten
> Platzhalter `<ip or name>` in `OWSPROXY`. Die alte Datei wird zum
> Nachschlagen unter `migration/alte-konfiguration/` abgelegt.

### 3.2 Dateien übertragen

```bash
migration/migrate-application.sh full \
    --src-ssh root@altserver:/data \
    --dst-docker portal
```

Übernommen werden:

| Verzeichnis | Inhalt |
|---|---|
| `mapbender/http/geoportal` | Branding, Logos, Vorschaubilder, Meldungen |
| `mapbender/metadata` | erzeugte ISO-Metadatendokumente |
| `mapbender/http/tmp/wmc` | gespeicherte Kartenzusammenstellungen |
| `GeoPortal.rlp/templates` | überschriebene Seitenvorlagen |
| `useroperations/static/.../images`, `.../css` | Logos und Farbschema |

**Nicht** übernommen wird der Programmcode unter `mapbender/http`,
`mapbender/lib`, `mapbender/core` und `Geoportal/settings.py` — die neue Fassung
enthält die PHP-8- und Django-5-Anpassungen.

### 3.3 Eigene Codeanpassungen nachziehen

Für jede in Schritt 0.3 notierte Datei: die Änderung **inhaltlich** auf die neue
Fassung übertragen, nicht die Datei kopieren.

```bash
diff -u /pfad/zur/neuen/datei.php /tmp/alt/datei.php
```

### 3.4 Konfiguration neu erzeugen

```bash
docker compose exec portal bash -c 'MB_FORCE_CONFIG=1 /opt/geoportal/scripts/render-config.sh'
docker compose restart portal
```

---

## Schritt 4 — MediaWiki (falls vorhanden)

Das Wiki wird separat übertragen, weil es eine eigene Datenbank hat.

```bash
# Auf der Altinstanz
mysqldump -u root -p --default-character-set=utf8mb4 <wiki-datenbank> > wiki.sql
tar czf wiki-images.tar.gz -C /var/lib/mediawiki images

# Auf der Neuinstallation
docker compose exec -T mariadb mysql -u root -p"$WIKI_DB_ROOT_PASSWORD" \
    "$WIKI_DB_NAME" < wiki.sql
docker compose cp wiki-images.tar.gz mediawiki:/tmp/
docker compose exec mediawiki bash -c 'tar xzf /tmp/wiki-images.tar.gz -C /var/lib/mediawiki'

# Schema auf die neue MediaWiki-Version heben
docker compose exec mediawiki php /var/lib/mediawiki/maintenance/run.php update --quick
docker compose exec mediawiki chown -R www-data:www-data /var/lib/mediawiki/images
```

---

## Schritt 5 — Prüfen

### 5.1 Automatisch

```bash
python3 tests/functional_test.py     # alle Oberflächen und Routen
./tests/ows_test.sh                  # Registrierung echter externer Dienste
```

### 5.2 Von Hand — das, was Automatik nicht abdeckt

- [ ] Anmeldung mit einem **echten** Nutzerkonto der Altinstanz
- [ ] Nach der Anmeldung erscheinen **die eigenen** Oberflächen, nicht nur die Standardoberfläche
- [ ] Eine gespeicherte Kartenzusammenstellung lädt und zeigt dieselben Ebenen
- [ ] Ein zugriffsgeschützter Dienst ist über `/owsproxy` erreichbar
- [ ] Suche nach einem bekannten Begriff liefert die erwarteten Treffer
- [ ] Metadatenanzeige eines bekannten Dienstes ist vollständig
- [ ] Registrierung eines neuen Dienstes funktioniert (prüft die Sequenzen!)
- [ ] Passwort-Zurücksetzen versendet eine E-Mail
- [ ] Artikelseiten aus dem Wiki werden eingebettet

### 5.3 Protokoll ansehen

```bash
docker compose exec portal tail -100 /data/mapbender/log/php_error.log | grep -E "Fatal|Uncaught"
```

Hier darf **nichts** stehen. Warnungen und Deprecation-Meldungen sind
unbedenklich (siehe `handover.md`, Abschnitt 9).

---

## Schritt 6 — Umschalten

1. Altinstanz in den Nur-Lese-Betrieb versetzen oder Anmeldung sperren
2. Datenbank-Migration **erneut** ausführen (`--drop`), damit die zwischenzeitlich
   entstandenen Änderungen mitkommen
3. Schritt 5 wiederholen
4. DNS bzw. Loadbalancer umstellen
5. Altinstanz noch mindestens zwei Wochen aufbewahren

---

## Rückweg

Es gibt keinen „Zurück"-Knopf — er wird auch nicht gebraucht, weil die
Altinstanz unangetastet bleibt:

1. DNS auf die Altinstanz zurückstellen
2. Alles, was in der Zwischenzeit in der Neuinstallation entstanden ist, geht
   verloren — deshalb Schritt 6.1 (Anmeldung sperren) ernst nehmen

---

## Häufige Probleme

| Symptom | Ursache | Abhilfe |
|---|---|---|
| „duplicate key value violates unique constraint" beim Anlegen eines Dienstes | Sequenzzähler steht zu niedrig | `migrate-database.sh restore` zieht sie nach; einzeln: `SELECT setval('wms_wms_id_seq', (SELECT max(wms_id) FROM wms));` |
| „function astext(geometry) does not exist" | Kompatibilitätsschicht fehlt | `psql -f scripts/sql/postgis-legacy-compat.sql` |
| Suche liefert keine Treffer | materialisierte Sichten leer | `REFRESH MATERIALIZED VIEW search_wms_view;` usw., oder `migrate-database.sh restore` erneut |
| Angemeldete Nutzer sehen nur die Standardoberfläche | `guiapi.php` fehlt | `docker compose exec portal /opt/geoportal/scripts/install-app-files.sh` |
| Umleitung nach `https://` obwohl HTTP betrieben | alte `mapbender.conf` zurückkopiert | `MB_FORCE_CONFIG=1 scripts/render-config.sh` |
| Anmeldung wird im Portal nicht angezeigt | `SESSION_NAME` weicht ab | Wert in `.env` **und** `mapbender.conf` vergleichen |
| Umlaute falsch dargestellt | Zeichensatz beim Abzug | Abzug mit `--encoding=UTF8` erneut erstellen |

---

## Was die Werkzeuge **nicht** tun

Bewusst ausgeklammert, weil es sich nicht zuverlässig automatisieren lässt:

- **Eigene Änderungen am Programmcode** — müssen inhaltlich nachgezogen werden
- **Cronjobs** — die Altinstallation richtete 13 Stück ein (`install.bash`,
  Zeile 812–915). Sie sind in `deploy/cron/` neu abgebildet und müssen dort
  aktiviert werden
- **Apache-Anpassungen** außerhalb des mitgelieferten VirtualHost
- **TLS-Zertifikate**
- **Firewall- und Proxyregeln**
