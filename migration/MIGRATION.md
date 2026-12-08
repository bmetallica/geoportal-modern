# Migration einer bestehenden GeoPortal.rlp-Installation

Diese Anleitung führt eine laufende Altinstallation (Debian 11, PHP 7.4,
PostgreSQL 13 / PostGIS 3.1) auf den neuen Stand.

**Zwei Zielplattformen stehen zur Wahl:**

| | PHP | PostgreSQL | PostGIS | Python |
|---|---|---|---|---|
| **Debian 13** (Vorgabe) | 8.4 | 17 | 3.5 | 3.13 |
| **Debian 12** | 8.2 | 15 | 3.3 | 3.11 |

Debian 12 trägt die neue Fassung vollständig. Alle Korrekturen der Migration
betreffen Verhalten, das sich mit **PHP 8.0** geändert hat — nicht erst mit 8.3
oder 8.4. Django 5.2 verlangt Python 3.10 oder neuer; Debian 12 liefert 3.11.

Wer Debian 13 noch zu jung findet, geht zunächst auf 12 und später weiter —
der Schritt von 12 nach 13 ist dann ein reines Betriebssystem-Upgrade ohne
Änderung an der Anwendung.

**Einstellen:**

```bash
# nativ — wird aus der Debian-Fassung abgeleitet, erzwingbar mit:
deploy/bare-metal/install.sh --php-version 8.2

# Docker — in der .env:
DEBIAN_RELEASE=bookworm
PHP_VERSION=8.2
POSTGIS_IMAGE_TAG=15-3.3
```

Es gibt **nicht einen** Migrationsweg. Je nachdem, ob die Anwendung nachher
nativ oder im Container läuft, ob Anwendung und Datenbank zusammen oder
getrennt liegen, und ob der alte Rechner angehoben oder ein neuer aufgesetzt
wird, ist die Reihenfolge eine andere.

---

## Welcher Weg ist meiner?

| | Ziel | Anwendung + DB | Rechner | Szenario |
|---|---|---|---|---|
| **A** | nativ | zusammen | derselbe, mit Debian-Upgrade | `inplace-single` |
| **B** | nativ | getrennt | dieselben, mit Debian-Upgrade | `inplace-split` |
| **C** | nativ | zusammen | neuer Rechner | `newhost-native` |
| **D** | nativ | getrennt | neue Rechner | `newhost-native-split` |
| **E** | Docker | zusammen (ein Stack) | neuer Rechner | `newhost-docker` |
| **F** | Docker | Portal im Container, DB außerhalb | neuer Rechner | `newhost-docker-extdb` |
| **G** | Docker | zusammen | derselbe Rechner | `inplace-to-docker` |

Die Schritte zu jedem Fall zeigt:

```bash
migration/migrate.sh <szenario>            # nur anzeigen
migration/migrate.sh <szenario> run        # ausführen, was hier laufen kann
migration/migrate.sh --help                # Übersicht
```

### Wie wähle ich?

- **Ist ein zweiter Rechner verfügbar?** Dann C–F. Der Altrechner bleibt
  unangetastet und ist damit der Rückweg — das ist der ruhigste Weg.
- **Nur der eine Rechner?** Dann A, B oder G. Hier gibt es eine echte
  Ausfallzeit, und der Rückweg ist die Sicherung.
- **Docker oder nativ?** Docker nimmt die Paketpflege ab und macht den Stand
  reproduzierbar. Nativ ist näher an der Altinstallation und braucht keine
  Container-Kenntnisse. Beide werden gleichwertig gepflegt und benutzen
  dieselben Skripte unter der Haube.
- **Datenbank trennen?** Nur, wenn es dafür einen Grund gibt (eigener
  Datenbankbetrieb, Hochverfügbarkeit). `SQL_HOST` ist die einzige Stelle, an
  der das eingestellt wird.

---

## Die Bausteine

Alle Szenarien setzen sich aus vier Skripten zusammen:

