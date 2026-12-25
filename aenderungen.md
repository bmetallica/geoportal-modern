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

### 4.1 Ein dritter Grund, den der Upstream-Ansatz nicht erfasst hätte

PHP kennt zwei Sessionformate, und sie sind **nicht** austauschbar:

**`php` (Voreinstellung):**

```
mb_user_id|s:1:"2";mb_user_name|s:4:"root";
```

**`php_serialize`:**

```
a:2:{s:10:"mb_user_id";s:1:"2";s:12:"mb_user_name";s:4:"root";}
```

Nur das zweite ist ein serialisiertes Array, das `phpserialize.loads()` lesen
kann. Der Alt-Code rief unbesehen `loads()` auf — und funktionierte nur, weil
`install.bash` (Zeile ~975) heimlich `session.serialize_handler` auf
`php_serialize` umstellte. Wer das übersieht, bekommt eine Anmeldung, die das
Portal nicht anzeigt, ohne jede Fehlermeldung.

Der unmergte Upstream-Zweig hätte daran ebenfalls gescheitert: er liest die
Datei und übergibt sie direkt an `loads()`.

`php_session_data.parse_php_session()` erkennt jetzt **beide** Formate und ist
damit unabhängig von dieser Einstellung. Nachgewiesen gegen von PHP 8.4
erzeugte Dateien beider Formate, einschließlich verschachtelter Arrays und
`null`-Werten.

### 4.2 Umgebaute Stellen

| Datei | Änderung |
|---|---|
| `Geoportal/utils/php_session_data.py` | vollständig neu: Parser für beide Formate, Datei- und memcached-Backend hinter einer gemeinsamen Schnittstelle, Pfadprüfung gegen Ausbrüche aus dem Sessionverzeichnis |
| `lib/class_Mapbender_session.php` | `Memcache` entfernt, `session_start()`-Semantik, Set-Cookie-Häufung behoben (siehe 7.3) |
| `useroperations/views.py` | Aufrufe auf die backend-unabhängige Schnittstelle umgestellt |
| `docker/portal/php/99-geoportal.ini` | `session.save_handler = files`, gemeinsames Verzeichnis |

**Ende-zu-Ende geprüft:** Anmeldung als `root` → Sessiondatei entsteht → Django
zeigt den angemeldeten Nutzer → Oberflächenwechsel → Abmeldung.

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

## 7. Mapbender-Quelltext auf PHP 8.4

Vorgehen: erst messen, dann gezielt beheben, dann zur Laufzeit prüfen. Die
Messwerkzeuge liegen im Repo und lassen sich gegen einen künftigen
Upstream-Stand erneut anwenden.

| Werkzeug | Aufgabe |
|---|---|
| `scripts/php84-scan.py` | Bestandsaufnahme je Kategorie |
| `scripts/php84-migrate.py` | mechanische Korrekturen (`--objects`, `--counts`) |
| `scripts/php84-find-uninit-arrays.py` | `count()` auf nie angelegten Arrays |

Alle drei arbeiten **string- und kommentarbewusst**. Ohne das hätte der erste
Lauf zwei Dateien zerstört:

- `"@{$this->sType}$sArgs{$fmt->space()}{"` — String-Interpolation, kein
  Offset-Zugriff
- `function ($p, $n, $a) use (&$rootAttributes)` — erlaubte Referenzbindung
  einer Closure, kein verbotenes call-time pass-by-reference

### 7.1 Die Kompatibilitätsschicht

`app/mapbender/core/php8-compat.php`, eingebunden über `auto_prepend_file`.

**Warum nachbauen statt umschreiben:** Betroffen sind rund 230 Aufrufstellen in
90 Dateien, vor allem `split()` (171) und `each()` (52). Jede einzeln
umzuschreiben hieße, 230-mal eine POSIX-Regex nach PCRE zu übersetzen oder eine
`while`/`each`-Schleife in ein `foreach` umzubauen — jedes Mal mit der
Möglichkeit, eine Verhaltensänderung einzuschleusen, die erst im Betrieb
auffällt. Eine Stelle, die genau das alte Verhalten nachbildet, ist
überprüfbar; 230 verstreute Eingriffe sind es nicht.

`auto_prepend_file` statt eines `include`: damit gilt die Schicht auch für alle
Kommandozeilenwerkzeuge und Cronjobs, ohne dass eine der 1.124 Dateien
vergessen werden kann.

Bereitgestellt werden: `each()`, `split()`, `spliti()`, die `ereg`-Familie,
`create_function()`, `get_magic_quotes_*()`, `money_format()`, ein
`Memcache`-Platzhalter mit verständlicher Meldung, `$_SERVER`-Vorgaben für den
Kommandozeilenbetrieb sowie `mb_count()` und `mb_obj()` (siehe 7.4 und 7.5).

### 7.2 Syntaktische Brüche

Diese kann eine Kompatibilitätsschicht nicht auffangen — eine Datei mit
Parse-Fehler wird nie ausgeführt.

| Konstrukt | Stellen | Behandlung |
|---|---|---|
| `$s{0}` (geschweifte Offsets) | 66 | → `$s[0]` |
| `(real)`-Cast | 5 | → `(float)` |
| `function __autoload` | 2 | → `spl_autoload_register()` |
| `$HTTP_POST_VARS` u.ä. | 6 | → `$_POST` u.ä. |
| call-time pass-by-reference | 6 | Referenz an der Aufrufstelle entfernt |
| unquotierte Array-Schlüssel | 461 + 34 | in Anführungszeichen gesetzt |

**Ergebnis: 9 → 0 Dateien mit Syntaxfehler** von 1.124.

Zu den unquotierten Schlüsseln: `isoMetadata.conf` enthielt 461 davon
(`array(ibus => "...", iso19139 => "...")`). PHP deutete solche Bezeichner bis
Version 7.2 als Konstanten und wandelte sie, wenn keine existierte,
stillschweigend in die gleichnamige Zeichenkette um. Seit PHP 8.0 ist das
fatal. Geprüft: keiner der 17 verwendeten Namen ist als Konstante definiert.

Weitere 34 fanden sich im Programmcode, darunter im **WMS-Capabilities-Parser**
(`class_wms.php`: `$element['attributes'][onlineResource]`). Die Suche musste
dafür PHP-Code von eingebettetem JavaScript unterscheiden — eine naive Suche
lieferte 3.582 Treffer, von denen fast alle JavaScript-Ausdrücke wie `arr[i]`
in Dateien waren, die JavaScript erzeugen.

### 7.3 Die Session-Klasse

| Problem | Ursache | Behandlung |
|---|---|---|
| `Declaration of Mapbender_session::singleton() must be compatible with Singleton::singleton($classname)` | PHP 8 prüft Signaturen statischer Methoden streng | Parameter optional gemacht, in Basis- **und** Unterklassen |
| **88 `Set-Cookie`-Header in einer Antwort** | `get()`/`set()` schließen die Session nach jedem Zugriff und öffnen sie neu; jedes `session_start()` hängt einen Cookie an | Cookie nur beim ersten Öffnen je Antwort. Ergebnis: 88 → 0 |
| `session_start(): Ignoring session_start()` | `globalSettings.php` startet die Session bereits | Zustand vorher prüfen |
| `Array to string conversion` | Sessionwerte sind teils Arrays | typbewusste Darstellung für Protokollmeldungen |

Die Set-Cookie-Häufung war kein Schönheitsfehler: Clients mit einer
Header-Obergrenze — darunter Pythons `http.client` mit 100 — brechen die
Verbindung ab.

Nebenbei behoben: `Singleton` hielt **eine** Instanz für alle Unterklassen.
`Mapbender` und `Mapbender_session` erben beide davon; wer zuerst `singleton()`
aufrief, bestimmte den Typ für alle weiteren Aufrufe. Ausgelöst wurde das nie,
weil `Mapbender::singleton()` im gesamten Bestand nirgends aufgerufen wird.
Ebenfalls entfernt: der Konstruktor gab `I am constructed` aus — bei einer
Klasse, die von 185 Dateien benutzt wird und deren Ausgaben oft XML, JSON oder
Bilder sind.

### 7.4 `count()` auf null — 961 Stellen

Bis PHP 7 galt `count(null) === 0` und `count("Text") === 1` (jeweils mit
Meldung). Der Bestand verlässt sich darauf, etwa um ein leeres
Abfrageergebnis zu erkennen:

```php
while ($row = db_fetch_array($res)) { $logId[] = $row['log_id']; }
if (count($logId) > 0) { … }        // $logId ist undefiniert, wenn nichts kam
```

Seit PHP 8 ist das ein `TypeError`, der die gesamte Anfrage abbricht — **und
zwar nur bei leerem Ergebnis.** Bei oberflächlichen Tests bleibt er unsichtbar.

| Fundart | Stellen | Werkzeug |
|---|---|---|
| nie angelegte Arrays | 379 | `php84-find-uninit-arrays.py --apply` |
| Eigenschaften und Array-Elemente | 582 | `php84-migrate.py --counts --apply` |

Ersetzt durch `mb_count()`, das für Arrays und `Countable` deckungsgleich mit
`count()` ist. Ein Fehlalarm der Heuristik bleibt dadurch folgenlos — das war
die Bedingung, unter der eine automatische Ersetzung überhaupt vertretbar ist.

Drei Stellen wurden **nicht** automatisch ersetzt, weil dort die genaue
PHP-7-Semantik nachgebildet werden musste:

- `mb_listGUIs.php`: `count($row['category_name']) === 0`. `category_name`
  stammt aus einem `LEFT JOIN` und ist NULL, wenn die Anwendung keiner
  Kategorie zugeordnet ist. `count(NULL) === 0` war **true**,
  `count("Text") === 0` **false** — die Bedingung fragte also „wurde eine
  Kategorie gefunden?". Durch einen NULL-Test ersetzt.
- `class_map.php` und `frames/index.php`: `count($row['var_name']) == 1`
  fragte „wurde eine Zeile gefunden?". Durch `is_array($row) && isset(...)`
  ersetzt.

### 7.5 Objekterzeugung aus null — 1.583 Stellen

```php
$queryJSON->searchFilter->classes[$i]->title = "…";
```

Bis PHP 7 legte PHP die Zwischenebene stillschweigend als `stdClass` an. Seit
PHP 8.0 ist das ein Fehler.

**Empirisch geprüft, nicht angenommen:** PHP 8.4 erzeugt Objekte weder aus
Array-Elementen noch aus undefinierten Eigenschaften. Beide Fälle brechen ab.
Ebenfalls geprüft: die Übergabe per Referenz legt genau **eine** Ebene an —
`mb_obj($a->b->c)` scheitert, wenn schon `$a->b` fehlt.

Ersetzt durch `mb_obj()`, das die Ebene per Referenz anlegt und bei bereits
vorhandenen Objekten wirkungslos ist. 1.206 Stellen mit Array-Zugriff, 377 mit
mehrstufigem Eigenschaftszugriff.

### 7.6 Datenbankschicht

`lib/database-pgsql.php` — jeder Datenbankzugriff läuft hier durch.

| Problem | Wirkung | Behandlung |
|---|---|---|
| `pg_query`/`pg_prepare`/`pg_execute` ohne Verbindung | PHP 8.4 verwirft das implizite Heranziehen der zuletzt geöffneten Verbindung — **5.632 Meldungen je Testlauf** | Verbindung ausdrücklich übergeben |
| `db_fetch_array(false)` | Bei fehlgeschlagener Abfrage `TypeError` statt `false` | `db_valid_result()` vorgeschaltet, 14 Funktionen abgesichert |

Die zweite Änderung ist die wichtigere: der Alt-Code reicht das Ergebnis einer
fehlgeschlagenen Abfrage vielfach ungeprüft weiter. Bis PHP 7 gab es dafür eine
Warnung und `false`; seit PHP 8 bricht die Anfrage ab.

### 7.7 Einzelne Fundstellen

