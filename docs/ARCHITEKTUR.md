# Architektur

Aufbau des modernisierten GeoPortal.rlp. Beschreibt, aus welchen Teilen das
System besteht, wie sie zusammenhängen und an welchen Stellen es empfindlich ist.

---

## 1. Die Grundstruktur

GeoPortal.rlp ist **kein Django-Projekt mit etwas PHP daneben**, sondern ein
Verbund aus zwei vollwertigen Anwendungen, die sich eine Datenbank und eine
Session teilen:

```
                         Browser
                            │
                    Apache 2.4  (Port 80)
        ┌───────────────────┼────────────────────┐
        │                   │                    │
   /mapbender          /mediawiki            alles Übrige
   /owsproxy                │                     │
   /http_auth               │                     │
   /tools                   │                     │
        │                   │                     │
   PHP 8.4              MediaWiki 1.43        gunicorn
   (mod_php)            (eigener Dienst)      Django 5.2
        │                                          │
        └──────────────┬───────────────────────────┘
                       │
              PostgreSQL 17 / PostGIS 3.5
              ┌────────┴────────┐
        Schema mapbender   Schema django
        (Mapbender 2.8)    (Djangos eigene Tabellen)
```

### Größenverhältnis

| Teil | Sprache | Dateien | Zeilen |
|---|---|---|---|
| Mapbender 2.8 | PHP | 1.124 | ~311.400 |
| GeoPortal.rlp | Python | ~60 | ~6.200 |

Der weitaus größere Teil der Fachlogik steckt in PHP. Django liefert die
Portalseiten, den Suchkatalog und die Nutzerverwaltung; alles, was mit Karten,
Diensten und Metadaten zu tun hat, macht Mapbender.

---

## 2. Wer macht was

### Django (`app/geoportal`)

| App | Aufgabe |
|---|---|
| `useroperations` | Startseite, Anmeldung, Registrierung, Profil, Organisationen, Kategorien, Artikel aus dem Wiki |
| `searchCatalogue` | Suchkatalog — fragt die PHP-Seite ab und bereitet die Ergebnisse auf |
| `news` | Nachrichtenanbindung |
| `resourceManager` | INSPIRE-Downloadpakete |
| `Geoportal` | Projektkonfiguration, Session-Brücke, gemeinsame Objekte |

**Bemerkenswert:** Die Modelle in `useroperations/models.py` sind fast alle
`managed = False` und zeigen auf das Mapbender-Schema. Django *verwaltet* diese
Tabellen nicht, es liest sie nur. Djangos eigene Tabellen liegen im Schema
`django` — dafür sorgt der `search_path` in `settings.py`.

### Mapbender (`app/mapbender`)

| Verzeichnis | Aufgabe |
|---|---|
| `http/frames` | Einstiegspunkte der Oberflächen (`index.php`, `login.php`) |
| `http/php` | ~230 Module: Metadaten, WMC, KML, Sitzungen, Berechtigungen |
| `http/classes` | Fachklassen: `class_wms`, `class_wfs`, `class_metadata`, … |
| `http/javascripts`, `http/plugins` | Oberflächenbausteine des Kartenclients |
| `core` | Grundeinbindung (`globalSettings.php`, `system.php`) |
| `lib` | Datenbankschicht, Sessionklasse |
| `owsproxy` | OWS-Sicherheitsproxy |
| `http_auth` | Dienste mit HTTP-Authentifizierung |
| `tools` | Kommandozeilenwerkzeuge, u.a. `registerOwsCli.php` |

---

## 3. Die kritischen Kopplungen

Wer an diesem System arbeitet, muss diese drei Stellen kennen. An ihnen bricht
es, wenn man nicht aufpasst.

### 3.1 Die gemeinsame Session

Django und Mapbender teilen sich **eine** PHP-Session. Der Cookie heißt
`MAPBENDER` (einstellbar über `SESSION_NAME`).

```
Nutzer meldet sich an
   └─> mapbender/frames/login.php  (PHP)
         └─> schreibt /data/sessions/sess_<id>
                mb_user_id | mb_user_name | mb_user_guis | …
   
Nutzer ruft eine Portalseite auf
   └─> Django liest denselben Cookie
         └─> php_session_data.py liest dieselbe Datei
               └─> zeigt den angemeldeten Nutzer an
```

Schreibend geht Django **nicht** direkt an die Session, sondern über einen
HTTP-Rückkanal: `mapbender/php/mod_sessionWrapper.php?operation=set&…`.

**Die zwei Fallen:**