| Skript | Aufgabe |
|---|---|
| `migration/migrate.sh` | Einstieg. Kennt die Fälle und ruft die anderen in der richtigen Reihenfolge auf |
| `migration/upgrade-inplace.sh` | Aktualisierung auf demselben Rechner, zweiphasig um das Debian-Upgrade herum |
| `migration/migrate-database.sh` | Datenbank von A nach B (auch in einen Container) |
| `migration/migrate-application.sh` | Dateiebene und Konfiguration von A nach B |

`upgrade-inplace.sh` kennt zusätzlich `--role db` und `--role app`, damit bei
getrennten Rechnern auf jedem nur der passende Teil läuft.

---

## Der Sonderfall: Aktualisierung auf demselben Rechner (A, B, G)

Ein Release-Wechsel von Debian tauscht **PostgreSQL und PHP gleichzeitig** aus.
Deshalb läuft die Aktualisierung in zwei Phasen um das Betriebssystem-Upgrade
herum:

```
  1. upgrade-inplace.sh prepare     # auf dem ALTEN System
     -> Datenbankabzug, Dateisicherung, Konfigurationsanalyse
        nach /var/backups/geoportal-upgrade

  2. Debian anheben — Release für Release, nicht in einem Sprung:
       sed -i 's/bullseye/bookworm/g' /etc/apt/sources.list
       apt update && apt full-upgrade && reboot
       ... danach dasselbe nach trixie

  3. upgrade-inplace.sh finish      # auf dem NEUEN System
     -> Abzug einspielen, Anwendung installieren, Django-Migrationen,
        Suchindex, Prüfung
```

**Warum nicht in einem Rutsch?** Zwischen den Phasen startet der Rechner neu
und die gesamte Paketwelt wird ausgetauscht. Ein Skript, das das überleben
will, müsste sich selbst wieder aufrufen — fehleranfälliger als zwei klar
getrennte Aufrufe.

### Worauf dabei zu achten ist

**Der alte Datenbank-Cluster bleibt stehen.** Debian legt beim Release-Wechsel
einen neuen Cluster an und lässt den alten liegen — oft auf einem anderen Port.
`upgrade-inplace.sh finish` zeigt `pg_lsclusters` an und fragt nach, wenn mehr
als einer da ist. Der Abzug geht dorthin, wohin `psql` zeigt.

**Reihenfolge bei getrennten Rechnern (B):** erst `finish --role db`, dann
`finish --role app`. Die Anwendung erwartet die Datenbank beim Start.

**Die Reihenfolge innerhalb von `finish` ist nicht beliebig:** erst wird der
Abzug eingespielt, dann die Anwendung installiert. `install.sh` lässt am Ende
`manage.py migrate` laufen, und das soll auf den wiederhergestellten Bestand
treffen — nicht auf eine leere Datenbank.

**Konfigurationsdateien werden nicht zurückkopiert.** Die Vorlagen haben sich
geändert; eine alte `mapbender.conf` würde die Korrekturen wieder zunichte
machen. Die abweichenden Werte landen als Vorschlag in
`/var/backups/geoportal-upgrade/geoportal.env.vorschlag`.

**Der Rückweg** ist die Sicherung unter `/var/backups/geoportal-upgrade`. Sie
bleibt nach `finish` liegen und sollte erst nach einer Bewährungszeit
gelöscht werden.

---

## Die Schritte im Einzelnen (Szenarien C–F: neuer Rechner)

Was jetzt folgt, beschreibt den Weg auf einen **neuen Rechner**. Für die
Aktualisierung auf demselben Rechner (A, B, G) übernimmt `upgrade-inplace.sh`
diese Schritte gebündelt — die Erläuterungen hier gelten inhaltlich genauso.

> **Bei C–F wird die Altinstanz zu keinem Zeitpunkt verändert.** Beide
> Übertragungswerkzeuge lesen nur. Der Rückweg besteht darin, die alte
> Installation einfach weiterlaufen zu lassen.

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
docker compose exec portal bash -c 'MB_FORCE_MBCONF=1 /opt/geoportal/scripts/render-config.sh'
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

