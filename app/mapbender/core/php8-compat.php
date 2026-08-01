<?php
/**
 * Kompatibilitaetsschicht: PHP 7.4 -> PHP 8.4
 * =============================================================================
 *
 * Mapbender 2.8 stammt aus der PHP-4/5-Zeit. Eine Reihe von Funktionen, die der
 * Code durchgaengig benutzt, hat PHP inzwischen entfernt. Diese Datei stellt sie
 * mit dem urspruenglichen Verhalten wieder her.
 *
 * WARUM NACHBAUEN STATT UMSCHREIBEN
 * ---------------------------------
 * Betroffen sind rund 230 Aufrufstellen in 90 Dateien, vor allem split() (171)
 * und each() (52). Jede Aufrufstelle einzeln umzuschreiben hiesse, 230 Mal die
 * Semantik einer POSIX-Regex nach PCRE zu uebersetzen oder eine while/each-
 * Schleife in ein foreach umzubauen — jedes Mal mit der Moeglichkeit, eine
 * Verhaltensaenderung einzuschleusen, die erst im Betrieb auffaellt.
 *
 * Diese Datei ist stattdessen EINE Stelle, die genau das alte Verhalten
 * nachbildet und ueberpruefbar ist. Die Fachlogik bleibt damit unangetastet.
 *
 * WIE SIE GELADEN WIRD
 * --------------------
 * Ueber "auto_prepend_file" in der PHP-Konfiguration. Damit gilt sie fuer jeden
 * Aufruf — Weboberflaeche, Cronjobs und die Kommandozeilenwerkzeuge unter
 * tools/ — ohne dass 1.122 Dateien einen zusaetzlichen include brauchen.
 *
 * WIE MAN SIE WIEDER LOSWIRD
 * --------------------------
 * scripts/php84-scan.py zeigt die verbliebenen Aufrufstellen. Sobald eine
 * Kategorie auf null steht, kann der zugehoerige Block hier entfallen.
 */


/**
 * Server-Variablen fuer den Kommandozeilenbetrieb.
 *
 * conf/mapbender.conf baut LOGIN, MAPBENDER_PATH und weitere Konstanten aus
 * $_SERVER['HTTP_HOST']. Auf der Kommandozeile gibt es diese Eintraege nicht.
 * Bis PHP 7 war der Zugriff darauf eine Notiz und ergab eine leere Zeichenkette;
 * seit PHP 8 eine Warnung — die erzeugten URLs sind in beiden Faellen unbrauchbar.
 *
 * Betroffen sind alle Werkzeuge unter tools/ und damit saemtliche Cronjobs
 * (Capabilities-Ueberwachung, Metadatenerzeugung, Registrierung von Diensten
 * ueber registerOwsCli.php).
 *
 * Die Werte kommen aus der Umgebung, damit Kommandozeilen- und Weblauf
 * dieselben Adressen erzeugen.
 */
if (PHP_SAPI === 'cli') {
    if (!isset($_SERVER['HTTP_HOST'])) {
        $_SERVER['HTTP_HOST'] = getenv('GEOPORTAL_HOSTNAME') ?: 'localhost';
    }
    if (!isset($_SERVER['REMOTE_ADDR'])) {
        $_SERVER['REMOTE_ADDR'] = '127.0.0.1';
    }
    if (!isset($_SERVER['SERVER_NAME'])) {
        $_SERVER['SERVER_NAME'] = $_SERVER['HTTP_HOST'];
    }
    if (!isset($_SERVER['REQUEST_URI'])) {
        $_SERVER['REQUEST_URI'] = '/';
    }
    if (!isset($_SERVER['HTTP_USER_AGENT'])) {
        $_SERVER['HTTP_USER_AGENT'] = 'Mapbender-CLI';
    }
    if (!isset($_SERVER['REQUEST_SCHEME'])) {
        $scheme = getenv('HTTP_OR_SSL') ?: 'http://';
        $_SERVER['REQUEST_SCHEME'] = rtrim($scheme, ':/');
    }
}


/**
 * each() — in PHP 8.0 entfernt.
 *
 * Gibt das aktuelle Schluessel/Wert-Paar zurueck und ruecht den internen
 * Array-Zeiger vor; am Ende false. Der Rueckgabewert enthaelt die Angaben
 * doppelt (numerisch und benannt), genau wie das Original — der Alt-Code
 * nutzt beide Formen, z.B. list($k, $v) = each($a) und $e['value'].
 *
 * Aufrufmuster im Bestand:
 *   while (list($key, $val) = each($array)) { ... }
 */
if (!function_exists('each')) {
    function each(&$array)
    {
        $key = key($array);
        if ($key === null) {
            return false;
        }
        $value = current($array);
        next($array);
        return array(
            0       => $key,
            'key'   => $key,
            1       => $value,
            'value' => $value,
        );
    }
}