1. `SESSION_NAME` muss in `.env` **und** in `mapbender.conf` denselben Wert
   haben. Weichen sie ab, funktioniert die Anmeldung, das Portal zeigt sie aber
   nicht an — ohne Fehlermeldung.

2. PHP kennt zwei Sessionformate. Voreingestellt ist `php`:

   ```
   mb_user_id|s:1:"2";mb_user_name|s:4:"root";
   ```

   Das ist **kein** serialisiertes Array. `phpserialize.loads()` scheitert
   daran. Das andere Format, `php_serialize`, liefert `a:2:{…}` und lässt sich
   direkt laden. Der ursprüngliche Code rief unbesehen `loads()` auf und setzte
   damit stillschweigend voraus, dass jemand `session.serialize_handler`
   umgestellt hatte.

   `php_session_data.parse_php_session()` versteht seit dem Umbau **beide**
   Formate.

**Betriebsart:** Vorgabe ist `SESSION_BACKEND=files`. Das setzt voraus, dass
Django und PHP auf demselben Rechner laufen. Bei mehreren Anwendungsservern
`SESSION_BACKEND=memcached` (nutzt `php8.4-memcached`, nicht die unter PHP 8
tote `memcache`-Erweiterung).

### 3.2 Die Datenbank als gemeinsamer Nenner

Beide Teile schreiben in dieselben Tabellen. Es gibt **keine** Schnittstelle
dazwischen — Django greift über unverwaltete Modelle direkt zu.

Praktische Folge: Ein Schemawechsel ist nur gemeinsam möglich. Das ist der
Grund, warum ein Wechsel auf Mapbender 3 einer Neuentwicklung gleichkäme und
nicht in Frage kommt.

```
mb_user, mb_group, mb_role        Nutzer und Rechte
gui, gui_element, gui_element_vars  Aufbau der Oberflächen
wms, layer, layer_epsg            registrierte Kartendienste
wfs, wfs_featuretype, wfs_element  registrierte Objektdienste
mb_metadata, ows_relation_metadata  Metadaten
mb_user_wmc                       gespeicherte Kartenzusammenstellungen
search_*_view (materialisiert)    Suchindex
```

Die materialisierten Sichten werden **nicht** automatisch aktualisiert. Dafür
sorgen die Cronjobs (`deploy/cron/`). Bleiben sie aus, liefert die Suche
veraltete oder gar keine Treffer.

### 3.3 Die Kompatibilitätsschicht

`app/mapbender/core/php8-compat.php`, geladen über `auto_prepend_file`.

Ohne sie läuft nichts. Sie stellt bereit:

| Bereitgestellt | Wofür |
|---|---|
| `each()`, `split()`, `spliti()`, `ereg*`, `create_function()`, `get_magic_quotes_*()` | von PHP entfernt, ~230 Aufrufstellen im Bestand |
| `mb_count()` | `count()` mit PHP-7-Verhalten (0 für `null`, 1 für Skalare) |
| `mb_obj()` | erzeugt ein Objekt dort, wo PHP 7 es automatisch anlegte |
| `Memcache` (Platzhalter) | verständliche Meldung statt fatalem Fehler |
| `$_SERVER`-Vorgaben für die Kommandozeile | Cronjobs und `registerOwsCli.php` |

`auto_prepend_file` statt eines `include` in 1.124 Dateien: damit gilt die
Schicht auch für jedes Kommandozeilenwerkzeug, ohne dass eine Datei vergessen
werden kann.

---

## 4. Wie eine Anfrage läuft

### Portalseite (Django)

```
GET /organizations/
  → Apache: kein Mapbender-Präfix → RewriteRule [P] auf 127.0.0.1:8001
  → gunicorn → useroperations.views.organizations_view
      → GeoportalContext liest die PHP-Session (Datei)
      → useroperations_helper holt die Organisationsliste
          → HTTP an 127.0.0.1/mapbender/php/mod_showOrganizationList.php
          → PHP fragt die Datenbank ab, liefert JSON
      → Vorlage wird gerendert
```

Bemerkenswert: Django holt sich viele Daten **über HTTP von der PHP-Seite**,
obwohl beide dieselbe Datenbank benutzen. Das ist gewachsen und wurde bewusst
nicht umgebaut.

### Kartenoberfläche (Mapbender)

```
GET /mapbender/frames/index.php?gui_id=Geoportal-RLP
  → Apache: Alias /mapbender → mod_php
  → core/globalSettings.php  (Session starten, Konfiguration laden)
  → php/mb_validateSession.php  (Berechtigung prüfen)
       nicht berechtigt → Umleitung auf LOGIN
  → class_gui liest gui_element und gui_element_vars
  → HTML mit allen Oberflächenbausteinen wird erzeugt
```