| Datei | Problem |
|---|---|
| `class_xml_parser.php` | Klasse hieß `XMLParser` — **PHP 8 bringt eine eingebaute Klasse gleichen Namens mit** (xml-Erweiterung). Sobald die Datei geladen wurde, brach alles mit „Cannot redeclare class XMLParser" ab. Umbenannt in `MbXmlParser` |
| `class_wfsToDb.php` | `insertOrUpdate()` war als einzige Methode nicht `static`, wurde aber nur statisch aufgerufen |
| `class_wfs_*_factory.php` | Unterklassen ergänzten Pflichtparameter gegenüber der Basisklasse — in PHP 8 verboten |
| `class_wms.php` | `array_unique(false)` bei nicht auswertbaren Capabilities |
| `class_crs.php` | `$jsonCrsInfo` nie angelegt |
| `class_wfs_2_0_factory.php` | `$storedQuery['Id']` auf einer Zeichenkette |
| `httpRequestSecurity.php` | `end(explode(…))` — Referenz auf ein Funktionsergebnis. Betrifft den XSS-Schutz |
| `mod_poi.php` | einziges `<?` ohne `php` im Bestand |

---

## 8. Django-Quelltext

| Stelle | Änderung |
|---|---|
| `Geoportal/settings.py` | vollständig auf Umgebungsvariablen umgestellt; `SECRET_KEY` nicht mehr im Quelltext, `DEBUG` abschaltbar (stand fest auf `True`) |
| `geoportalObjects.py` | `ugettext_lazy` → `gettext_lazy`; `LANGUAGE_SESSION_KEY` in Django 4.0 ersatzlos entfernt → `activate()` plus Sprach-Cookie |
| `searchCatalogue/views.py` | `request.is_ajax()` in Django 4.0 entfernt → Prüfung auf `X-Requested-With` |
| `searchCatalogue/utils/url_conf.py` | fest verdrahtete Docker-Bridge-Adresse `172.17.0.1:8001` durch `INTERNAL_BASE_URL` ersetzt — die Adresse war weder in der Altinstallation noch im jetzigen Aufbau richtig |
| `resourceManager/views.py` | Regex-Literale als Rohstrings; Zeichenklasse `[A-Za-z0-9.-_]` war ein Bereich von `0x2E`–`0x5F` und erlaubte `/` und `\` |
| `useroperations/views.py` | Sessionzugriffe auf die backend-unabhängige Schnittstelle umgestellt |

`STORAGES` ersetzt `STATICFILES_STORAGE`, `USE_L10N` entfällt (in Django 5.0
entfernt), `DEFAULT_AUTO_FIELD` auf `AutoField` gesetzt — `BigAutoField` hätte
die Primärschlüssel der beiden verwalteten Tabellen geändert.

---

## 9. Webserver und Betrieb

Zusätzlich zu Abschnitt 6:

- **Persistente URIs lieferten 404.** Dem internen Rewrite fehlte das
  `[PT]`-Flag; ohne das behandelt Apache das Ergebnis als Dateipfad statt als
  URL. Das Original benutzte stattdessen absolute URLs, wodurch die persistente
  URI durch eine sichtbare Weiterleitung ersetzt wurde.
- **`guiapi.php` fehlte.** `install.bash` kopiert die Datei aus GeoPortal.rlp
  nach `mapbender/http/local/`. Ohne sie sehen angemeldete Nutzer nur die
  Standardoberfläche statt ihrer eigenen. Jetzt in
  `scripts/install-app-files.sh`.
- **Cronjobs.** Alle 13 Aufgaben aus `install.bash` (Zeile 843–915) sind in
  `deploy/cron/` abgebildet und über `run-cron.sh` gebündelt — dadurch auch im
  Container ohne cron-Dienst auslösbar. Die Datenbankaufrufe liefen im Original
  als `su - postgres -c psql`, was einen lokalen Datenbankserver voraussetzt;
  sie gehen jetzt über die konfigurierte Verbindung.

---

## 10. Fehler, die schon vor der Migration bestanden

Diese sind **keine** Folge der Modernisierung. Sie fielen dabei auf und sind
behoben:

| Fundstelle | Fehler | Auswirkung |
|---|---|---|
| `mapbender.conf-dist` Z. 66 | `LOGIN` fest auf `https://`, von `install.bash` nie ersetzt (`use_ssl` blieb wirkungslos) | Eine HTTP-Installation leitete bei jedem Zugriff auf eine geschützte Oberfläche ins Leere |
| `mapbender.conf-dist` Z. 84 | Platzhalter `<ip or name>` in `OWSPROXY` nie ersetzt | Jede aus `OWSPROXY` gebaute URL unbrauchbar |
| `wms.php`, `wfs.php` | `SERVERIP`/`SERVERNAME` benutzt, nie definiert | Bis PHP 7 als gleichnamige Zeichenkette gedeutet — die Ersetzung lief ins Leere |
| `class_Singleton.php` | eine Instanz für alle Unterklassen; Konstruktor gab Text aus | latent |
| `update_2.7.4_to_2.8_pgsql_UTF-8.sql` Z. 2316 | `0THEN` statt `0 THEN` | Ab PostgreSQL 15 wird `f_get_responsible_organization_for_ressource` nicht angelegt |
| `mapbender.conf-dist` Z. 413 | `OWSPROXY_ALLOW_SESSION_GRABBING` doppelt definiert | Warnung bei jedem Aufruf |
| `resourceManager/views.py` Z. 53 | Zeichenklasse war ein Bereich `0x2E`–`0x5F` | erlaubte `/` und `\` (nicht ausnutzbar, da der Wert unbenutzt bleibt) |
| `mod_getCatalogueKeywordSuggestion.php` | `count()` auf einer Zeichenkette; Ergebnis unbenutzt | — |

---

## 10a. Im Browser gefundene Fehler

Statuscode und PHP-Fehlerprotokoll allein reichen nicht: eine Seite kann mit
HTTP 200 antworten und trotzdem leer bleiben, weil ihr JavaScript abbricht.
`tests/browser/` fährt deshalb ein echtes Chromium und prüft je Seite, ob
sichtbarer Inhalt und Bedienelemente erscheinen, ob die Konsole Fehler meldet
und ob Unterressourcen fehlschlagen.

| Fund | Ursache | Wirkung |
|---|---|---|
| Nach der Anmeldung „Etwas ist schiefgelaufen" | `DJANGO_PORTAL` stand auf `false`; `authentication.php` leitet dann auf `/portal/success.html` — eine Seite der reinen Mapbender-Installation, die es hier nicht gibt. `install.bash` hat den Wert nie gesetzt | 404-Seite nach jeder Anmeldung |
| **Alle** Oberflächen blieben leer | Mapbender liefert den Kartenclient aus PHP-Dateien, die als `<script src>` eingebunden werden (177 Verweise). Sie senden keinen Content-Type, PHP schickt `text/html`. Zusammen mit dem von mir ergänzten `X-Content-Type-Options: nosniff` verweigert der Browser die Ausführung | **selbst verursacht**; behoben über `default_mimetype` je Verzeichnis statt den Schutzheader zu entfernen |
| Kartenrahmen (`map.php`) lieferte 500 | `WmcFactory::createFromXml()` statisch aufgerufen, obwohl die abstrakte Basisklasse `OwsFactory` sie als Instanzmethode führt | hier war der **Aufruf** falsch, nicht die Deklaration — `static` ist für eine geerbte Instanzmethode gar nicht zulässig |
| Karten-Oberflächen ohne Datenquelle | `install.bash` registrierte Startdienste, der Bootstrap nicht. Ohne Dienst leitet Mapbender den Kartenausschnitt aus nichts ab und bricht ab | `scripts/register-initial-services.sh` |
| Karte blieb weiß, Dienst antwortete `LayerNotDefined` | Mapbender vergibt für Ebenen ohne `<Name>` den Platzhalter `unnamed_layer:<hash>`. `getLayers()` in `wms.js` filterte ihn nicht aus — `getQueryLayers()` direkt darunter schon | Platzhalter landete in `LAYERS` |
| dasselbe im PHP-Teil | `strpos($name, "unnamed_layer:") == 0` — `strpos` liefert `false`, wenn nichts gefunden wird, und `false == 0` ist wahr. Der Zweig traf in beiden Fällen zu | mit `=== 0` korrigiert; dasselbe Muster in `wfs.php` (Versionsprüfung akzeptierte jede Version) und `mod_dataISOMetadata.php` |
| `admin_application_metadata` immer zur Anmeldung | Diese Oberfläche lädt `install.bash` gar nicht; ich hatte sie ergänzt, ohne die Zuordnung aus `geoportal_database_adoption_2.sql` nachzuziehen | **selbst verursacht** |
| CORS-Fehler auf jeder Portalseite | `frontpage.js` baute die Wiki-Adresse fest als `https://` ohne Port | jetzt `location.origin` |
| Konsolenfehler auf jeder Portalseite | Django setzt seit 4.0 `Cross-Origin-Opener-Policy`; Browser melden den Header bei HTTP als Fehler | bei HTTP-Betrieb weggelassen |
| 404 auf `jquery-ui-1.8.4.custom.css` | ausgeliefert wird `1.8.5` — in drei PHP-Dateien, zwei GUI-Definitionen und der Datenbank. Das zweite Theme-Verzeichnis enthält dagegen tatsächlich `1.8.4` | pfadgenau korrigiert |
| 404 auf `messages_en.js` | jquery-validate liefert keine englische Datei aus (Englisch ist eingebaut), Mapbender fordert sie aber sprachabhängig an | leere Datei ergänzt |

Zwei Fehlerklassen wurden dabei **vollständig** geschlossen, statt sie einzeln
nachzujagen — beide traten nach jeder Einzelkorrektur an neuer Stelle wieder auf:

* alle 1.284 `count()`-Aufrufe auf `mb_count()` (für Arrays und `Countable`
  deckungsgleich, umkehrbar mit `sed -i 's/\bmb_count(/count(/g'`)
* 195 Zuweisungen an nie angelegte Objekte auf `mb_obj()`

---

## 11. Prüfstand

| Suite | Umfang | Ergebnis |
|---|---|---|
| `tests/functional_test.py` | 67 Prüfungen: alle Django-Routen, 12 Mapbender-Oberflächen, PHP-Module, persistente URIs, OWS-Proxy, Wiki — mit und ohne Anmeldung | **67 / 67** |
| `tests/browser/run.sh` | 36 Prüfungen in echtem Chromium: sichtbarer Inhalt über alle Rahmen, Bedienelemente, Konsolenfehler, fehlgeschlagene Unterressourcen — als Gast und angemeldet | **36 / 36** |
| `tests/ows_test.sh` | 19 Prüfungen: Registrierung echter externer WMS und WFS, Auswertung der Capabilities, abgeleitete Funktionen | **19 / 19** |

Der Browsertest war nötig, weil die ersten beiden Suiten eine leere Seite mit
HTTP 200 nicht von einer funktionierenden unterscheiden können. Er hat elf
Fehler zutage gefördert, die vorher unentdeckt blieben — darunter zwei, die ich
selbst verursacht hatte.

Beide Suiten prüfen mehr als Statuscodes: Eine Antwort mit HTTP 200, die in
Wahrheit eine PHP-Fehlermeldung enthält, gilt als Fehlschlag, und nach jedem
Aufruf wird das PHP-Fehlerprotokoll ausgewertet.

Gegen echte Dienste geprüft (Bundesamt für Kartographie und Geodäsie):

- **WMS** TopPlusOpen 1.3.0 — 7 Layer, 168 Koordinatensysteme
- **WFS** Verwaltungsgebiete 1:250.000, Version 2.0.0 — 8 Featuretypes,
  187 Attribute

Die native Installation wurde in einem frischen `debian:trixie` geprüft:
Portal, Anmeldeseite, Kartenoberfläche und statische Dateien liefern HTTP 200,
keine PHP-Fatals.

---

## 12. Bewusst nicht geändert

| Was | Warum |
|---|---|
| Aufteilung Django / PHP | Auch die HTTP-Aufrufe zwischen beiden Teilen bleiben, obwohl ein direkter Datenbankzugriff naheliegend wäre — das wäre ein Umbau der Fachlogik |
| Verzeichnislayout `/data/…` | Der Alt-Code setzt es voraus (`PROJECT_DIR`, relative Includes) |
| Mapbender-Version | Bleibt 2.8, wie festgelegt |
| Deprecation-Meldungen ohne Verhaltensänderung | dynamische Eigenschaften (~1.055), `SID` (~290), undefinierte Array-Schlüssel. Ein Umbau wäre ein Eingriff in die Fachlogik; die Meldungen bleiben sichtbar, damit echte Fehler nicht untergehen |
| Mitgelieferte Fremdbibliotheken | Beispiel- und Testverzeichnisse von DataTables und PHPMailer werden nie ausgeführt; nur ihre Syntaxfehler wurden behoben, damit im Baum keine kaputte Datei zurückbleibt |

---