/**
 * split() / spliti() — in PHP 7.0 entfernt.
 *
 * Zerlegte eine Zeichenkette anhand einer POSIX-Regex (ERE). Der Nachbau
 * uebersetzt nach PCRE. Fuer die im Bestand vorkommenden Muster — meist
 * einfache Trennzeichen wie "," "\|" "[.]" "[[:space:]]" — ist die Uebersetzung
 * verlustfrei; ERE und PCRE unterscheiden sich nur bei Konstrukten, die hier
 * nicht auftreten (etwa Rueckwaertsreferenzen mit abweichender Bedeutung).
 *
 * Achtung: -1 als Vorgabe fuer $limit entspricht "kein Limit", so wie bei
 * preg_split. split() selbst benutzte 0 mit derselben Bedeutung; beide Werte
 * werden hier gleich behandelt.
 */
if (!function_exists('mb_php8_ere_to_pcre')) {
    function mb_php8_ere_to_pcre($pattern)
    {
        // Trennzeichen maskieren, damit das Muster nicht vorzeitig endet.
        return '/' . str_replace('/', '\/', $pattern) . '/';
    }
}

if (!function_exists('split')) {
    function split($pattern, $subject, $limit = -1)
    {
        if ($limit === 0) {
            $limit = -1;
        }
        $result = @preg_split(mb_php8_ere_to_pcre($pattern), (string) $subject, $limit);
        return $result === false ? array((string) $subject) : $result;
    }
}

if (!function_exists('spliti')) {
    function spliti($pattern, $subject, $limit = -1)
    {
        if ($limit === 0) {
            $limit = -1;
        }
        $result = @preg_split(mb_php8_ere_to_pcre($pattern) . 'i', (string) $subject, $limit);
        return $result === false ? array((string) $subject) : $result;
    }
}


/**
 * ereg-Familie — in PHP 7.0 entfernt.
 *
 * Im aktiven Bestand nur noch eine Stelle (extensions/fpdf/mb_fpdi.php),
 * der Vollstaendigkeit halber sind alle vier Varianten abgedeckt.
 */
if (!function_exists('ereg')) {
    function ereg($pattern, $subject, &$matches = null)
    {
        return @preg_match(mb_php8_ere_to_pcre($pattern), (string) $subject, $matches);
    }
}
if (!function_exists('eregi')) {
    function eregi($pattern, $subject, &$matches = null)
    {
        return @preg_match(mb_php8_ere_to_pcre($pattern) . 'i', (string) $subject, $matches);
    }
}
if (!function_exists('ereg_replace')) {
    function ereg_replace($pattern, $replacement, $subject)
    {
        return @preg_replace(mb_php8_ere_to_pcre($pattern), $replacement, (string) $subject);
    }
}
if (!function_exists('eregi_replace')) {
    function eregi_replace($pattern, $replacement, $subject)
    {
        return @preg_replace(mb_php8_ere_to_pcre($pattern) . 'i', $replacement, (string) $subject);
    }
}


/**
 * get_magic_quotes_gpc() / get_magic_quotes_runtime() — in PHP 8.0 entfernt.
 *
 * Magic Quotes gibt es seit PHP 5.4 nicht mehr; die Funktionen lieferten
 * seitdem konstant false. Der Alt-Code fragt sie an sieben Stellen ab, um zu
 * entscheiden, ob er stripslashes() anwenden muss. Mit false bleibt dieser
 * Zweig aus — das ist das korrekte Verhalten.
 */
if (!function_exists('get_magic_quotes_gpc')) {
    function get_magic_quotes_gpc()
    {
        return false;
    }
}
if (!function_exists('get_magic_quotes_runtime')) {
    function get_magic_quotes_runtime()
    {
        return false;
    }
}


/**
 * create_function() — in PHP 8.0 entfernt.
 *
 * Wird im Bestand ausschliesslich fuer Vergleichsfunktionen von usort()
 * benutzt (mb_metadata_server.php und Nachbarn). Der Nachbau erzeugt daraus
 * eine anonyme Funktion.
 *
 * eval() ist hier vertretbar, weil ausschliesslich fest im Quelltext stehende
 * Zeichenketten uebergeben werden — es fliessen keine Eingaben von aussen ein.
 * Die sieben Aufrufstellen sind in aenderungen.md aufgefuehrt und koennen
 * einzeln durch Closures ersetzt werden.
 */
if (!function_exists('create_function')) {
    function create_function($args, $code)
    {
        $fn = @eval('return function(' . $args . ') {' . $code . '};');
        if (!$fn instanceof Closure) {
            trigger_error('create_function: Ersatzfunktion konnte nicht erzeugt werden', E_USER_WARNING);
            return null;
        }
        return $fn;
    }
}


