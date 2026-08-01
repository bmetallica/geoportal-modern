<?php
/**
 * manages the session-handling and the access to session-variables 
 * @class
 */
 
 require_once(dirname(__FILE__)."/../http/classes/class_mb_exception.php");
 require_once(dirname(__FILE__)."/../http/classes/class_mb_warning.php");
 require_once(dirname(__FILE__)."/../http/classes/class_mb_notice.php");
 require_once(dirname(__FILE__)."/class_Singleton.php");

 class Mapbender_session extends Singleton{
 	
 	private $id ;

 	/**
	 * Wurde der Session-Cookie in dieser Anfrage bereits gesetzt?
	 * Siehe start() — verhindert Dutzende identischer Set-Cookie-Header.
	 * @var bool
	 */
 	private static $cookieAlreadySent = false;
 	
 	/**
	 * @constructor
	 */
 	protected function __construct() {
 		$id = false;
 		new mb_notice("session.mapbender_session.instantiated ... ");
 	}

 	// Der optionale Parameter muss hier wiederholt werden: PHP 8 verlangt,
    // dass eine ueberschreibende Methode mindestens so viele Parameter
    // annimmt wie die Basisklasse (siehe class_Singleton.php).
    public static function singleton($classname = null)
    {
        return parent::singleton(__CLASS__);
    }
 	
 	/**
	 * sets the value of the session-variable  
	 * @param String name the name of the session-variable
	 * @param Mixed value the new value of the session-variable
	 */
 	public function set($name, $value){
 		$this->start();
 		$_SESSION[$name] = $value;
 		// Sessionwerte sind teilweise Arrays (z.B. WMS, mb_user_guis). Sie
 		// direkt in die Meldung zu haengen, ergab unter PHP 8 die Warnung
 		// "Array to string conversion" und den nutzlosen Text "Array".
 		new mb_notice("session.setSessionVariable.set: " . $name ." = ". self::describe($value));
 		session_write_close();
 	}

 	/**
	 * Stellt einen Sessionwert fuer Protokollmeldungen lesbar dar.
	 * @param Mixed value
	 * @return String
	 */
 	private static function describe($value) {
 		if (is_array($value)) {
 			return "array(" . mb_count($value) . ")";
 		}
 		if (is_object($value)) {
 			return "object(" . get_class($value) . ")";
 		}
 		if (is_bool($value)) {
 			return $value ? "true" : "false";
 		}
 		if ($value === null) {
 			return "null";
 		}
 		return (string) $value;
 	}
 	
	/**
	 * Unsets a session variable
	 * @param String name name of the session variable
	 */
	public function delete ($name) {
 		$this->start();
 		unset($_SESSION[$name]);
 		new mb_notice("session.setSessionVariable.unset: " . $name);
 		session_write_close(); 
	}
	
 	/* pushs the array of the session-variable  
	 * @param String name the name of the session-variable
	 * @param Mixed value the new value of the session-variable
	 */
 	public function push($name, $value){
 		//not implemented yet
 		// todo
 	}
 	
 	/**
	 * returns the value of the session-variable  
	 * @param String name the name of the session-variable
	 */
 	public function get($name){
 		$this->start();
 		if(isset($_SESSION[$name])){
			$sessionValue = $_SESSION[$name];
 		}
 		else{
 			new mb_warning("the sessionVariable: ".$name." is read but it's not set!'");
			$sessionValue = false;
 		}
 		session_write_close();
		return $sessionValue;
 	}
 	
 	/**
	 * checks if a session variable is set
	 * @param String name the name of the session variable
	 */
 	public function exists ($name){
 		$this->start();
 		if(isset($_SESSION[$name])){
			$sessionExists = true;
 		}
 		else{
 			new mb_notice("exists(): The session variable: ".$name." is not set!'");
			$sessionExists = false;
 		}
 		session_write_close();
		return $sessionExists;
 	}
 	
 	/**
	 * sets a new session-id   
	 * @param String id the new id of the session
	 */
 	public function setId($id){
		$this->id = $id;
		
	}
	
	/**
	 * starts the new session   
	 */
	private function start(){
		if(session_id() == ''){
			new mb_notice("session.sessionStart.noActiveId");
		}
		// Eine bereits laufende Session muss geschlossen werden, bevor die ID
		// gewechselt werden darf — sonst ignoriert PHP den Wechsel stillschweigend.
		if($this->id && session_id() !== $this->id){
			if(session_status() === PHP_SESSION_ACTIVE){
				session_write_close();
			}
			session_id($this->id);
			new mb_notice("session.sessionStart.changeId to: ". $this->id);
		}
		// core/globalSettings.php startet die Session bereits beim Einbinden.
		// Ein zweiter session_start() war unter PHP 7 eine Notiz und ist unter
		// PHP 8 eine Warnung; die Session wird dabei ohnehin nicht neu geoeffnet.
		// Da set()/get() nach jedem Zugriff session_write_close() aufrufen, ist
		// beim naechsten Zugriff wieder keine Session aktiv und start() oeffnet
		// sie erneut — dieses Wechselspiel bleibt unveraendert.
		if(session_status() === PHP_SESSION_ACTIVE){
			self::$cookieAlreadySent = true;
		}
		else {
			// Jeder session_start() haengt einen Set-Cookie-Header an die
			// Antwort. Beim Aufbau einer Oberflaeche wird die Session einige
			// Dutzend Mal geschlossen und wieder geoeffnet — gemessen wurden
			// 88 identische Set-Cookie-Header in einer einzigen Antwort.
			// Browser verkraften das, striktere Clients und manche Proxies
			// brechen bei mehr als 100 Headern ab.
			//
			// Der Cookie muss nur einmal je Antwort gesetzt werden; alle
			// weiteren Oeffnungen betreffen dieselbe, dem Client bereits
			// bekannte Session-ID.
			if(self::$cookieAlreadySent){
				// ini_set wirkt nur fuer die laufende Anfrage und laesst sich
				// nicht zurueckstellen, solange die Session offen ist. Ein
				// Zuruecksetzen ist auch nicht noetig: ist der Cookie einmal
				// gesendet, wird er in dieser Antwort nicht mehr gebraucht.
				ini_set('session.use_cookies', '0');
			}
			session_start();
			self::$cookieAlreadySent = true;
		}
		new mb_notice("session.sessionStart.id: ". session_id());
	}
	
	/*
	 * test if session file or object on server exists
	 */
	public function storageExists($id) {
		switch (ini_get('session.save_handler')) {
			case "memcache":
				// Die PECL-Erweiterung "memcache" (ohne d) gibt es fuer PHP 8
				// nicht mehr. Wer memcached-Sessions braucht, stellt
				// session.save_handler auf "memcached" um; die dortige
				// Erweiterung php8.4-memcached ist verfuegbar.
				new mb_exception("session.storageExists: session.save_handler=memcache "
					. "wird unter PHP 8 nicht mehr unterstuetzt. Bitte 'files' oder "
					. "'memcached' verwenden.");
				return false;
			break;
			case "memcached":
				$memcached_obj = new Memcached;
				if (defined("MEMCACHED_IP") && MEMCACHED_IP != "" && defined("MEMCACHED_PORT") && MEMCACHED_PORT != "") {
					$memcached_obj->addServer(MEMCACHED_IP, MEMCACHED_PORT);
				} else {
					//use standard options
					$memcached_obj->addServer('localhost', 11211);
				}
				new mb_notice("sessions stored via memcacheD");
				$prefix = ini_get('memcached.sess_prefix');
				if (empty($prefix) || $prefix =='') {
					$prefix = "memc.sess.key.";
				}
				$session = $memcached_obj->get($prefix.$id);
				//$memcached_obj->close();
				if ($session !== false){
					return true;
				} else {
					return false;
				}
			break;
			case "files":
				//check if file exists
				if(file_exists(ini_get('session.save_path')."/sess_".$id)) {
					return true;
				} else {
					return false;
				}
			break;
		}
	}	

	/*
	 * destroy session file or object on server
	 */
	public function storageDestroy($id) {
		switch (ini_get('session.save_handler')) {
			case "memcache":
				// siehe storageExists(): unter PHP 8 nicht mehr verfuegbar
				new mb_exception("session.storageDestroy: session.save_handler=memcache "
					. "wird unter PHP 8 nicht mehr unterstuetzt.");
				return false;
			break;
			case "memcached":
				$memcached_obj = new Memcached;
				if (defined("MEMCACHED_IP") && MEMCACHED_IP != "" && defined("MEMCACHED_PORT") && MEMCACHED_PORT != "") {
					$memcached_obj->addServer(MEMCACHED_IP, MEMCACHED_PORT);
				} else {
					//use standard options
					$memcached_obj->addServer('localhost', 11211);
				}
				new mb_notice("sessions stored via memcacheD");
				$prefix = ini_get('memcached.sess_prefix');
				if (empty($prefix) || $prefix =='') {
					$prefix = "memc.sess.key.";
				}
				$session = $memcached_obj->get($prefix.$id);
				if ($session !== false){
					$memcached_obj->delete($prefix.$id);
					//$memcached_obj->close();
					return true;
				} else {
					//$memcached_obj->close();
					return false;
				}
			break;
			case "files":
				//check if file exists
				if(file_exists(ini_get('session.save_path')."/sess_".$id)) {
					return @unlink(ini_get('session.save_path')."/sess_".$id);
				} else {
					return false;
				}
			break;
		}
	}
	
	/*
	 * kills the current session
	 */
	 public function kill(){
	 	if (isset($_COOKIE[session_name()])) {
    			setcookie(session_name(), '', time()-42000, '/');
		}
		if(session_id()){
			session_destroy();
		}
	 } 	
 }
?>