### Dienstregistrierung

```
registerOwsCli.php userId=1 guiId=… serviceType=wms serviceAccessUrl=…
  → class_connector holt das Capabilities-Dokument
  → class_wms wertet es aus (Layer, Koordinatensysteme, Formate, Metadaten)
  → class_wms->insertOrUpdate() schreibt in wms, layer, layer_epsg …
  → Zuordnung zur Oberfläche in gui_wms
```

Dieser Pfad berührt besonders viele Stellen des Altcodes und war deshalb der
ergiebigste Test der PHP-8-Umstellung.

---

## 5. Konfiguration

Es gibt genau **eine** Stelle: `.env` (Docker) bzw.
`/etc/geoportal/geoportal.env` (native Installation).

```
.env
 ├─ scripts/lib/common.sh        setzt Vorgaben, wird von allen Skripten geladen
 ├─ scripts/render-config.sh     erzeugt mapbender.conf aus mapbender.conf-dist
 ├─ Geoportal/settings.py        liest direkt aus der Umgebung
 ├─ Apache-VHost                 über Define-Direktiven
 └─ deploy/cron/run-cron.sh      Datenbankzugang für die Wartungsaufgaben
```

**Wichtig:** `mapbender.conf` wird **erzeugt**, nicht gepflegt. Wer sie von Hand
ändert, verliert die Änderung beim nächsten `MB_FORCE_MBCONF=1` (bzw. `MB_FORCE_CONFIG=1`,
das alle conf-Dateien neu erzeugt). Dauerhafte
Änderungen gehören in `.env` oder in die `-dist`-Vorlage.

---

## 6. Verzeichnisse zur Laufzeit

| Pfad | Inhalt | Wer schreibt |
|---|---|---|
| `/data/sessions` | PHP-Sessions | PHP (Django liest) |
| `/data/mapbender/http/tmp` | Zwischenergebnisse, Kartenbilder | PHP |
| `/data/mapbender/http/tmp/wmc` | Kartenzusammenstellungen | PHP |
| `/data/mapbender/log` | PHP-Fehlerprotokoll, Mapbender-Meldungen | PHP |
| `/data/mapbender/metadata` | erzeugte ISO-Dokumente | Cronjob |
| `/data/mapbender/http/geoportal` | Branding, Vorschaubilder, Meldungen | Betreiber |
| `/data/GeoPortal.rlp/static` | eingesammelte statische Dateien | `collectstatic` |

Alle müssen `www-data` gehören. Im Container erledigt das der Entrypoint bei
jedem Start, weil frisch angelegte Volumes root gehören.

---

## 7. Wo es empfindlich ist

| Stelle | Warum | Woran man es merkt |
|---|---|---|
| `SESSION_NAME` | zwei Konfigurationsdateien müssen übereinstimmen | Anmeldung wird nicht angezeigt |
| Kompatibilitätsschicht | ohne sie läuft kein PHP-Modul | „Call to undefined function each()" |
| PostGIS-Altnamen | Mapbender ruft ohne `ST_`-Präfix auf | „function astext(geometry) does not exist" |
| Sequenzen nach Migration | Zähler unter dem höchsten Wert | Anlegen eines Dienstes scheitert |
| Materialisierte Sichten | werden nicht automatisch aktualisiert | Suche liefert nichts |
| `guiapi.php` | liegt in GeoPortal.rlp, muss unter Mapbender liegen | angemeldete Nutzer sehen nur die Standardoberfläche |
| `LOGIN` in `mapbender.conf` | Schema muss zum Betrieb passen | Umleitung nach `https://` bei HTTP-Betrieb |

---

## 8. Was bewusst nicht geändert wurde

- **Die Fachlogik.** Es wurde nichts umgebaut, was auch unter PHP 8 lief.
- **Die Aufteilung Django/PHP.** Auch die HTTP-Aufrufe zwischen beiden Teilen
  bleiben, obwohl ein direkter Datenbankzugriff naheliegend wäre.
- **Das Verzeichnislayout** `/data/mapbender` und `/data/GeoPortal.rlp`. Der
  Alt-Code setzt es voraus.
- **Mapbender 2.8.** Kein Wechsel auf Version 3.
- **Deprecation-Meldungen**, die das Verhalten nicht ändern (dynamische
  Eigenschaften, `SID`, undefinierte Array-Schlüssel). Sie zu beseitigen wäre
  ein Eingriff in die Fachlogik.