/**
 * Memcache — die alte PECL-Erweiterung "memcache" (ohne d) gibt es fuer PHP 8
 * nicht mehr.
 *
 * Der Bestand fragt sie an acht Stellen ab, immer im Zweig
 * "case 'memcache':" einer Fallunterscheidung ueber session.save_handler
 * (class_Mapbender_session.php, class_administration.php,
 * tools/mod_sessionController.php). Solange der Handler auf "files" oder
 * "memcached" steht — und das ist ab jetzt die Vorgabe — wird dieser Zweig nie
 * betreten.
 *
 * Falls doch jemand session.save_handler=memcache einstellt, waere ohne diese
 * Klasse ein fataler Fehler die Folge, und zwar mitten im Sessionzugriff. Der
 * Platzhalter macht daraus eine verstaendliche Meldung im Fehlerprotokoll.
 * Nachfolger ist die Erweiterung php8.4-memcached (session.save_handler=memcached).
 */
if (!class_exists('Memcache', false)) {
    class Memcache
    {
        private function unsupported($method)
        {
            trigger_error(
                'Memcache::' . $method . '() aufgerufen, aber die PHP-Erweiterung '
                . '"memcache" existiert unter PHP 8 nicht mehr. Bitte '
                . 'session.save_handler auf "files" oder "memcached" stellen.',
                E_USER_WARNING
            );
            return false;
        }

        public function connect($host = null, $port = null)  { return $this->unsupported('connect'); }
        public function pconnect($host = null, $port = null) { return $this->unsupported('pconnect'); }
        public function get($key)                            { return $this->unsupported('get'); }
        public function set($key, $value = null, $flag = 0, $expire = 0)     { return $this->unsupported('set'); }
        public function add($key, $value = null, $flag = 0, $expire = 0)     { return $this->unsupported('add'); }
        public function replace($key, $value = null, $flag = 0, $expire = 0) { return $this->unsupported('replace'); }
        public function delete($key, $timeout = 0)           { return $this->unsupported('delete'); }
        public function close()                              { return true; }
    }
}


/**
 * mb_count() — count() mit dem Verhalten von PHP 7.
 *
 * count() akzeptiert seit PHP 8.0 nur noch Arrays und Countable-Objekte und
 * wirft sonst einen TypeError. Bis PHP 7 galt (mit Warnung):
 *
 *     count(null)       === 0     "nichts vorhanden"
 *     count("Text")     === 1     "ein Element"
 *     count(false)      === 1
 *
 * Der Alt-Code verlaesst sich an mehreren Stellen genau darauf, etwa um zu
 * pruefen, ob eine Objekteigenschaft schon befuellt wurde. Diese Funktion
 * bildet das Verhalten nach, ohne die Anfrage abzubrechen.
 *
 * Bewusst NICHT als Ersatz fuer jedes count() im Bestand gedacht — nur dort
 * einzusetzen, wo der uebergebene Wert nachweislich auch null sein kann.
 * Jede Verwendung ist in aenderungen.md aufgefuehrt.
 *
 * @param  mixed $value
 * @return int
 */
if (!function_exists('mb_count')) {
    function mb_count($value)
    {
        if (is_array($value) || $value instanceof Countable) {
            return count($value);
        }
        return $value === null ? 0 : 1;
    }
}


/**
 * mb_obj() — stellt sicher, dass an einer Stelle ein Objekt steht.
 *
 * Hintergrund: Der Bestand baut seine JSON-Antworten so auf
 *
 *     $queryJSON->searchFilter->classes[$i]->title = "...";
 *
 * ohne classes[$i] vorher anzulegen. Bis PHP 7 erzeugte PHP dabei
 * stillschweigend ein stdClass. Seit PHP 8.0 ist das ein Fehler:
 * "Attempt to assign property \"title\" on null".
 *
 * Wichtig: Betroffen ist nur der Schritt vom **Array-Element** zum Objekt.
 * Eine noch nicht vorhandene Objekteigenschaft ($obj->neu->x = 1) legt PHP
 * weiterhin selbst an. Deshalb greift der Umbau ausschliesslich bei Ausdruecken,
 * die auf einen Array-Zugriff enden.
 *
 * Der Parameter wird als Referenz uebergeben, damit ein neu erzeugtes Objekt
 * beim Aufrufer ankommt. Der Ausdruck oben wird zu:
 *
 *     mb_obj($queryJSON->searchFilter->classes[$i])->title = "...";
 *
 * Betroffen sind 661 Stellen in 20 Dateien, im Wesentlichen die Metadaten-,
 * Katalog- und Suchausgabe. Siehe scripts/php84-migrate.py (--objects).
 *
 * @param  mixed $slot Stelle, an der ein Objekt stehen soll (per Referenz)
 * @return object
 */
if (!function_exists('mb_obj')) {
    function mb_obj(&$slot)
    {
        if (!is_object($slot)) {
            $slot = new stdClass();
        }
        return $slot;
    }
}


/**
 * money_format() — in PHP 8.0 entfernt. Im aktiven Bestand nicht benutzt,
 * hier nur als Absicherung fuer eigene Erweiterungen.
 */
if (!function_exists('money_format')) {
    function money_format($format, $number)
    {
        return number_format((float) $number, 2, ',', '.');
    }
}