## Karten-Oberflächen: warum sie leer blieben

Der Auftraggeber meldete „keine einzige GUI lädt richtig, bei einer lande ich in
einer Reloadschleife". Dahinter standen vier unabhängige Ursachen. Alle
lieferten HTTP 200 — ein Statuscode-Test konnte davon nichts bemerken.

### 1. Der Schritt „qualify the main gui" fehlte

`install.bash` Zeile 658-668 setzt nach der Dienstregistrierung Ausschnitt und
Koordinatensystem der Karten-Oberflächen. Dieser Schritt war beim Nachbau nicht
übertragen worden. Folge: Mapbender leitete den Startausschnitt aus dem
Capabilities-Dokument des Dienstes ab. Bei einem deutschlandweiten Dienst steht
die Karte damit auf Maßstab 1:50.000.000 — sichtbar als weiße Fläche.

Übertragen nach `scripts/qualify-guis.sh`. Der Ausschnitt kommt aus
`MAP_EXTENT_CSV` (Vorgabe `289000,5423000,465000,5647000`, `EPSG:25832`) und
wird am Wurzel-Layer des Dienstes an Position 0 gesetzt — genau dort, wo
`class_map.php` ihn liest.

### 2. Kartenfenster fest auf 1000 × 600 Pixel

`install.bash` trug feste Obergrenzen in `gui_element_vars` ein. Auf heutigen
Bildschirmen blieb dadurch ein breiter grauer Rand stehen. Jetzt über
`MAP_MAX_WIDTH` / `MAP_MAX_HEIGHT` einstellbar, Vorgabe `false` — das
Kartenfenster folgt der Fenstergröße (`resize_option=auto`). Das Kartenbild ist
damit 1600 × 1000 statt 1000 × 600.

### 3. Startdienst mehrfach in derselben Oberfläche registriert

`register-initial-services.sh` prüfte nur, ob eine Oberfläche **irgendeinen**
Dienst hat. Schlug die Abfrage fehl oder kam ein zweiter Dienst von Hand hinzu,
wurde der Startdienst erneut registriert — `Geoportal-RLP` hatte TopPlusOpen am
Ende viermal.

Das ist mehr als ein Schönheitsfehler: Mapbender fasst Layer mit gleicher
GetMap-Adresse zu **einer** Anfrage zusammen. Die komplette Layerliste stand
dadurch dreifach im `LAYERS`-Parameter:

```
LAYERS=web,web_grau,…,web_light_grau,,web,web_grau,…,web_light_grau,,web,…
```

Der Dienst wies die Anfrage ab, der Browser meldete `ERR_BLOCKED_BY_ORB`, die
Karte blieb weiß.

Behoben an zwei Stellen:

- die Prüfung fragt jetzt nach **der konkreten Dienstadresse**
  (`wms_upload_url`), nicht nach „irgendeinem Dienst"
- ein vorgeschalteter Aufräumschritt entfernt vorhandene
  Mehrfachregistrierungen und nummeriert die Positionen lückenlos nach. Alle
  Fremdschlüssel auf `wms` sind `ON DELETE CASCADE`, ein `DELETE FROM
  mapbender.wms` räumt Layer, Ausschnitte und Zuordnung vollständig mit ab.

### 4. Bereits zuvor behoben: falscher MIME-Typ

PHP-Dateien, die JavaScript ausliefern, gingen als `text/html` heraus und wurden
wegen `X-Content-Type-Options: nosniff` verworfen. Behoben über
`default_mimetype` je `<Directory>` im VHost.

### Nicht unser Fehler: Umlaute in Layernamen

„StraÃen" statt „Straßen" stammt vom externen Dienst `lbm-geo.rlp.de`, der
doppelt kodiertes UTF-8 (`c3 83 c2 9f`) ausliefert und dabei `encoding="UTF-8"`
angibt. Mapbender speichert, was es bekommt. Der XML-Parser wurde geprüft und
arbeitet korrekt.

---

## Browsertest: Prüfungen ergänzt

Der Browsertest ist der einzige Test, der die obigen Fehler finden konnte.
Ergänzt wurden:

| Prüfung | Findet |
|---|---|
| Navigationen des Hauptrahmens zählen (> 2 = Fehler) | **Reloadschleifen** |
| sichtbares `GetMap`-Bild mit `naturalWidth > 200` verlangen | weiße Karte trotz vorhandener Bedienelemente |

Die Zugangsdaten stehen nicht mehr im Test, sondern kommen aus
`GEOPORTAL_TEST_USER` / `GEOPORTAL_TEST_PASSWORD`.