### 4.1 Nativ (MediaWiki aus dem Debian-Paket)

`mysqldump -u root -p` funktioniert über SSH nicht interaktiv. Erprobter Weg:
Zugangsdaten aus der alten `LocalSettings.php` lesen und über die
Standardeingabe übergeben – so taucht das Passwort nicht in der Prozessliste auf.

```bash
# Zugangsdaten der Altinstanz (Werte $wgDBname, $wgDBuser, $wgDBpassword)
ssh admin@altserver 'sudo -n grep -E "^\$wgDB(name|user|password)" /etc/mediawiki/LocalSettings.php'

# Abzug – Datei danach unbedingt prüfen: ein leerer Abzug lässt sich
# fehlerfrei „einspielen“ und fällt erst im Browser auf
printf '[client]\nuser=%s\npassword=%s\n' "<wgDBuser>" "<wgDBpassword>" \
  | ssh admin@altserver 'sudo -n mysqldump --defaults-extra-file=/dev/stdin \
        --default-character-set=utf8mb4 --single-transaction <wgDBname>' > wiki.sql
ls -lh wiki.sql; tail -1 wiki.sql          # muss "-- Dump completed" zeigen

# Einspielen mit eigenem Datenbanknutzer (nicht root)
mysql -e "CREATE DATABASE <wgDBname>; CREATE USER 'wikiuser'@'localhost' IDENTIFIED BY '…';
          GRANT ALL ON <wgDBname>.* TO 'wikiuser'@'localhost';"
mysql <wgDBname> < wiki.sql
rsync -a --rsync-path="sudo -n rsync" admin@altserver:/var/lib/mediawiki/images/ /var/lib/mediawiki/images/

# LocalSettings.php: $wgDBuser/$wgDBpassword anpassen und, damit das Wiki
# sowohl unter der Test-IP als auch später unter dem Namen funktioniert:
#   $wgServer = WebRequest::detectServer();
php /usr/share/mediawiki/maintenance/run.php update --quick   # 1.35 -> 1.43 in einem Schritt
```

In der Umgebungsdatei `WIKI_URL=http://127.0.0.1/mediawiki` setzen (die
Vorgabe `http://mediawiki/mediawiki` ist der Docker-Dienstname).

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
| Umleitung nach `https://` obwohl HTTP betrieben | alte `mapbender.conf` zurückkopiert | `MB_FORCE_MBCONF=1 scripts/render-config.sh` |
| Anmeldung wird im Portal nicht angezeigt | `SESSION_NAME` weicht ab | Wert in `.env` **und** `mapbender.conf` vergleichen |
| Umlaute falsch dargestellt | Zeichensatz beim Abzug | Abzug mit `--encoding=UTF8` erneut erstellen |
| Suche leer, beim Neuaufbau „relation … does not exist" (PostgreSQL 17) | PG 17 führt `REFRESH MATERIALIZED VIEW` mit festem Suchpfad aus; Funktionen ohne Schemaangabe finden ihre Tabellen nicht | `migrate-database.sh restore` setzt den Suchpfad der Funktionen; nachträglich: `ALTER FUNCTION … SET search_path = mapbender, public` |
| Karten laden nicht, `map.php` HTTP 500, „Attempt to assign property … on null" | PHP-8-Stelle, die `php84-migrate.py --objects` nicht erkannt hat | Zeile aus `php_error.log` → `scripts/php84-migrate.py app/mapbender --objects` |
| Autovervollständigung/Suche kaputt nach `migrate-application.sh apply` | alte PHP-7-Skripte aus `http/geoportal` haben die neuen überschrieben (ältere Fassungen dieses Skripts) | Repo-Stand von `app/mapbender/http/geoportal/*.php` zurückspielen |
| Anwendung kommt nicht an die Datenbank, Rolle ohne Passwort | `mapbenderdbuser` wurde beim Einspielen ohne Passwort angelegt | `--app-password` bzw. `ALTER ROLE mapbenderdbuser PASSWORD '…'` |
| Apache startet unter systemd nicht (AH00015) | Logs nach `/dev/stdout` (Container-Vorlage) | aktuelle `install.sh` setzt `${APACHE_LOG_DIR}` |
| Anmeldung im Testbetrieb (http) scheitert | `DJANGO_COOKIE_SECURE=1` | `scripts/switch-hostname.sh --test <IP>` |
| `install.sh` endet ohne Meldung | ältere `common.sh` hat ab dem Warten auf die Datenbank stderr verschluckt | aktuellen Stand verwenden |

