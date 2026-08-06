# Verbesserungsvorschläge

Sammelstelle für Dinge, die **bewusst nicht** umgesetzt wurden.

Leitlinie der Migration ist: *sich verhalten wie das Altsystem.* Ein Fehler,
der durch PHP 8 oder Debian 13 entstanden ist, wird behoben. Ein Verhalten,
das im Altsystem genauso war, bleibt — auch wenn es unglücklich ist. Sonst
wäre nicht mehr unterscheidbar, ob eine Abweichung im Betrieb von der
Migration kommt oder schon immer da war.

Was hier steht, ist also **kein Fehler der Migration**, sondern etwas, das man
sich später vornehmen kann.

Aufbau je Eintrag: was beobachtet wurde, warum es so ist, was es kosten würde,
und wie dringend es ist.

---

## 1. Neue Dienste erscheinen nicht in einer laufenden Sitzung

**Beobachtet.** Ein Betreiber hat das Portal offen, registriert einen WMS und
findet ihn im Ebenenbaum nicht — auch nach Neuladen nicht. Erst eine frische
Sitzung zeigt ihn.

Nachgewiesen mit drei Sitzungen in einem Lauf:

```
A) Baum VOR der Registrierung:   DWD | Strassennetz | TopPlusOpen
B) in anderer Sitzung registriert: wms_id 945
A) Baum NACH der Registrierung:  DWD | Strassennetz | TopPlusOpen   (unverändert)
C) frische Sitzung:              DWD | Strassennetz | TopPlusOpen | TopPlusOpen
```

**Warum.** Mapbender legt beim ersten Öffnen einer Oberfläche eine
Sitzungs-WMC an und stellt bei jedem weiteren Aufruf genau diese wieder her
(`initWmcObj.php`, Zweig `loadFromSession`). Was danach in der Datenbank
dazukommt, ist darin nicht enthalten.

**Altverhalten?** Ja, unverändert. `mb_sessionWmc.js` und
`mod_sessionWmc_server.php` sind Byte für Byte das Original; die Unterschiede
in `initWmcObj.php` sind ausschließlich PHP-8-Anpassungen. Auch der Schalter
`loadFromSession = 1` steht so in den Ausgangsdaten
(`resources/db/gui_Geoportal-RLP.sql`).

**Abhilfe heute.** Der Knopf „Kartenansicht zurücksetzen" (`deleteSessionWmc`)
in der Oberfläche, oder neu anmelden.

**Vorschlag.** Beim Wiederherstellen der Sitzungs-WMC abgleichen, welche
Dienste inzwischen in `gui_wms` stehen, und fehlende ergänzen — ohne die vom
Nutzer gesetzte Sichtbarkeit und Reihenfolge zu verlieren. Das ist ein
Eingriff in die Kartenmaschine und will gründlich geprüft sein.

**Dringlichkeit:** mittel. Betrifft jeden, der Dienste registriert, kostet
aber nur einen Klick.

---

## 2. Ein Dienst mit sehr vielen Layern zeichnet nicht

**Beobachtet.** Ein WMS des DWD mit 193 Layern erscheint im Ebenenbaum, die
Karte bleibt aber leer. Der Browser meldet `ERR_BLOCKED_BY_ORB`.

**Warum.** Mapbender schaltet bei der Registrierung alle Layer sichtbar und
fasst Layer mit gleicher GetMap-Adresse zu **einer** Anfrage zusammen. Daraus
werden 176 Layer in einer Adresse mit 9.123 Zeichen. Gemessen gegen
`maps.dwd.de`:

| Layer | Adresslänge | Antwort |
|---|---|---|
| 3 | 455 | 200, `image/png` |
| 40 | 2.937 | `ServiceException: Rendering process failed` |
| 120 | 7.170 | 400 Bad Request |
| 176 | 9.829 | 400 Bad Request |

Zwei Grenzen übereinander: die zulässige Adresslänge des Webservers vor dem
GeoServer (üblich 8190 Byte) und der GeoServer selbst.

**Altverhalten?** Ja. Im Originalbaum gibt es keinerlei Behandlung der
Adresslänge — kein `maxUrlLength`, keine Aufteilung, keine Begrenzung der
Layerzahl. `map_obj.js`, `map.js` und `mb_map.js` sind unverändert; die einzige
Abweichung in `wms.js` ist eine eigene Korrektur (Platzhalter-Layer ohne
`<Name>` aus `LAYERS` heraushalten).

**Abhilfe heute.** Im Ebenenbaum nur die benötigten Layer sichtbar lassen,
oder dauerhaft über *WMS Anwendungseinstellungen* in der
Verwaltungsoberfläche.

**Vorschlag.** Zwei Stufen, unabhängig voneinander machbar:

1. **Sofort spürbar, kleiner Eingriff:** bei der Registrierung nicht alle
   Layer sichtbar schalten, sondern ab einer Schwelle (etwa 20) nur die
   Wurzelebene. Betrifft nur `class_wms.php` beim Anlegen.