**Stand:** 36 von 36 Browsertests, 19 von 19 OWS-Tests bestanden.
`tests/functional_test.py` bricht derzeit ab (zwei Cookies namens `MAPBENDER`,
siehe `handover.md`, Abschnitt „Offen").

---

## Die Reloadschleife: Ursache gefunden und behoben

Der Auftraggeber meldete, dass bei der Oberfläche `gui` „der Browser völlig
durchdreht, etwas herunterlädt und ein Popup im Sekundentakt hin und her
springt". Das war reproduzierbar: **500 Anfragen in 15 Sekunden**, davon 186×
dieselbe GetMap-Anfrage, dazu 25 ungewollte Downloads.

### Ursachenkette

Ermittelt durch Anhängen an `setMapRequest()` und Auslesen des JavaScript-Stacks
(von unten zu lesen):

```
imgerror                (mod_treefolderPlain.php:434)
  -> checkNode(path, 0, false)      schaltet die Ebene ab
  -> onclick                        des Kontrollkästchens
  -> handleSelectedWMS
  -> setSingleMapRequest -> setMapRequest
  -> neues Kartenbild -> schlägt wieder fehl -> imgerror -> ...
```

`imgerror()` hat eine Wiedereintrittssperre: `if(state[wms]!=-1 …)`. Sie war
wirkungslos, weil `checkComplete()` bei jedem neu angelegten Kartenbild
`state[wms]=0` setzt und die Sperre damit wieder aufhebt.

Zwei Folgen:

- **Dauerfeuer von GetMap-Anfragen** — das „Durchdrehen".
- **Downloads.** Der Fehlerdialog bettete die fehlgeschlagene Adresse als
  `<iframe>` ein. Liefert der Dienst statt eines Bildes etwas anderes (der
  Demo-Dienst `www2.demis.nl` antwortet mit `application/vnd.ogc.wms_xml`),
  lädt der Browser die Antwort herunter — bei jedem Durchlauf erneut.
- Der Dialog wurde bei jedem Durchlauf neu erzeugt: das „im Sekundentakt
  springende Popup".

### Behebung

In `mod_treefolderPlain.php` und `mod_treefolderPlain2019.php`:

- neue Merkliste `wmsFailed`, die **nicht** zurückgesetzt wird. Ein Dienst, der
  nicht antwortet, wird einmal gemeldet und dann in Ruhe gelassen.
- der Fehlerdialog **verlinkt** die Adresse, statt sie einzubetten. Damit löst
  eine Fehlerantwort keinen Download mehr aus.
- ein bereits offener Fehlerdialog wird entfernt, bevor ein neuer erscheint.

Ergebnis: 500 → 89 Anfragen, 186× → 2× GetMap, 25 → 0 Downloads,
213 → 10 Navigationen.

### Einordnung

Der Fehler stammt **nicht** aus der Migration. Ein Vergleich mit dem
Erstimport zeigt, dass an dieser Datei nur `count()` → `mb_count()` geändert
wurde. Es ist ein Bestandsfehler von Mapbender 2.8, der jeden nicht
erreichbaren WMS trifft — auch einen echten Dienst, der vorübergehend ausfällt.
Die Behebung ist deshalb für den Produktivbetrieb relevant, nicht nur für die
Demo-Oberflächen.

---

## Der Test hat den Zustand selbst zerstört

`tests/ows_test.sh` registrierte bei **jedem** Lauf denselben WMS in die
produktive Oberfläche und räumte nie auf. Nach mehreren Läufen war TopPlusOpen
viermal zugeordnet — und weil Mapbender Layer mit gleicher GetMap-Adresse zu
einer Anfrage zusammenfasst, stand die Layerliste mehrfach im
`LAYERS`-Parameter. Der Dienst wies die Anfrage ab, die Karte blieb weiß.

Der Test machte also genau den Zustand kaputt, den er prüfen sollte.

Behoben: `trap cleanup EXIT` entfernt die angelegten Dienste wieder und
nummeriert die Positionen nach. Die WFS-Kennung wird gegen den Stand **vor**
der Registrierung geprüft, damit bei einer fehlgeschlagenen Registrierung nicht
ein fremder Dienst gelöscht wird.

---

## Testabdeckung auf alle Oberflächen erweitert

Bisher prüfte der Browsertest 11 Oberflächen — die von GeoPortal.rlp. Die
Endlosschleife trat in einer der **mitgelieferten Mapbender-Demo-Oberflächen**
auf, die nicht im Test waren. Eine Oberfläche, die über die Adresse erreichbar
ist, gehört in den Test.

Jetzt: **alle 36 Einträge aus `mapbender.gui`**, 86 Prüfungen.

Dabei wurden drei Gruppen sauber unterschieden:

| Gruppe | Beispiel | Erwartung |
|---|---|---|
| GeoPortal-Oberflächen | `Geoportal-RLP`, `admin_*` | vollständiger Aufbau, Karte |
| Oberflächen ohne Besitzer | `PortalAdmin`, `layout_with_map_and_toolbar` | Weiterleitung zur Anmeldung |
| Dienst-Container | `service_container1*` | keine Oberfläche (0 `gui_element`) |

Die englischen Varianten `PortalAdmin` und `Administration` bekommen von
`install.bash` nie einen Besitzer — es installiert nur die `_DE`-Varianten. Die
Weiterleitung ist also korrekte Zugriffskontrolle, kein Defekt.

Zwei 404er in Demo-Oberflächen (`mod_meetingPoint.php`,
`frames/theme/default/style.css`) verweisen auf Dateien, die Mapbender 2.8 nie
ausgeliefert hat — im Originalbaum fehlen sie genauso.

### Neue Prüfungen im Browsertest

| Prüfung | Findet |
|---|---|
| Navigationen des Hauptrahmens (> 2) | Reloadschleifen |
| `download`-Ereignisse | ungewollte Downloads |
| gleiche Adresse > 15× (ohne BBOX/WIDTH/HEIGHT) | Anfragenstürme ohne Navigation |
| sichtbares `GetMap`-Bild | weiße Karte trotz Bedienelementen |

---

## Zwei `MAPBENDER`-Cookies — geklärt, kein Defekt

Der funktionale Test brach mit `CookieConflictError` ab. Die beiden Cookies
unterschieden sich nicht im Pfad, sondern in der **Domain**: `localhost.local`
und `192.168.66.23`.

Ursache: der Test lief gegen `http://localhost:8100`, während die Installation
auf `192.168.66.23:8100` eingestellt ist. Der OWS-Proxy baut seine Adressen aus
der Konfiguration und leitet mitten im Ablauf auf den konfigurierten Namen um —
ab da liegen zwei Sitzungen für zwei Domains vor.

Das ist kein Fehler des Codes, aber eine **Betriebsregel**: das Portal muss
unter dem Namen aufgerufen werden, der in `SERVER_URL`/`GEOPORTAL_HOSTNAME`
steht. Sonst verliert der Nutzer beim ersten Proxy-Aufruf seine Sitzung.

`tests/functional_test.py` liest die Basisadresse jetzt aus `SERVER_URL` in
`.env` und warnt ausdrücklich, wenn mehrere `MAPBENDER`-Cookies auftreten.

---

## Prüfung der Fremdanalyse (`google-ai.md`)

Eine externe Analyse behauptete, lesende Zugriffe auf `null` in
`class_wms.php` seien in PHP 8.4 **fatale Fehler** und brächen die Ausgabe ab,
weshalb neu registrierte Dienste nicht in der Oberfläche erschienen.

Nachgemessen in der laufenden Installation (PHP 8.4.24):

```
$o->layer_metadataurl[0]->href   -> NULL, Skript läuft weiter (Warning)
$o->layer_style[0]["name"]       -> NULL, Skript läuft weiter (Warning)
"..." . $o->layer_metadataurl[0]->href . "..."  -> ergibt ''
```

Beides ist eine **Warnung**, kein fataler Fehler — das Verhalten entspricht
PHP 7. Fatal ist seit PHP 8 nur das **Schreiben** einer Eigenschaft auf `null`;
genau dafür gibt es `mb_obj()`.

Belege gegen die These:

- **0** fatale Fehler im PHP-Protokoll
- `display_errors = Off` — die Warnungen landen im Protokoll und können die
  JavaScript-Antwort nicht verfälschen
- Gegenprobe: ein frisch registrierter WMS (BKG VG250) erschien mit allen
  10 Layern im Ebenenbaum **und** rendert in der Karte, ohne eine einzige
  fehlgeschlagene Anfrage

Richtig an der Analyse ist, dass die Konstrukte existieren und Warnungen
auslösen (619× „Attempt to read property", 2417× „Trying to access array
offset"). Sie stehen in der Liste der geduldeten Meldungen. Der vorgeschlagene
Umbau auf `?->`/`??` wäre nicht schädlich, behebt aber kein bestehendes
Fehlverhalten.

**Stand: 67/67 funktionale Tests, 86/86 Browsertests, 19/19 OWS-Tests.**

---

## Warum die Suche keinen Dienst fand

Ein als `root` registrierter WMS erscheint **niemals** in der Suche. Das ist
kein Fehler, sondern die Bauart von GeoPortal.rlp — der Katalog listet Dienste
von *Registrierungsstellen*, nicht die des technischen Superadministrators.

Drei Stufen müssen erfüllt sein, alle drei sind an den **Besitzer** gebunden:

| Stufe | Bedingung | Wer erfüllt sie |
|---|---|---|
| `mb_wms_availability` | Eintrag aus der Überwachung. `mod_monitorCapabilities_main.php` läuft mit `group:21` und wählt Dienste über `getWmsByWmsOwner()` | nur Dienste von Mitgliedern der Gruppe 21 („Bereichsadmin") |
| `search_wms_view` | Dienst gehört einer veröffentlichenden Gruppe **oder** einem Nutzer aus `users_for_publishing` (fest `mb_group_id = 21`) | ebenso |
| `wms_search_table` | Momentaufnahme, neu aufgebaut durch `run-cron.sh all-matviews` | — |

`root` (Nutzer 1) ist Mitglied der Gruppen 20 und 22, **nicht** 21. Alle 39
registrierten Dienste gehörten root — der Katalog war deshalb komplett leer.

Nachgewiesen in einer zurückgerollten Transaktion:

```
A) nur Verfügbarkeit, Besitzer root                ->  0 Treffer
B) zusätzlich Gruppe 23 zugeordnet                 ->  8 Treffer
C) Besitzer = bereichsadmin1 (Gruppe 21)           ->  8 Treffer
```

### Der übersehene Installationsschritt

`install.bash` unterscheidet das ausdrücklich (Zeilen 121-128):

```bash
wms_1..wms_5   userId=1   -> Karten-Oberflächen   (nur Anzeige)
wms_6          userId=3   -> service_container1_free  (Katalog)
```

Zeile 649 führt `wms_6_register_cmd` aus. Diesen Schritt hatte
`register-initial-services.sh` nicht übernommen — eine Neuinstallation hatte
deshalb eine funktionierende Karte, aber einen leeren Katalog.

Nachgetragen: der Dienst wird jetzt als `MB_SUBADMIN_USER_ID` (Vorgabe 3) in
`CATALOG_GUI` (Vorgabe `service_container1_free`) registriert, einstellbar über
`INITIAL_CATALOG_WMS_URL`. Der Originaldienst `gis.mffjiv.rlp.de` ist nicht mehr
erreichbar; Vorgabe ist ein öffentlicher BKG-Dienst.

Damit liefert die Suche nach `run-cron.sh monitor` und
`run-cron.sh all-matviews` 10 Treffer.

### Folgefund: ein echter PHP-8-Fatal

Mit gefülltem Katalog trat sofort ein bis dahin unerreichbarer Fehler auf:

```
PHP Fatal error: Attempt to assign property "id" on null
in mod_showOrganizationList.php:86
```

`$jsonOutput->organizations[$i]->{'id'} = …` — das Array-Element existiert
nicht, PHP 7 legte dort automatisch ein `stdClass` an, PHP 8 bricht ab.

Ursache war eine Lücke im Migrationswerkzeug: `OBJ_VIVIFY` in
`php84-migrate.py` erfasste als abschließende Eigenschaft nur `->name`, nicht
die geschweifte Schreibweise `->{'name'}`. Muster erweitert, erneut angewandt —
**54 weitere Stellen in 8 Dateien** auf `mb_obj()` umgestellt.

Das ist ein gutes Beispiel für die Art Fehler, die der Auftraggeber gemeint
hat: die Zeile war seit Beginn defekt, wurde aber erst durchlaufen, als die
Organisationsliste zum ersten Mal Inhalt hatte.

### Test nachgeschärft

Die Suche wurde bisher nur auf HTTP 200 geprüft — den liefert sie auch bei
leerem Katalog. `tests/ows_test.sh` prüft jetzt zusätzlich, dass
`wms_search_table` Zeilen hat und die Suche mehr als 0 Treffer liefert.

**Stand: 67/67 funktionale, 86/86 Browser-, 21/21 OWS-Tests, 0 PHP-Fatals.**

---

## Die Suche fragte den falschen Server

Nach dem Nachtragen des Katalogdienstes lieferte Mapbenders Suchschnittstelle
10 Treffer, die Suche im Portal blieb aber leer. Ursache war eine zweite, davon
unabhängige Fehlerquelle in `searchCatalogue/utils/url_conf.py`:

```python
URL_BASE_PRIMARY_SEARCH = HTTP_OR_SSL + "geoportal.rlp.de/mapbender/"
URL_BASE_GEOPORTAL      = "http://geoportal.rlp.de/mapbender/"
```

Django ruft für die Katalogsuche serverseitig `mod_callMetadata.php` auf —
und zwar unter dieser fest verdrahteten Adresse. „Eigener Katalog" durchsuchte
damit den **Produktionsserver von GeoPortal.rlp**, nicht die eigene
Installation. Für den Betreiber jenes Servers stimmte das; jede andere
Installation zeigt so nie eigene Treffer, egal wie viele Dienste registriert
sind.

Das ist dieselbe Fehlerklasse wie bei `LOGIN`, `OWSPROXY` und `SERVERIP`
(fest verdrahtete Adressen aus der Produktionsumgebung), nur an einer Stelle,
die beim ersten Durchgang übersehen wurde — die dortige Umstellung betraf nur
`URL_BASE_LOCALHOST`.

Beide Konstanten zeigen jetzt auf die eigene Installation und sind über
`PRIMARY_SEARCH_BASE_URL` bzw. `GEOPORTAL_BASE_URL` umstellbar, falls jemand
bewusst den RLP-Katalog durchsuchen will.

Ergebnis: die Portalsuche zeigt „Darstellungsdienste (10)" samt Facetten
(ISO 19115 → „Grenzen (9)").

### Test nachgeschärft

Der Browsertest rief bisher `/search/?keywords=Wald` auf und zählte Text — das
bestand auch bei völlig leerer Suche, weil die Trefferliste per POST
nachgeladen wird und das Gerüst drumherum immer vorhanden ist.

Jetzt tippt der Test in das echte Suchfeld (`#geoportal-search-field`) und
verlangt eine Trefferzahl größer null.

**Stand: 67/67 funktionale, 87/87 Browser-, 21/21 OWS-Tests.**

---

## Konstruktoren nach PHP-4-Art — 21 Klassen ohne Initialisierung

Der Auftraggeber meldete, der Ebenenbaum sehe falsch aus: alle Layer stünden
flach untereinander statt nach Diensten gruppiert. Das führte zum bislang
schwerwiegendsten Fund.

### Ursache

```php
class layer extends wms {
    function layer($id, $parent) {      // Konstruktor nach PHP-4-Art
        $this->layer_id = $id;
        $this->layer_parent = $parent;
    }
```

Bis PHP 7 galt eine Methode, die genauso heißt wie ihre Klasse, als
Konstruktor. **Seit PHP 8.0 ist diese Schreibweise ersatzlos entfernt.** Die
Methode existiert weiter, wird bei `new` aber nicht mehr aufgerufen — ohne
Fehler, ohne Warnung, ohne Protokolleintrag.

Mapbender legt beim Einlesen der Capabilities je Layer ein
`new layer($pos, $parent)` an. Da der Konstruktor nicht mehr lief, blieben
`layer_id` und `layer_parent` leer, und jeder Layer landete **ohne Elternknoten
und mit Position 0** in der Datenbank:

```
20154 | pos=0 | parent='' | strassennetz_rlp_aktuell     <- Wurzel
20155 | pos=0 | parent='' | Bundesstrassen               <- muesste parent='0' sein
20156 | pos=0 | parent='' | Landesstrassen
...
```

Die Registrierung meldete dabei keinen Fehler und legte die richtige Anzahl
Layer an. Sichtbar wurde es erst im Ebenenbaum.

Zum Vergleich: von den 475 Layern des Auslieferungsbestands hatten 402 einen
Elternknoten — die stammen aus SQL-Dumps. Nur **live registrierte** Dienste
waren betroffen.

### Umfang

Ein Scan über den Bestand fand **40 solcher Methoden**. Nach Abgrenzung je
Klasse (Klammerzählung, damit mehrere Klassen je Datei richtig zugeordnet
werden) blieben **21 echte Konstruktoren**; die übrigen 19 gehören zu Klassen,
die bereits ein `__construct` besitzen — dort ist die gleichnamige Methode seit
jeher eine gewöhnliche Methode und wurde nicht angefasst.

Betroffen waren unter anderem:

| Klasse | Auswirkung |
|---|---|
| `layer` | Ebenenbaum ohne Hierarchie, Layer-Reihenfolge verloren |
| `FPDF`, `pdf_parser`, `fpdi_pdf_parser`, `pdf_context`, `ASCII85Decode`, `LZWDecode` | PDF-Druck |
| `weldMaps` | Zusammensetzen der Kartenbilder |
| 12 SLD-Klassen (`TextSymbolizer`, `PolygonSymbolizer`, `BinaryComparisonOp`, …) | Stilgebung über SLD |

Neues Werkzeug: `scripts/php84-fix-old-constructors.py` (string- und
kommentarbewusst, mit Klassenabgrenzung über Klammerzählung).

Nach der Umstellung liest Mapbender die Hierarchie wieder korrekt ein:

```
20231 | pos=0 | parent=''  | strassennetz_rlp_aktuell
20232 | pos=1 | parent='0' | Bundesstrassen
20233 | pos=2 | parent='0' | Landesstrassen
```

Der Ebenenbaum zeigt jetzt je Dienst einen aufklappbaren Ordner.

**Wichtig für den Betrieb:** Dienste, die unter dem fehlerhaften Stand
registriert wurden, behalten die flache Struktur. Sie müssen einmal neu
registriert werden. Aus einer Altinstallation übernommene Daten sind nicht
betroffen — dort lief die Registrierung noch unter PHP 5/7.

### Test nachgeschärft

`tests/ows_test.sh` prüft nach der Registrierung jetzt, dass genau eine Wurzel
und mehrere untergeordnete Layer entstehen und dass die Positionen sich
unterscheiden. Beides war zuvor ungeprüft — die reine Layer-Anzahl stimmte ja.

---

## Umlaute: nachgemessen, liegt am Dienst

Der Verdacht wurde erneut geprüft, diesmal mit Rohbytes.

Der Dienst `lbm-geo.rlp.de` liefert für „Landstraßen":

```
Landstra c3 83 c2 9f en        Content-Type: …; charset=UTF-8
```

`c3 9f` wäre das korrekte UTF-8 für `ß`. Geliefert wird `c3 83 c2 9f` — also
`ß` in UTF-8, anschließend nochmals als Latin-1 gelesen und erneut nach UTF-8
kodiert. Der Dienst deklariert dabei `charset=UTF-8`.

Das frisch abgerufene Dokument (16.617 Byte) und das in der Datenbank
gespeicherte (16.618 Byte, ein Byte Zeilenumbruch aus psql) sind identisch —
Mapbender speichert unverändert, was es bekommt. Der XML-Parser wurde
zusätzlich in drei Varianten geprüft (`xml_parser_create("")`, ohne Argument,
mit `"UTF-8"`); alle drei liefern dieselbe, korrekte Struktur.

**Der Fehler liegt beim Anbieter des Dienstes.** Reparieren ließe sich das nur
durch Raten beim Einlesen, was bei Diensten mit korrekter Kodierung Schaden
anrichten würde.

**Stand: 67/67 funktionale, 87/87 Browser-, 23/23 OWS-Tests.**

---

## „Karte anzeigen" führte ins Leere

Der Auftraggeber meldete: in den Metadaten eines gefundenen Dienstes führt der
Knopf **„Karte anzeigen"** nur zu *„Die angefragte Seite scheint nicht zu
existieren"*.

### Ursache

Mapbender baut die Adresse dieses Knopfes aus der Konstanten `WRAPPER_PATH`
(`http/php/mod_showMetadata.php:1029`):

```php
$showMapUrl = $mapbenderBaseUrl.WRAPPER_PATH."?LAYER[zoom]=1&LAYER[id]=".$id."…";
```

`WRAPPER_PATH` stand auf `/portal/karten.html`. Das war eine **TYPO3-Seite**
des alten Portals; ihr Quelltext liegt noch unter
`resources/customconfigs/de-rp/data/portal/includes/karten_de.php`. Sie nahm
die GET-API-Parameter entgegen und reichte sie an
`mapbender/frames/index.php` weiter.

TYPO3 gehört nicht mehr zum Projekt — die Adresse gibt es seither nicht mehr,
und Django beantwortet sie mit 404. Derselbe tote Verweis stand fest verdrahtet
auch in `searchCatalogue/views.py` (`//localhost/portal/karten.html?`).

### Was an die Stelle tritt

Die Aufgabe des TYPO3-Wrappers erfüllt heute die Django-Route **`/map-viewer/`**
(`useroperations.views.map_viewer_view`): sie rendert dieselbe Vollbildkarte
und reicht dieselben Parameter an `mapbender/frames/index.php` weiter.

Sie nahm die Parameter allerdings nur eingepackt in `searchResultParam`
entgegen — so schickt sie die Suche per Ajax. Ein Verweis aus den Metadaten
schreibt sie unverpackt in die Adresse. Beides ist jetzt zulässig:

```python
if is_regular_call and any(request_get_params_dict.get(n) for n in GET_API_PARAMS):
    request_get_params = dict(request_get_params_dict)
```

Die zulässigen Parameter stehen in `useroperations/settings.py` als
`GET_API_PARAMS` (`LAYER[id]`, `WMC`, `WMS`, `FEATURETYPE[id]`, `GEORSS`,
`KML`, `GEOJSON`, `DATASETID`, `ZOOM`) — dieselbe Liste, die schon die alte
TYPO3-Seite kannte.

`WRAPPER_PATH` zeigt nun auf `/map-viewer/`, ebenso der Verweis in
`searchCatalogue/views.py`.

### Geprüft

Der Knopf öffnet `…/map-viewer/?LAYER[zoom]=1&LAYER[id]=…`, der Kartenclient
lädt den Dienst, und das Kartenbild erscheint. Der Ablauf steckt jetzt als
Regressionsprüfung im Browsertest (Gruppe `dienste`).

---

## Die Suche brach sporadisch mit einer Fehlerseite ab

Beim Nachprüfen im Browser fiel auf: eine Suche mit echtem Begriff lieferte
mal Treffer, mal die Seite *„Laufende Wartungsarbeiten"* — die 500-Seite des
Portals. Der HTTP-Test konnte das nicht sehen, denn die Trefferliste wird per
Ajax nachgeladen, und die Fehlerseite kommt mit Status 200 zurück.

### Ursache

```
File "searchCatalogue/utils/viewHelper.py", line 900, in get_search_filters
TypeError: 'NoneType' object is not subscriptable
```

`resource_val["filter"]` war `null`. Der Filterblock (die Anzeige „so haben Sie
gesucht") wird von `mod_callMetadata.php` **als Datei** abgelegt und von
`class_metadata.php` wieder eingelesen:

```php
$filename = $tempFolder."/".$searchId."_filter.json";
$admin->putToStorage($filename, $queryFilter, TMP_SEARCH_RESULT_STORAGE, …);
```

Das Portal fragt die fünf Ressourcentypen (wms, wfs, wmc, dataset,
application) **gleichzeitig in fünf Threads** ab — alle mit derselben
`searchId` und damit derselben Datei. `putToStorage` schrieb mit
`file_put_contents`, und das kürzt die Datei zuerst auf null. Wer in diesem
Moment las, bekam eine leere Datei und damit `"filter": null`.

Nachgemessen, fünf Läufe hintereinander:

```
run 0 {'wfs': dict, 'wmc': NoneType, 'application': dict, 'dataset': dict, 'wms': dict}
run 1 {'wmc': dict, 'dataset': NoneType, 'application': NoneType, 'wms': NoneType, 'wfs': dict}
```

Daher „mal ja, mal nein". Der frühere grüne Browsertest hatte schlicht Glück.

### Behoben an zwei Stellen

`class_administration.php` schreibt jetzt unteilbar — erst in eine
Zwischendatei im selben Verzeichnis, dann `rename()`. Umbenennen ist unter
POSIX unteilbar, ein Leser sieht entweder den alten oder den neuen Stand:

```php
function atomicFilePut($filename, $content) { … rename($tmp, $filename); }
```

Zusätzlich hält `get_search_filters` einen fehlenden Filterblock aus, statt die
ganze Trefferliste abzubrechen — die Suche selbst hatte ja Ergebnisse
geliefert. Dieselbe Nachsicht bekam die Auswertung der Fremdkataloge in
`searchCatalogue/views.py`.

Nach der Korrektur: fünf von fünf Läufen mit vollständigem Filterblock, die
Suche nach „Verwaltungsgebiete" liefert wieder ihre 10 Darstellungsdienste.

---

## Vorschaubild in den Metadaten: feste https-Adresse

Der Browsertest meldete auf der Metadatenseite
`ERR_SSL_PROTOCOL_ERROR` für
`https://192.168.66.23:8100/cgi-bin/mapserv?…`.

`tools/wms_extent/extent_service.conf` setzte das Übersichtsbild („wo liegt
dieser Dienst?") fest auf **https**:

```php
DEFINE("EXTENTSERVICEURL","https://".$_SERVER['HTTP_HOST']."/cgi-bin/mapserv?…");
```

Diese Installation läuft ohne TLS auf einem einfachen http-Port. Der Browser
fragte also eine Adresse ab, die es nicht gibt, und das Vorschaubild blieb
leer. Das Schema richtet sich jetzt nach der laufenden Anfrage — dieselbe
Prüfung, die `mod_showMetadata.php` schon für alle anderen Adressen anstellt.
Hinter einem TLS-Vorschalter greift zusätzlich `X-Forwarded-Proto`.

---

## Browsertest: Dienstregistrierung aufgenommen

Der Browsertest lief bisher auf vorhandenen Daten. Der Weg, den ein Betreiber
tatsächlich geht — **Capabilities-Adresse ins Formular, abschicken, Dienst in
der Karte wiederfinden** — war nur über die Befehlszeile geprüft
(`registerOwsCli.php` in `ows_test.sh`). Genau in diesem Weg lag der gemeldete
Fehler.

Neue Gruppe `dienste` in `tests/browser/browser_test.py`:

| Prüfung | worauf sie anspringt |
|---|---|
| Registrierungsformular erreichbar | Anmeldung wird nicht an Mapbender durchgereicht |
| WMS über das Formular registriert | Capabilities-Auswertung über die Oberfläche |
| Metadaten des neuen Dienstes | Metadatenanzeige, Vorschaubild |
| Knopf „Karte anzeigen" zeigt auf eine gültige Adresse | toter `WRAPPER_PATH` |
| „Karte anzeigen" lädt den Dienst wirklich | Ebenenbaum und sichtbares Kartenbild |

Der Test registriert einen echten Dienst (BKG TopPlusOpen, wie `ows_test.sh`)
und schreibt dessen `wms_id` nach `shots/registrierte_dienste.txt`;
`tests/browser/run.sh` entfernt ihn danach wieder. Die Liste wird zu Beginn
bewusst **nicht** geleert: bricht ein Lauf ab, bevor er aufräumen konnte, holt
der nächste Lauf die Reste mit weg.

Das ist kein Schönheitsproblem. Mapbender fasst Layer mit gleicher
GetMap-Adresse zu **einer** Anfrage zusammen. Steht ein Dienst zweimal in einer
Oberfläche, enthält der `LAYERS`-Parameter die Layerliste doppelt, der Anbieter
weist die Anfrage ab, und die Karte bleibt weiß. Genau das trat während der
Arbeit einmal auf und ließ `Geoportal-RLP_2019` scheitern — ein
Registrierungsrest aus einem abgebrochenen Versuch.

### Playwright

Der Browsertest benutzte von Anfang an Playwright. Zusätzlich ist der
**Playwright-MCP-Server** in `.mcp.json` eingetragen
(`npx @playwright/mcp@latest --headless --isolated`), damit sich der Browser
auch außerhalb der Testsuite steuern lässt.

**Stand: 67/67 funktionale, 92/92 Browser-, 23/23 OWS-Tests.**

---

# Vollständiger Durchgang im Browser: 9 Fehler

Auftrag: als `root` und als frisch angelegter Nutzer alles durchspielen, WMS
und WFS hochladen, kategorisieren, die Downloadmodule benutzen, PHP-Fehler
sofort beheben.

Der Reihe nach das, was dabei aufschlug.

## 1. Registrierung war ohne Mailserver unmöglich (Django)

Das Anmeldeformular ausfüllen und abschicken endete auf der 500-Seite
„Laufende Wartungsarbeiten", und **das Konto war weg**.

```python
send_mail(..., fail_silently=False)   # wirft ConnectionRefusedError
user.save()                           # kam nie an die Reihe
```

Im Container hört nichts auf Port 25. Zwei Fehler übereinander:

* Die Mail wurde **vor** dem Anlegen verschickt. Jeder Aussetzer beim Versand
  kostete das Konto.
* Gefangen wurde nur `smtplib.SMTPException`. Ein nicht erreichbarer Server
  meldet aber `ConnectionRefusedError`, und das ist ein `OSError`.

Behoben: neuer Helfer `utils.send_mail_safe()` fängt beides und meldet den
Fehlschlag als Hinweis statt als Serverfehler. Alle sieben Aufrufstellen
umgestellt. Zwei davon hatten zusätzlich die Reihenfolge falsch:

| Stelle | vorher | jetzt |
|---|---|---|
| Registrierung | Mail, dann Konto anlegen | Konto anlegen, dann Mail |
| Passwort vergessen | neues Passwort speichern, dann verschicken | erst verschicken, nur bei Erfolg speichern |
| Rückmeldeformular | „Danke!" vor dem Versand | Dank nur, wenn die Mail rausging |

Das Passwort-Zurücksetzen war der unangenehmste Fall: ging die Mail nicht
raus, war das Konto ausgesperrt — Passwort ersetzt, niemand kannte das neue.

**Für diese Installation** ist zusätzlich der dateibasierte Mailversand
eingestellt (`.env`), weil es hier keinen Mailserver gibt. Die
Aktivierungslinks stehen unter `/data/mapbender/log/mail`. Für echten Versand
die beiden Zeilen entfernen und `EMAIL_HOST` setzen.

## 2. Jede fehlgeschlagene Anmeldung war blanko

```
PHP Fatal error: Uncaught Error: Undefined constant "__type"
in classes/class_user.php:887
```

`mb_obj($this->returnObject->error)->{__type} = "Method not possible";` —
gemeint war eine Eigenschaft namens `__type`, geschrieben als **Konstante**.
Bis PHP 7 wurde daraus stillschweigend die Zeichenkette `"__type"`, seit PHP 8
ist es ein Fatal.

Betroffen waren **12 Stellen**, alle auf Fehlerwegen: falsches Passwort,
unbekannter Name, nicht aktiviertes Konto, fehlende Berechtigung, kaputter
Aktivierungslink. Der erfolgreiche Fall lief daran vorbei — deshalb ist es nie
aufgefallen. Wer sich vertippte, bekam eine weiße Seite.

Behoben durch `->{'__type'}`. Nachher:

| Fall | Meldung |
|---|---|
| nicht aktiviertes Konto | „Konto nicht aktiv, bitte prüfen Sie Ihre Emails!" |
| falsches Passwort | „Anmeldung fehlgeschlagen" |
| unbekannter Name | „Anmeldung fehlgeschlagen" |

## 3. Drei Klassen luden gar nicht mehr

```
PHP Fatal error: Declaration of Gml_3_Factory::createFromGeoJson($geoJson)
must be compatible with GmlFactory::createFromGeoJson($geoJson, $gml)
```

Eine Unterklasse darf nicht weniger Parameter annehmen als die Oberklasse.
Bis PHP 7 war das eine Warnung, seit PHP 8.0 lädt die Klasse nicht.

Betroffen: `Gml_2_Factory`, `Gml_3_Factory`, `UniversalGmlFactory` (je
`createFromGeoJson` und `createFromXml`) sowie `geoRSSItem` und `geoRSSEntry`,
die dem `parse()` der Oberklasse einen **Pflicht**-Parameter hinzufügten. Damit
waren **GeoRSS-Import, Download-Feed und die gesamte GML-Verarbeitung** tot.

Ein Suchlauf über alle 1.100 PHP-Dateien nach demselben Muster (Vergleich der
Parameterzahlen über die Vererbungskette) findet jetzt **0 weitere Fälle**.

## 4. Die WFS-Capabilities des Portals: HTTP 500

`wfs.php` holt das Dokument auf zwei Wegen: mit `FEATURETYPE_ID` als
Datenbankzeile (Feld `doc`), ohne als blanke Zeichenkette. Gelesen wurde
danach in beiden Fällen `$xml_row["doc"]`.

Bis PHP 7 gab `"eine Zeichenkette"["doc"]` mit einer Warnung das erste Zeichen
zurück, seit PHP 8 ist es ein `TypeError`. Der Aufruf der Capabilities eines
**ganzen** Dienstes endete in einem leeren HTTP 500. Jetzt liefern beide Wege
dieselbe Struktur — 108 KB Capabilities.

## 5. Die Downloadschnittstelle brach dreifach ab

Der Weg zu GeoJSON und Shape ist `mod_linkedDataProxy.php`, die
REST-Schnittstelle unter `spatial-objects`. Drei Fehler hintereinander:

1. Der GML-Factory-Fatal aus Punkt 3 (die Schnittstelle lädt die Klassen).
2. `Attempt to assign property "rel" on null` — **101 Stellen** in dieser
   einen Datei.
3. `Allowed memory size of 4194304000 bytes exhausted` in `class_bbox.php`.

Zu (3): `Mapbender_bbox::union()` rief sich je Element einmal selbst auf, und
`array_pop()` erzwingt dabei jedes Mal eine Kopie des Restarrays — der
Speicherbedarf wächst **quadratisch** zur Zahl der Objekte. Bei einer Sammlung
mit vielen Features reichten 4 GB nicht. Jetzt iterativ; die Vereinigung von
Ausdehnungen ist assoziativ, das Ergebnis ist dasselbe.

Danach: **1,5 MB GeoJSON in 20 Sekunden**, `application/vnd.geo+json`.

**Shape geht nicht** — und das ist kein Migrationsfehler. `SHAPEZIP` steht zwar
in der Liste der erlaubten Ausgabeformate, aber **nichts wertet es aus**; der
Codeblock, der das Format ausliefern würde, ist im Originalquelltext
auskommentiert. Wer `outputFormat=SHAPEZIP` anfragt, bekommt die HTML-Seite.
Das Werkzeug dafür wäre da (GDAL 3.10.3, `class_ogr.php`), es ist nur nicht
angeschlossen. Ich habe das **nicht** nachgebaut — das wäre eine neue Funktion,
keine Reparatur.

## 6. Die Zeitdimension (WMS-T): das Uhrensymbol

Vom Auftraggeber gemeldet: Klick auf die Uhr im Ebenenbaum →
`mod_transformTimeDimension.php` antwortet mit HTTP 500.

```
PHP Fatal error: Call to a member function format() on null
```

Ein Dienst kann seinen Zeitbereich auf zwei Arten angeben:

```
2026-07-26T21:55:00Z/2026-08-06T09:06:00Z/PT1M     Intervall
2026-08-03T09:05:30Z,2026-08-03T09:06:30Z,...      Werteliste  (hier: 107 KB)
```

`$endTime` wurde **nur für das Intervall** gesetzt. Bei einer Werteliste — so
liefern es die Radarschleifen des DWD — gab es die Variable nie. Jetzt wird
für `default=current` der jüngste aufgeführte Zeitpunkt genommen; das ist, was
„current" bei einer Aufzählung bedeutet.

## 7. Der Metadaten-Editor: Ebenenbaum und SQL ohne Bindung

```
PHP Fatal error: Object of class stdClass could not be converted to string
in plugins/mb_metadata_server.php:609
```

Drei Stellen setzten einen Wert **direkt aus der Anfrage** in die
SQL-Zeichenkette ein:

```php
$wmsId = $ajaxResponse->getParameter("id");
... "WHERE fkey_wms_id = $wmsId ORDER BY layer_pos"
```

Das ist zweierlei: ein Absturz, sobald der Client etwas anderes als eine Zahl
schickt — und eine **SQL-Einschleusung**, denn der Wert kommt ungeprüft aus
dem Anfragekörper. Alle anderen Abfragen derselben Datei benutzen
`db_prep_query`. Jetzt geprüft und gebunden, in allen drei Fällen (Layerbaum
zum WMS, WFS-Metadaten, Featuretypes zum WFS).

## 8. Das Vorschaubild in den Metadaten stand fest auf https

`tools/wms_extent/extent_service.conf` baute die Adresse des Übersichtsbildes
immer mit `https://`. Diese Installation läuft ohne TLS — der Browser meldete
`ERR_SSL_PROTOCOL_ERROR`, das Bild blieb leer. Das Schema richtet sich jetzt
nach der laufenden Anfrage, hinter einem TLS-Vorschalter greift zusätzlich
`X-Forwarded-Proto`.

## 9. Das Migrationswerkzeug hatte drei blinde Flecken

`php84-migrate.py` setzt `mb_obj()` um Zuweisungen an noch nicht angelegte
Objekte. Beim Durchspielen fielen drei Muster auf, die das Muster nicht traf:

| Lücke | Beispiel | gefunden bei |
|---|---|---|
| Leerzeichen vor dem Index | `$obj->links [0]->rel = …` | Downloadschnittstelle |
| Eigenschaftsname als Variable | `$layer->dim[$i]->$key = …` | Kartenclient |
| **nur die äußerste Ebene abgesichert** | `mb_obj($r->options->editable)->x` | Zeitdimension |

Die dritte wog am schwersten. Um `->editable` überhaupt zu erreichen, muss
`$r->options` schon ein Objekt sein — die bisherige Umstellung sicherte nur
die letzte Ebene:

```php
mb_obj($result->options->editable)->updateTime = true;
-> Attempt to modify property "editable" on null
```

Das Werkzeug legt `mb_obj()` jetzt um **jede** Zwischenebene und zieht dabei
auch die früher schon umgestellten Zeilen nach:

```php
mb_obj(mb_obj(mb_obj($result)->options)->editable)->updateTime = true;
```

Erneut angewandt: **1.307 Stellen in 54 Dateien**, alle mit `php -l` geprüft.
Die schwersten Brocken waren `class_metadata.php` (221),
`mod_linkedDataProxy.php` (180) und `mod_getDownloadOptions.php` (127) — also
genau Suche, Download und Metadaten.

---

## Was geprüft wurde und in Ordnung ist

* Registrierung, Aktivierung über den Mail-Link, Anmeldung als neuer Nutzer
* Rundgang als einfacher Nutzer über 13 Seiten; die Verwaltungsoberflächen
  weisen ihn korrekt ab
* WMS über das Formular registrieren (7 Layer, richtige Hierarchie)
* WFS über das Formular registrieren (8 Featuretypes, Modul automatisch
  angelegt)
* Metadaten-Editor für WMS, WFS und Datensätze
* Kategorien zuordnen: INSPIRE und ISO am Layer gesetzt und gespeichert
* GeoJSON über die REST-Schnittstelle herunterladen

## Was nicht geht — ohne dass es ein Fehler wäre

**Ein als `root` registrierter Dienst erscheint nicht im Katalog.** Der Katalog
listet Dienste von *Registrierungsstellen*; root ist der technische
Superadministrator und bewusst in keiner. Im Metadaten-Editor bleibt die
Auswahl „Registrierungsstelle" für root deshalb leer — sie füllt sich nur für
einen Nutzer mit Veröffentlichungsrecht in einer Gruppe (hier
`bereichsadmin1`, Gruppe `testgruppe1`). Das war schon im vorigen Durchgang
Thema.

**Neue Dienste fehlen in einer laufenden Sitzung.** Mapbender legt beim ersten
Öffnen einer Oberfläche eine Sitzungs-WMC an und stellt sie danach immer
wieder her. Was später dazukommt, ist nicht darin. Nachgewiesen mit drei
Sitzungen in einem Lauf:

```
A) Baum VOR der Registrierung:   DWD | Strassennetz | TopPlusOpen
B) in anderer Sitzung registriert: wms_id 945
A) Baum NACH der Registrierung:  DWD | Strassennetz | TopPlusOpen   (unverändert)
C) frische Sitzung:              DWD | Strassennetz | TopPlusOpen | TopPlusOpen
```

Abhilfe: der Knopf **„Kartenansicht zurücksetzen"** (`deleteSessionWmc`) oder
neu anmelden.

**Der Suchindex altert.** Die Suche läuft gegen `wms_search_table`, eine
Momentaufnahme, die `deploy/cron/run-cron.sh all-matviews` neu aufbaut. Im
Docker-Aufbau läuft **kein cron-Dienst** — die Momentaufnahme wird nie von
selbst erneuert. Das halte ich für einen echten Mangel des Aufbaus.

**Ein Dienst mit sehr vielen Layern zeichnet nicht.** Mapbender schaltet bei
der Registrierung alle Layer sichtbar und fasst sie zu *einer* GetMap-Anfrage
zusammen. Beim DWD-Dienst des Auftraggebers sind das 176 Layer und 9.123
Zeichen. Gemessen gegen `maps.dwd.de`:

| Layer | Adresslänge | Antwort |
|---|---|---|
| 3 | 455 | 200, `image/png` |
| 40 | 2.937 | `ServiceException: Rendering process failed` |
| 120 | 7.170 | 400 Bad Request |
| 176 | 9.829 | 400 Bad Request |

Zwei Grenzen übereinander: die Adresslänge des Webservers vor dem GeoServer
(üblich 8190 Byte) und der GeoServer selbst. Abhilfe für den Betrieb: im
Ebenenbaum nur die benötigten Layer sichtbar lassen.

## Prüfstand erweitert

| Gruppe | prüft |
|---|---|
| `anmeldung` | die Fehlerwege der Anmeldung melden etwas, statt blanko zu bleiben |
| `zeit` | Zeitdimension mit Werteliste **und** Intervall, plus Rastereinrastung |
| `dienste` (erweitert) | WFS registrieren, Capabilities über den Proxy, Sammlungen auflisten, GeoJSON mit Geometrien abholen |

Die Wertelisten-Prüfung erzeugt bewusst **300** Zeitpunkte — erst über
`$maxEntries` (200) nimmt die Schnittstelle den Zweig, in dem der Fehler saß.

**Stand: 67/67 funktionale, 101 Browserprüfungen, 23/23 OWS-Tests, 0 PHP-Fatals.**
Fünf Browserprüfungen stehen auf rot, solange der DWD-Dienst mit allen 193
Layern sichtbar geschaltet ist — der Test erkennt die abgewiesene
GetMap-Anfrage korrekt.

---

# Cron, Migrationswege, und was bewusst so bleibt

Drei Rückmeldungen des Auftraggebers zu den offenen Punkten des letzten
Durchgangs — mit einer klaren Leitlinie: **verhalten wie das Altsystem.** Wo
etwas im Original genauso war, bleibt es. Nur was durch PHP 8 oder Debian 13
kaputtgegangen ist, wird repariert.

## Was gegen das Altsystem geprüft und unverändert gelassen wurde

### Neue Dienste erscheinen nicht in einer laufenden Sitzung

Verglichen wurde Datei für Datei gegen den unveränderten Mapbender-2.8-Baum
unter `/opt/geoportal-ai/mapbender`:

| Datei | Befund |
|---|---|
| `http/plugins/mb_sessionWmc.js` | **identisch** zum Original |
| `http/php/mod_sessionWmc_server.php` | **identisch** zum Original |
| `http/javascripts/initWmcObj.php` | 64 geänderte Zeilen — **ausnahmslos** PHP-8-Anpassungen (`mb_obj`, `mb_count`, statischer Aufruf → Instanz) |

Der Mechanismus selbst (`if ($wmcDocSession && $loadFromSession->value === "1")`)
ist Originalcode. Auch der Schalter steht so in den Ausgangsdaten:

```sql
-- resources/db/gui_Geoportal-RLP.sql:50
INSERT INTO gui_element_vars(...) VALUES ('Geoportal-RLP','loadwmc','loadFromSession','1',...);
```

**Unverändert gelassen.** Aufgenommen in `verbesserungsvorschlaege.md`.

### Ein Dienst mit sehr vielen Layern zeichnet nicht

| Datei | Befund |
|---|---|
| `http/javascripts/map_obj.js` | identisch |
| `http/javascripts/map.js` | identisch |
| `http/plugins/mb_map.js` | identisch |
| `http/javascripts/wms.js` | eine eigene Korrektur (Platzhalter-Layer aus `LAYERS` heraushalten) |

Eine Suche nach `maxUrlLength`, `LimitRequestLine`, `maxLayers` oder
`splitRequest` im gesamten Originalbaum liefert **null Treffer** — das
Altsystem kannte keinerlei Behandlung der Adresslänge. Auch das Sichtbar\-
schalten aller Layer bei der Registrierung ist original (`class_wms.php`,
alle Abweichungen dort sind mechanisch).

**Unverändert gelassen.** Aufgenommen in `verbesserungsvorschlaege.md`.

---

## Cron: im Container hat er gefehlt

Das Produktivsystem hat cron, der Container nicht — nachgesehen:

```
$ crontab -l          -> sh: 1: crontab: not found
$ ls /etc/cron.d/     -> nur "php"
$ ps aux | grep cron  -> kein Prozess
```

`deploy/cron/geoportal-cron` bildet die 13 Aufgaben der Altinstallation
(`install.bash`, Zeile 812–915) vollständig ab und wurde von der nativen
Installation auch eingerichtet — im Container lief davon **nichts**. Folge:
`wms_search_table` und die übrigen Suchindizes wurden nie neu aufgebaut, und
ein frisch registrierter Dienst erschien nie im Katalog.

### Was ergänzt wurde

| Stelle | Änderung |
|---|---|
| `docker/portal/Dockerfile` | Paket `cron` |
| `docker/portal/supervisord.conf` | dritter Prozess `cron` neben apache2 und gunicorn |
| `docker/portal/entrypoint.sh` | legt `/etc/cron.d/geoportal` an und schreibt `/etc/geoportal/geoportal.env` |
| `.env` / `.env.example` | `CRON_ENABLED` (Vorgabe 1) |

Der entscheidende Punkt ist die Umgebungsdatei: **cron-Aufgaben erben die
Umgebung des Containers nicht.** Die Verbindungsdaten werden deshalb nach
`/etc/geoportal/geoportal.env` geschrieben — genau die Datei, die
`run-cron.sh` bei nativer Installation ohnehin liest. Damit laufen beide
Betriebsarten über denselben Weg statt über zwei Sonderfälle.

`CRON_ENABLED=0` schaltet ab — nötig, wenn mehrere Portal-Container an
derselben Datenbank hängen und die Aufgaben nur einmal laufen sollen.

### Auch nativ war eine Lücke

`deploy/bare-metal/install.sh` schrieb `/etc/cron.d/geoportal`, installierte
aber das Paket `cron` nicht und startete den Dienst nicht. Auf einem minimalen
Debian lief damit ebenfalls nichts. Beides ergänzt, dazu eine Prüfung, ob
`/etc/geoportal/geoportal.env` vorhanden ist.

---

## Migration: von einem Weg auf sieben

Bisher deckten die Werkzeuge einen Fall ab — Altrechner nach Neurechner. Der
Auftraggeber braucht die ganze Palette: nativ wie Docker, zusammen wie
getrennt, laufendes System wie neuer Server.

### Der Fächer

| | Ziel | Anwendung + DB | Rechner | Szenario |
|---|---|---|---|---|
| **A** | nativ | zusammen | derselbe, mit Debian-Upgrade | `inplace-single` |
| **B** | nativ | getrennt | dieselben, mit Debian-Upgrade | `inplace-split` |
| **C** | nativ | zusammen | neuer Rechner | `newhost-native` |
| **D** | nativ | getrennt | neue Rechner | `newhost-native-split` |
| **E** | Docker | ein Stack | neuer Rechner | `newhost-docker` |
| **F** | Docker | Portal im Container, DB außerhalb | neuer Rechner | `newhost-docker-extdb` |
| **G** | Docker | zusammen | derselbe Rechner | `inplace-to-docker` |

Zwei neue Skripte, die vorhandenen bleiben die Bausteine:

**`migration/migrate.sh`** — der Einstieg. Kennt die sieben Fälle und ruft die
Bausteine in der richtigen Reihenfolge mit den richtigen Werten auf. Zwei
Betriebsarten: `plan` zeigt die Schritte (Vorgabe), `run` führt aus, was auf
dem aufrufenden Rechner laufen kann. Schritte, die anderswo laufen, werden
gezeigt und ausdrücklich als solche gekennzeichnet — ein Migrationsskript, das
so tut, als könne es einen fremden Rechner anfassen, wäre gefährlich.

**`migration/upgrade-inplace.sh`** — die Aktualisierung auf demselben Rechner,
zweiphasig um das Debian-Upgrade herum:

```
1. prepare   auf dem ALTEN System: Abzug, Dateisicherung, Konfigurationsanalyse
2. Debian anheben (Release für Release, nicht in einem Sprung)
3. finish    auf dem NEUEN System: einspielen, installieren, prüfen
```

Über `--role db` / `--role app` läuft auf getrennten Rechnern jeweils nur der
passende Teil.

### Was dabei zu bedenken war

**Die Reihenfolge in `finish` ist nicht beliebig.** Erst den Abzug einspielen,
dann die Anwendung installieren. `install.sh` lässt am Ende `manage.py migrate`
laufen — das soll auf den wiederhergestellten Bestand treffen und ihn anheben,
nicht auf eine leere Datenbank. Andersherum entstünde ein Mischzustand aus
frisch angelegten Django-Tabellen und eingespielten Altdaten.

**Der alte Datenbank-Cluster bleibt beim Release-Wechsel stehen.** Debian legt
einen neuen daneben, oft auf einem anderen Port. `finish` zeigt deshalb
`pg_lsclusters` an und fragt nach, wenn mehr als einer da ist — sonst landet
der Abzug im falschen Cluster.

**Rollen gehören zum Cluster, nicht zur Datenbank.** `pg_dumpall --roles-only`
sichert sie getrennt mit, sonst fehlt nach dem Einspielen der
Anwendungsnutzer.

**Bei getrennten Rechnern zuerst die Datenbank.** Die Anwendung erwartet sie
beim Start.

**Konfigurationsdateien werden nicht zurückkopiert.** Die Vorlagen haben sich
geändert; eine alte `mapbender.conf` würde die Korrekturen wieder zunichte
machen. Die abweichenden Werte landen als Vorschlag in
`geoportal.env.vorschlag`.

**Die Prüfung vergleicht Zeilenzahlen.** `prepare` schreibt die Zahlen aus
`wms`, `layer`, `wfs`, `mb_user` und weiteren Tabellen mit; `verify` hält das
Ergebnis dagegen. Ein stillschweigend halb eingespielter Abzug fällt damit auf.

`migration/MIGRATION.md` ist um die Entscheidungsmatrix herum neu aufgebaut
und führt zuerst zur Frage „welcher Weg ist meiner?".

---

## Neu: verbesserungsvorschlaege.md

Sammelstelle für alles, was bewusst **nicht** umgesetzt wird, weil es vom
Altverhalten abweichen würde. Je Eintrag: Beobachtung, Ursache, Nachweis, dass
es Altverhalten ist, heutige Abhilfe, Vorschlag, Dringlichkeit.

Zum Start sechs Einträge: Sitzungs-WMC, GetMap mit sehr vielen Layern,
`SHAPEZIP` ohne Auslieferung, doppelt kodierte Umlaute der Altdaten, der
fehlende Hinweis bei leerer Registrierungsstellen-Auswahl, und der
abgeschnittene Bestätigungsdialog.

Der Zweck ist Unterscheidbarkeit: solange feststeht, dass eine Abweichung
schon im Altsystem so war, ist im Betrieb klar, dass sie nicht von der
Migration kommt.

---

## Debian 12 als zweite Zielplattform

Debian 13 ist noch jung. Wer nicht sofort dorthin will, kann jetzt auf Debian
12 gehen — und später weiter, dann als reines Betriebssystem-Upgrade ohne
Änderung an der Anwendung.

| | PHP | PostgreSQL | PostGIS | Python |
|---|---|---|---|---|
| **Debian 13** (Vorgabe) | 8.4 | 17 | 3.5 | 3.13 |
| **Debian 12** | 8.2 | 15 | 3.3 | 3.11 |

**Warum das trägt.** Sämtliche Korrekturen dieser Migration betreffen
Verhalten, das sich mit **PHP 8.0** geändert hat — entfernte PHP-4-Konstruktoren,
Autovivifikation von Objekten, unbekannte Konstanten, verengte Signaturen,
Indexzugriff auf Zeichenketten. Nichts davon ist an 8.3 oder 8.4 gebunden.
Nachgeprüft: im gesamten Baum wird keine Funktion benutzt, die es erst ab 8.3
gibt (`json_validate`, `mb_str_pad`, `array_find`, `#[\Override]` — alle ohne
Treffer). Django 5.2 verlangt Python 3.10 oder neuer; Debian 12 liefert 3.11.

**Was dafür beweglich gemacht wurde.** Die PHP-Fassung stand an 15 Stellen
fest:

| Stelle | vorher | jetzt |
|---|---|---|
| `deploy/bare-metal/install.sh` | `php8.4-*`, `/etc/php/8.4/…` | aus `/etc/os-release` abgeleitet, `--php-version` erzwingt |
| `docker/portal/Dockerfile` | `FROM debian:trixie`, `php8.4-*` | Build-Argumente `DEBIAN_RELEASE`, `PHP_VERSION` |
| `docker-compose.yml` | Mounts nach `/etc/php/8.4/…` | `${PHP_VERSION:-8.4}` |
| `docker-compose.yml` | `postgis/postgis:17-3.5` | `${POSTGIS_IMAGE_TAG:-17-3.5}` |

Der native Installer erkennt die Fassung selbst:

```bash
case "${VERSION_ID:-}" in
    13*) PHP_VERSION=8.4 ;;
    12*) PHP_VERSION=8.2 ;;
    *)   # unbekannt: nehmen, was apt anbietet
esac
```

Für Docker reichen drei Zeilen in der `.env`:

```ini
DEBIAN_RELEASE=bookworm
PHP_VERSION=8.2
POSTGIS_IMAGE_TAG=15-3.3
```

`upgrade-inplace.sh finish` nimmt beide Fassungen an und lehnt Debian 11
ausdrücklich ab (PHP 7.4 trägt die neue Fassung nicht).

---

## Prüfstand nach diesen Änderungen

Das Portal-Image wurde mit dem cron-Paket neu gebaut und der Stack neu
gestartet. Nachgewiesen, dass die Aufgaben nicht nur eingetragen sind, sondern
auch laufen — der Aufruf mit **leerer Umgebung**, genau wie cron ihn macht:

```
$ supervisorctl status
apache2    RUNNING
cron       RUNNING
gunicorn   RUNNING

$ env -i PATH=/usr/bin:/bin:/opt/venv/bin run-cron.sh matview wms
 ok Sicht 'wms' aktualisiert
```

Ohne `/etc/geoportal/geoportal.env` wäre das gescheitert — cron-Aufgaben erben
die Umgebung des Containers nicht.

**Stand: 67/67 funktionale, 96 von 101 Browserprüfungen, 23/23 OWS-Tests,
0 PHP-Fatals.**

Die fünf roten Browserprüfungen sind unverändert die des DWD-Dienstes mit
193 sichtbaren Layern (siehe `verbesserungsvorschlaege.md`, Punkt 2) — dieselbe
Zahl wie vor dem Neubau, also keine Nebenwirkung dieser Änderungen.

---

## Erkenntnisse aus einer Produktivmigration (Debian 11 → 13, nativ, getrennte Server)

Gefunden bei der Migration einer gewachsenen Installation mit Zugang nur über
ein sudo-Konto. Standortspezifisches ist hier bewusst nicht enthalten.

### Fehler mit Wirkung auf jede Installation

| Wo | Fehler | Behebung |
|---|---|---|
| `scripts/lib/common.sh` `wait_for_tcp()` | `exec 3<&- 2>/dev/null` gilt dauerhaft: ab dem Warten auf die Datenbank ging **jede** Fehlerausgabe von `install.sh` nach `/dev/null`, das Skript endete stumm mit rc=1 | Zeile entfernt (fd 3 wird nur in der Subshell geöffnet) |
| `scripts/render-config.sh` | `remaining=$(grep … \| sort \| tr …)` unter `pipefail`: findet `grep` keine Platzhalter mehr (Erfolgsfall), bricht das Skript mit rc=1 ab | `\|\| true` |
| `scripts/render-config.sh` | endete bei bereits gerenderter `mapbender.conf` sofort – `geoportal.conf`, `extents.map`, Kartenclient-Dateien bekamen geänderte Werte nie | nur die `mapbender.conf`-Schritte werden übersprungen |
| `scripts/render-config.sh` | `MB_FORCE_CONFIG=1` (in Doku und Abschlussmeldung empfohlen) erzeugt **alle** conf-Dateien neu und überschreibt Standortwerte | neu `MB_FORCE_MBCONF=1` (nur `mapbender.conf`), Warnung bei `MB_FORCE_CONFIG` |
| `tools/wms_extent/extents.map`, `conf/extents.map(-dist)` | Datenbankverbindung fest `user=USERNAME password=PASSWORD` – Extent-Dienst ohne Datenbank | Platzhalter `%%SQL_*%%`, Ersetzung in `render-config.sh` (perl, sonderzeichenfest), Rechte 640 |
| `docker/portal/apache/geoportal.conf` nativ | `ErrorLog /dev/stderr` / `CustomLog /dev/stdout`: unter systemd startet Apache nicht (AH00015) | `install.sh` setzt nativ `${APACHE_LOG_DIR}` |
| dto. | lokales MediaWiki: `ProxyPass /mediawiki` auf `127.0.0.1` ruft den vHost selbst auf | nativ `ProxyPass /mediawiki !` + `a2enconf mediawiki` |
| dto. | Django-Regel `^/(?!tools|…)` vergleicht keine ganzen Segmente | `(?!(?:…)(?:/|$))`; eigene Routen über `/etc/apache2/geoportal.d/*.conf` |
| `.env.example` | `INITIAL_CATALOG_WMS_URL=…&…` ohne Anführungszeichen – beim Einlesen startet die Shell Hintergrundprozesse | Anführungszeichen |
| `deploy/bare-metal/install.sh` | pip ignoriert den apt-Proxy – „No matching distribution found" | `MB_HTTP_PROXY_*` auch für pip |
| dto. | doppelte Schlüssel in der Umgebungsdatei, letzter gewinnt stillschweigend | Abbruch mit Liste |
| `migration/migrate-database.sh` | **PostgreSQL 17** führt `REFRESH MATERIALIZED VIEW`/`ANALYZE`/`CREATE INDEX` mit Suchpfad `pg_catalog, pg_temp` aus; Mapbender-Funktionen ohne Schemaangabe scheitern, `search_application_view` bleibt leer (auch beim Cron) | allen Funktionen in `mapbender` ohne eigenen Suchpfad `SET search_path = mapbender, public` |
| dto. | Anwendungsrolle wurde ohne Passwort angelegt | `--app-password` / `SQL_PASSWORD` |
| `migration/migrate-application.sh` | `COLLECT_PATHS` übernahm `http/geoportal` samt **PHP-7-Skripten** über die PHP-8-Fassungen (`count()`-TypeError, Autovervollständigung tot) | vorhandene Code-Dateien behalten den neuen Stand, eigene werden gemeldet |
| dto. | SSH/sudo-Fehler verschluckt („Kein mapbender/ gefunden") | Verbindungsprüfung vorab |
| dto. | tar-Exit 1 („Datei geändert") bei laufendem Altsystem als Fehler | Warnung, erst ab 2 Fehler |
| dto. | nativ Ziel `geoportal` statt `GeoPortal.rlp` | Verzeichnis wird erkannt |
| `class_wmc.php::updateUrlsFromDb()` | `$dbStyleArray[$row["…"]][$n]->name = …` – PHP 8 Fatal, **jede Karte mit Layer-Stilen** lieferte `map.php` HTTP 500 | `mb_obj()`; `php84-migrate.py --objects` erkannte Indizes mit eckigen Klammern nicht (Muster erweitert, fand zusätzlich 10 Stellen in `sld_parse.php`) |
| `searcher.py` `search_locations()` | `result.update("keyword", text)` – TypeError bei jeder Eingabe, Ortsvorschläge fehlen (Upstream-Fehler) | `result["keyword"] = text` |
| `atomFeedClient.conf-dist` | Extent-Abfrage fest `http://` – unter HTTPS blockiert (gemischte Inhalte) | schemarelativ `//` |

### Neu

- `migrate-application.sh --src-sudo`, `--without-metadata`; meldet abweichende conf-Dateien; nativer Abschluss (Rechte, collectstatic)
- `migrate-database.sh --src-sudo`, `--without-logs`, `--exclude-data` (Sequenzstände werden gesichert und wiederhergestellt), Fehlertext beim Neuaufbau der Sichten
- `scripts/switch-hostname.sh` – Testbetrieb unter der IP / Produktivname
- `install.sh --site-hook` / `GEOPORTAL_SITE_HOOK` – Standortanpassungen nach dem Ausrollen
- Cron `clearsessions` (django_session wuchs unbegrenzt)
- Django-Migration `useroperations/0003` für die nicht verwalteten Modelle `Layer`/`WfsFeaturetype` (beseitigt die Meldung „models have changes")
- PHP-8-Warnungen bei jeder Suche: `searchMetadata` (`#[AllowDynamicProperties]`), `filter_by_value()`, `mod_getDownloadOptions.php`, `class_wmcToXml.php`
- `MIGRATION.md`: native Wiki-Migration, Stolpersteine, Szenario D mit `--skip-bootstrap`

### Nachtrag: Kartenzusammenstellung speichern (PHP 8)

| Wo | Fehler | Behebung |
|---|---|---|
| `class_wmc.php::insert()` (Z. 1175), `class_wmc.php` (Z. 1008), `mod_wps.php` | `DOMDocument::loadXML()`/`::load()` statisch aufgerufen – PHP 8 Fatal, **Speichern jeder WMC** schlug fehl (`mod_savewmc_server.php`) | `new DOMDocument()` + Instanzaufruf; Rückgabe `false` statt Ausnahme ausgewertet |
| `scripts/php84-find-static-calls.py` | kannte nur Klassen aus dem Bestand, eingebaute (`DOMDocument`, `DOMXPath`, `XSLTProcessor`) fielen durch | Liste eingebauter Instanzmethoden |
| `class_wms.php` (`wms`, erbt an `layer`), `class_wmc.php`, `class_user.php` | massenhaft „Creation of dynamic property“ bei jedem Kartenaufbau/Speichern | `#[\AllowDynamicProperties]` |
| `class_map.php` Z. 610, `class_wmcToXml.php` Z. 71, `mod_savewmc_server.php` Z. 135 | Warnungen (fehlende `wms_srs`, `null` an `setAttribute`, fehlendes `keyword`) | `?? null` / `(string)` |
| `scripts/php84-find-static-calls.py` | übersah kleingeschriebene Klassennamen (`wmc::`, …), Groß-/Kleinschreibung und geerbte Methoden | Muster und Suche erweitert; meldet auch Aufrufe nicht vorhandener Methoden |
| `extensions/phpqrcode/phpqrcode.php` | `QRinput::estimateBitsModeKanji()` statisch aufgerufen, in der zusammengefassten Bibliotheksdatei nicht `static` – Fatal bei QR-Codes im Kanji-Modus | `static` ergänzt (wie in `qrinput.php`) |
| `class_gml_3_factory.php` Z. 428 | Rückgriff auf `Gml_2_Factory::parseMultiPoint()`, das es nicht gibt – „Call to undefined method“ bei leerem MultiPoint (schon unter PHP 7) | nur aufrufen, wenn vorhanden |

### Nachtrag: nackte Bezeichner als Konstanten (PHP 8)

PHP 7 las einen unbekannten Bezeichner als Zeichenkette (mit Warnung), PHP 8
bricht mit `Undefined constant` ab. Ausgelöst durch den OGC-API-Features-Proxy
(`class_administration.php:901`, Protokollierung). Neues Werkzeug
`scripts/php84-find-undefined-constants.php` – der Lauf über den Bestand fand:

| Wo | Fehler | Behebung |
|---|---|---|
| `class_administration.php` (3×) | `array('s',i,i)` | `'i'` |
| `class_group.php::export()` | 64 Array-Schlüssel ohne Anführungszeichen | gequotet |
| `geoportal/mod_readOpenSearchResultsDetail.php` | 390 Array-Schlüssel ohne Anführungszeichen (Metadaten-Detailansicht) | gequotet |
| `javascripts/gui.php`, `group.php`, `user.php` | `__FILE___` (Tippfehler) | `__FILE__` |
| `mod_callMetadata.php`, `mod_callCswMetadata.php` `deleteEntry()` | JavaScript-Syntax `$a.length` / `$a.splice()` | `array_filter` |
| `class_map.php::getBboxFromPoiScale()` | `point[1]` statt `$point[1]` – Breitenkorrektur bei geographischen KBS war wirkungslos | `$point[1]` |
| `class_wmc.php` | `row["availability"]` | `$row[…]` |
| `mod_getSymbolFromRepository.php` | `gettype($key) == integer` | `'integer'` |
| `mod_treefolderClient.php` | `$language[MSG53]` | `'MSG53'` |
| `phpmailer-6.0.2` `isValidHost()` | `FILTER_FLAG_HOST_REQUIRED` gibt es in PHP 8 nicht mehr – **Fatal beim SMTP-Versand** (Registrierung, Passwort vergessen) | Flag entfernt (wie upstream PHPMailer) |
| dompdf `php-svg-lib` `CPdf.php` | `if (DEBUGPNG)` ohne Definition (8×, Fehlerzweig beim PNG in SVG) | `defined("DEBUGPNG") && …` wie in `lib/Cpdf.php` |
| phpqrcode (4 Dateien) | `buf`, `string`, `v` ohne `$` | Variablen |

### Nachtrag: unverträgliche Methodensignaturen (Druck)

| Wo | Fehler | Behebung |
|---|---|---|
| `extensions/fpdf/fpdf_tpl.php`, `mb_fpdi.php` `Image()` | `$x`, `$y` Pflicht, in `FPDF::Image()` optional – PHP 8 Fatal beim Laden der Klasse („must be compatible“), **die gesamte PDF-Erzeugung/der Druck brach ab** | `$x=null, $y=null` |
| neu `scripts/php84-find-incompatible-overrides.php` | prüft alle Überschreibungen nach den PHP-8-Regeln (Pflichtparameter, Anzahl, Referenz, static) | Lauf über den Bestand: nur diese Stelle |
| `extensions/fpdf/fpdi_pdf_parser.php` | `parent::pdf_parser()` – der alte Konstruktor heißt seit der PHP-8-Umstellung `__construct()`, der Aufruf blieb stehen: Fatal beim **Druck mit PDF-Vorlage** | `parent::__construct()` |
| neu `scripts/php84-find-old-constructor-calls.py` | findet solche Aufrufe (Lücke von `php84-fix-old-constructors.py`) | Lauf über den Bestand: nur diese Stelle |
| `install.sh`, `Dockerfile` | `--no-install-recommends` ließ den SVG-Codec von ImageMagick weg – Druck: `ImagickException: no decode delegate for this image format 'SVG'` | `libmagickcore-*-extra` (Name je Debian-Fassung ermittelt) + `librsvg2-common` |
| `print/classes/mbSvgDecorator.php` | Raphael schreibt Deckkraft doppelt (Attribut + `style`); **ImageMagick 7 multipliziert beide** (0,5 × 0,5), mit der Gamma-Maske in `mb_fpdi` wird die gezeichnete Fläche im PDF praktisch unsichtbar | gleichnamige Attribute entfernen, wenn der Wert im `style` steht |
| `extensions/fpdf/mb_fpdi.php` | Warnungen (`fwPt`, float→int) | ohne Verhaltensänderung beseitigt |