---

## Stolpersteine aus der Praxis

Gesammelt bei der Migration einer gewachsenen Installation (Debian 11 → 13,
getrennte Anwendungs- und Datenbankserver, Zugang nur über ein Konto mit sudo):

- **Kein root-Login** auf dem Altsystem: `--src-ssh konto@host --src-sudo` bei
  beiden Migrationsskripten. Das Konto braucht sudo ohne Passwortabfrage.
  Manche sudoers-Regeln verlangen für `/bin/bash` trotzdem ein Passwort –
  die Skripte rufen deshalb `sh` auf.
- **Ausgehender Proxy**: `install.sh` gibt `MB_HTTP_PROXY_HOST/PORT` auch an
  pip weiter. Für apt muss er vorher eingerichtet sein.
- **Protokolltabellen** machen oft über 90 % der Datenbank aus.
  `migrate-database.sh --without-logs` überträgt sie ohne Daten und sichert die
  Sequenzstände; die Daten lassen sich nach dem Umschalten nachladen.
- **Gruppen-IDs**: Die Vorgaben 21/22 haben in gewachsenen Datenbanken oft eine
  andere Bedeutung. Vor dem ersten Start abgleichen (siehe `.env.example`).
- **Konfigurationsdateien mit Standortwerten** (API-Schlüssel, CKAN, eigene
  WFS-Konfigurationen) werden nicht übernommen. `migrate-application.sh apply`
  listet die abweichenden Dateien; die Werte von Hand übertragen.
  `MB_FORCE_CONFIG=1` würde sie wieder überschreiben – zum Neuerzeugen von
  `mapbender.conf` `MB_FORCE_MBCONF=1` verwenden.
- **Testbetrieb unter der IP**, solange der DNS-Name noch auf das Altsystem
  zeigt: `scripts/switch-hostname.sh --test <IP>`, später `--prod --name …`.
  Absolute URLs in der Datenbank zeigen im Test weiter auf das Altsystem.
- **Standortanpassungen** (eigene Apache-Routen, Overlays) überleben einen
  erneuten `install.sh`-Lauf über `/etc/apache2/geoportal.d/*.conf` und
  `--site-hook`.
- **PostgreSQL-Datenverzeichnis außerhalb von `/var/lib`** (z.B. auf einem
  eigenen Datenträger unter `/data`): vor dem ersten Start
  `data_directory` in `/etc/postgresql/<ver>/main/postgresql.conf` setzen,
  Verzeichnis mit `install -d -o postgres -g postgres -m 700` anlegen und
  `pg_dropcluster`/`pg_createcluster -d <pfad>` verwenden – nachträgliches
  Verschieben erfordert einen Neustart des Clusters.
- **ModSecurity** wird mit `--no-install-recommends` ohne Regelwerk installiert.
  Wer es nutzt: `modsecurity-crs` nachinstallieren und zunächst
  `SecRuleEngine DetectionOnly` fahren, Ausnahmen aus dem Altsystem übernehmen.

---

## Was die Werkzeuge **nicht** tun

Bewusst ausgeklammert, weil es sich nicht zuverlässig automatisieren lässt:

- **Eigene Änderungen am Programmcode** — müssen inhaltlich nachgezogen werden
- **Apache-Anpassungen** außerhalb des mitgelieferten VirtualHost
- **TLS-Zertifikate**
- **Firewall- und Proxyregeln**
