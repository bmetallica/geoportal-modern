<?php
/**
 * Basisklasse fuer die Singletons von Mapbender.
 *
 * Drei Aenderungen gegenueber dem Ausgangsstand:
 *
 * 1) SIGNATUR (zwingend fuer PHP 8)
 *    Die Methode hiess singleton($classname) — mit Pflichtparameter. Die
 *    Unterklassen (Mapbender, Mapbender_session) ueberschreiben sie als
 *    singleton() ohne Parameter. PHP 5 und 7 haben das nur bemaengelt, PHP 8
 *    bricht mit einem fatalen Fehler ab:
 *      "Declaration of Mapbender_session::singleton() must be compatible
 *       with Singleton::singleton($classname)"
 *    Der Parameter ist deshalb optional. Die Aufrufe in den Unterklassen
 *    (parent::singleton(__CLASS__)) bleiben unveraendert.
 *
 * 2) INSTANZ JE KLASSE
 *    $instance war eine einzelne Eigenschaft der Basisklasse. Da sowohl
 *    Mapbender als auch Mapbender_session davon erben, teilten sich beide EINE
 *    Instanz: wer zuerst singleton() aufrief, bestimmte den Typ des
 *    zurueckgegebenen Objekts fuer alle weiteren Aufrufe.
 *
 *    Ausgeloest wurde das nie, weil Mapbender::singleton() im gesamten Bestand
 *    nirgends aufgerufen wird — benutzt wird nur Mapbender::session(), und das
 *    fuehrt direkt zu Mapbender_session::singleton(). Der Fehler lag also
 *    latent vor. Die Instanzen werden jetzt je Klasse gehalten; am
 *    tatsaechlichen Verhalten aendert das nichts.
 *
 * 3) KONSTRUKTOR
 *    Der Konstruktor gab "I am constructed" aus — Rest einer Vorlage. Bei
 *    einer Klasse, die von 185 Dateien benutzt wird und deren Ausgaben oft
 *    XML, JSON oder Bilder sind, wuerde diese Zeile die Antwort zerstoeren.
 *    Sie stand bisher nur deshalb nicht im Weg, weil beide Unterklassen einen
 *    eigenen Konstruktor mitbringen. Ausgabe entfernt, Sichtbarkeit von
 *    private auf protected gesetzt (private waere fuer Unterklassen ohnehin
 *    nicht aufrufbar).
 */
class Singleton
{
    /** @var array<string,object> Instanz je Klassenname */
    private static $instances = array();

    /**
     * Verhindert das direkte Erzeugen von aussen. Die Unterklassen definieren
     * einen eigenen, geschuetzten Konstruktor.
     */
    protected function __construct()
    {
    }

    /**
     * Liefert die Instanz der angegebenen Klasse.
     *
     * @param string|null $classname Klassenname; ohne Angabe die aufgerufene Klasse
     * @return object
     */
    public static function singleton($classname = null)
    {
        if ($classname === null) {
            $classname = static::class;
        }
        if (!isset(self::$instances[$classname])) {
            self::$instances[$classname] = new $classname();
        }
        return self::$instances[$classname];
    }
}