2. **Der eigentliche Punkt:** die Layerliste auf mehrere GetMap-Anfragen
   aufteilen, wenn die Adresse zu lang wird, und die Bilder übereinanderlegen.
   Das ist ein Eingriff in die Kartenmaschine.

**Dringlichkeit:** niedrig, solange keine Dienste mit dreistelliger Layerzahl
registriert werden — dann aber sofort sichtbar.

---

## 3. `SHAPEZIP` wird angeboten, aber nicht ausgeliefert

**Beobachtet.** Die REST-Schnittstelle (`mod_linkedDataProxy.php`,
`spatial-objects`) nennt `SHAPEZIP` in der Liste der erlaubten
Ausgabeformate. Wer es anfragt, bekommt die HTML-Seite.

**Warum.** Der Codeblock, der das Format ausliefern würde, ist im
Originalquelltext auskommentiert:

```php
/*
 * header("Content-Type: ".$outputFormat);
 * echo $wfs->getFeatureById($collection, $outputFormat, $item, "2.0.0", "EPSG:4326");
 * die();
 */
```

**Altverhalten?** Ja — die Auskommentierung stammt aus dem Original.

**Werkzeuge sind vorhanden.** GDAL 3.10.3 mit `ogr2ogr` ist im Container,
`class_ogr.php` kann `transform()` und kennt Shapefiles bereits. Es fehlt nur
die Verdrahtung.

**Vorschlag.** Die Ausgabeformate an die Schnittstelle anschließen: GeoJSON
liegt bereits vor, `SHAPEZIP` und `text/csv` über `class_ogr.php` erzeugen.
Das ist eine **neue Funktion**, keine Reparatur — deshalb hier und nicht im
Fehlerbericht.

**Dringlichkeit:** niedrig, aber der Aufwand ist überschaubar, weil die Teile
alle da sind.

---

## 4. Zeichensatz: doppelt kodierte Umlaute in den Altdaten

**Beobachtet.** Im Metadaten-Editor steht „Stationen L-StraÃen" statt
„Stationen L-Straßen".

**Warum.** Nachgemessen an den Rohbytes: der liefernde Dienst gibt `ß` als
`c3 83 c2 9f` aus — also UTF-8, anschließend nochmals als Latin-1 gelesen und
erneut nach UTF-8 kodiert — und deklariert dabei `charset=UTF-8`. Mapbender
speichert unverändert, was es bekommt.

**Altverhalten?** Ja. Der Fehler liegt beim Anbieter des Dienstes.

**Vorschlag.** Beim Einlesen der Capabilities eine Erkennung für doppelt
kodierte Zeichen einbauen (`mb_detect_encoding` reicht dafür nicht, es braucht
eine gezielte Prüfung auf die typischen Bytefolgen). **Vorsicht:** bei
Diensten mit korrekter Kodierung würde eine zu eifrige Korrektur Schaden
anrichten. Nur mit Abschaltmöglichkeit je Dienst umsetzen.

**Dringlichkeit:** niedrig, kosmetisch.

---

## 5. Ein Dienst ohne Registrierungsstelle bleibt unsichtbar

**Beobachtet.** Ein als `root` registrierter Dienst erscheint nie im Katalog.
Im Metadaten-Editor bleibt die Auswahl „Registrierungsstelle" für `root` leer.

**Warum.** Der Katalog listet Dienste von *Registrierungsstellen*. Die
Auswahlliste zeigt nur Gruppen, in denen der angemeldete Nutzer
Veröffentlichungsrecht hat (`mb_user_mb_group_type` 2 oder 3). `root` ist der
technische Superadministrator und bewusst in keiner solchen Gruppe.

**Altverhalten?** Ja, so gebaut.

**Vorschlag.** Kein Eingriff in die Rechtelogik — die ist beabsichtigt. Wohl
aber ein **Hinweis in der Oberfläche**: wenn die Auswahl leer ist, erklären,
warum, und auf einen Nutzer mit Veröffentlichungsrecht verweisen. Heute steht
dort nur `...`, und der Betreiber sucht den Fehler bei sich.

**Dringlichkeit:** mittel — das hat in diesem Projekt schon zweimal Zeit
gekostet.

---

## 6. Kosmetik: Dialog „Bestätigung" rechts abgeschnitten

Bei Diensten mit Nutzungsbedingungen läuft der Text über den rechten Rand. Der
Text entsteht in `initWmcObj.php` (`$resultObj["wmcTou"]["message"]`); die
Breite wird dort nicht gesetzt, sondern in dem JavaScript, das `wmcTou`
anzeigt — diese Stelle ist noch nicht gefunden. Der Dialog ist mit der Maus
vergrößerbar und funktionsfähig.

**Dringlichkeit:** sehr niedrig.
