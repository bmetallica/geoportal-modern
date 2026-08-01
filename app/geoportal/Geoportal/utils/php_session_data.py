"""
Brücke zwischen Django und der PHP-Session von Mapbender.

Django und Mapbender teilen sich **eine** Session. Mapbender legt sie an und
schreibt hinein, Django liest sie. Der Cookie heißt ``settings.SESSION_NAME``
(Vorgabe ``MAPBENDER``).

Hintergrund zur Umstellung
--------------------------
Ursprünglich lag die Session in memcached, und Django holte sie über den
Schlüssel ``memc.sess.key.<sid>``. Das brach beim Wechsel auf PHP 8 aus zwei
Gründen:

* Die PECL-Erweiterung ``memcache`` (die ``class_Mapbender_session.php`` in
  ``storageExists()`` benutzte) gibt es für PHP 8 nicht mehr.
* Der Schlüsselpräfix von ``php-memcached`` änderte sich zwischen Versionen
  (``memc.sess.`` → ``memc.sess.key.``). Der Alt-Code vermerkte das selbst als
  bekannte Fehlerquelle. Folge: Nutzer waren angemeldet, das Portal zeigte es
  nicht.

Seitdem ist die Vorgabe ``SESSION_BACKEND = "files"``: PHP schreibt
Sessiondateien, Django liest dieselben Dateien. memcached bleibt als Betriebsart
erhalten, weil es gebraucht wird, sobald mehrere Anwendungsserver dieselbe
Session sehen müssen.

Zum Sessionformat
-----------------
PHP kennt zwei Serialisierungsformate, und sie sind **nicht** austauschbar:

``php`` (Vorgabe)
    ``mb_user_id|s:1:"2";mb_user_name|s:4:"root";``
    Eine Folge aus ``name|serialisierter_wert`` — kein serialisiertes Array.
    ``phpserialize.loads()`` scheitert daran.

``php_serialize``
    ``a:2:{s:10:"mb_user_id";s:1:"2";...}`` — ein echtes serialisiertes Array,
    das ``phpserialize.loads()`` direkt versteht.

Der Alt-Code rief unbesehen ``loads()`` auf. Dieses Modul erkennt beide Formate,
damit die Anbindung unabhängig von ``session.serialize_handler`` funktioniert.

Author: André Holl (ursprüngliche Fassung)
Organization: Spatial data infrastructure Rheinland-Pfalz, Germany
Created on: 02.05.19
"""

import io
import logging
import os

import requests
from django.http import HttpRequest
from django.utils.translation import gettext as _
from phpserialize import load, loads

from Geoportal.settings import (DEFAULT_GUI, HTTP_OR_SSL, INTERNAL_SSL,
                                MEMCACHED_HOST, MEMCACHED_PORT, PROJECT_DIR,
                                SESSION_BACKEND, SESSION_NAME,
                                SESSION_SAVE_PATH)
from Geoportal.utils.mbConfReader import get_mapbender_config_value
from useroperations.models import MbUser

logger = logging.getLogger(__name__)

# Präfix, unter dem php-memcached Sessions ablegt. Zwischen den Versionen der
# Erweiterung galt mal "memc.sess." und mal "memc.sess.key."; beide werden
# probiert, damit ein Versionswechsel die Anmeldung nicht unbemerkt zerlegt.
_MEMCACHE_PREFIXES = ("memc.sess.key.", "memc.sess.")


# -----------------------------------------------------------------------------
# Formatunabhängiges Auslesen der Sessiondaten
# -----------------------------------------------------------------------------
def parse_php_session(raw):
    """ Wandelt rohe PHP-Sessiondaten in ein dict um.

    Versteht beide Serialisierungsformate von PHP (``php_serialize`` und das
    voreingestellte ``php``). Die Schlüssel sind — wie im übrigen Code
    erwartet — ``bytes``.

    Args:
        raw (bytes|str): Inhalt der Sessiondatei bzw. des memcached-Eintrags
    Returns:
        dict: Sessioninhalt, oder None wenn nichts Verwertbares drinsteht
    """
    if not raw:
        return None
    if isinstance(raw, str):
        raw = raw.encode("utf-8")

    # Format "php_serialize": ein serialisiertes Array am Stück.
    if raw[:2] == b"a:":
        try:
            return loads(raw)
        except (ValueError, EOFError):
            pass

    # Format "php": Folge aus name|serialisierter_wert.
    result = {}
    stream = io.BytesIO(raw)
    while True:
        name = bytearray()
        while True:
            char = stream.read(1)
            if not char:
                return result or None
            if char == b"|":
                break
            name += char
        if not name:
            return result or None
        try:
            # load() liest genau einen serialisierten Wert und laesst den
            # Lesezeiger danach auf dem naechsten Namen stehen.
            result[bytes(name)] = load(stream)
        except (ValueError, EOFError):
            logger.warning(
                "PHP-Session: Wert fuer '%s' nicht lesbar, Rest wird verworfen",
                name.decode("utf-8", "replace"),
            )
            return result or None


def _session_file_path(session_id):
    """ Pfad der Sessiondatei zu einer Session-ID. """
    # PHP-Session-IDs bestehen aus [A-Za-z0-9,-]. Alles andere waere ein
    # Versuch, aus dem Sessionverzeichnis auszubrechen.
    if not session_id or not all(c.isalnum() or c in ",-" for c in session_id):
        return None
    return os.path.join(SESSION_SAVE_PATH, "sess_" + session_id)


def get_mapbender_session_by_file(session_id):
    """ Liest die PHP-Session aus dem Sessionverzeichnis. """
    path = _session_file_path(session_id)
    if path is None:
        return None
    try:
        with open(path, "rb") as handle:
            return parse_php_session(handle.read())
    except FileNotFoundError:
        # Normalfall bei abgelaufener oder noch nicht angelegter Session.
        return None
    except OSError as error:
        logger.warning("PHP-Session '%s' nicht lesbar: %s", path, error)
        return None


def delete_mapbender_session_by_file(session_id):
    """ Entfernt die Sessiondatei (Abmeldung, Kontolöschung). """
    path = _session_file_path(session_id)
    if path is None:
        return
    try:
        os.remove(path)
    except FileNotFoundError:
        pass
    except OSError as error:
        logger.warning("PHP-Session '%s' nicht loeschbar: %s", path, error)


def get_mapbender_session_by_memcache(session_id):
    """ Liest die PHP-Session aus memcached.

    Nur relevant, wenn mehrere Anwendungsserver dieselbe Session sehen müssen
    (``SESSION_BACKEND = "memcached"``).
    """
    from pymemcache.client import base  # nur bei diesem Backend benötigt

    try:
        client = base.Client((MEMCACHED_HOST, MEMCACHED_PORT))
        for prefix in _MEMCACHE_PREFIXES:
            raw = client.get(prefix + session_id)
            if raw:
                return parse_php_session(raw)
    except (ConnectionRefusedError, OSError) as error:
        logger.error("memcached (%s:%s) nicht erreichbar: %s",
                     MEMCACHED_HOST, MEMCACHED_PORT, error)
    return None


def delete_mapbender_session_by_memcache(session_id):
    """ Entfernt die Session aus memcached. """
    from pymemcache.client import base

    try:
        client = base.Client((MEMCACHED_HOST, MEMCACHED_PORT))
        for prefix in _MEMCACHE_PREFIXES:
            client.delete(prefix + session_id)
    except (ConnectionRefusedError, OSError) as error:
        logger.error("memcached (%s:%s) nicht erreichbar: %s",
                     MEMCACHED_HOST, MEMCACHED_PORT, error)


# -----------------------------------------------------------------------------
# Einheitlicher Zugriff, unabhängig vom eingestellten Backend
# -----------------------------------------------------------------------------
def get_mapbender_session(session_id):
    """ Liest die PHP-Session über das konfigurierte Backend. """
    if SESSION_BACKEND == "memcached":
        return get_mapbender_session_by_memcache(session_id)
    return get_mapbender_session_by_file(session_id)


def delete_mapbender_session(session_id):
    """ Entfernt die PHP-Session über das konfigurierte Backend. """
    if SESSION_BACKEND == "memcached":
        delete_mapbender_session_by_memcache(session_id)
    else:
        delete_mapbender_session_by_file(session_id)


def _as_text(value):
    """ Wandelt einen Sessionwert in Text um.

    phpserialize liefert je nach Typ bytes, str oder Zahlen; der aufrufende
    Code erwartet durchgängig Text.
    """
    if isinstance(value, bytes):
        return value.decode("utf-8", "replace")
    if value is None:
        return ""
    return str(value)


def get_session_data(request):
    """ Liest die von Mapbender geschriebene PHP-Session aus.

    Args:
        request (HttpRequest): Die eingehende Anfrage
    Returns:
         dict: Sessiondaten, aktuelle GUI, verfügbare GUIs, Anmeldestatus
    """
    gui = DEFAULT_GUI
    guis = None
    loggedin = False
    session_data = None

    session_id = request.COOKIES.get(SESSION_NAME)
    if session_id is not None:
        session_data = get_mapbender_session(session_id)

        if session_data and b"mb_user_id" in session_data:
            guest_id = get_mapbender_config_value(PROJECT_DIR, "ANONYMOUS_USER")

            if _as_text(session_data[b"mb_user_id"]) == str(guest_id):
                gui = _as_text(session_data.get(b"mb_user_gui", b"")) or DEFAULT_GUI
                loggedin = False
            else:
                user_guis = session_data.get(b"mb_user_guis")
                if user_guis:
                    # guiapi.php loest die in der Session hinterlegten
                    # GUI-Kennungen in Namen auf. Der Aufruf geht bewusst gegen
                    # 127.0.0.1 — /local ist im VHost auf localhost beschraenkt.
                    try:
                        response = requests.post(
                            HTTP_OR_SSL + "127.0.0.1/local/guiapi.php",
                            verify=INTERNAL_SSL,
                            data=user_guis,
                            timeout=10,
                        )
                        guistring = response.text.replace('"', "").replace("[", "").replace("]", "")
                        guis = [g.strip() for g in guistring.split(",") if g.strip()]
                        loggedin = True
                    except requests.RequestException as error:
                        # Ohne GUI-Liste ist der Nutzer trotzdem angemeldet;
                        # er bekommt lediglich die Standardoberflaeche.
                        logger.error("guiapi.php nicht erreichbar: %s", error)
                        guis = [DEFAULT_GUI]
                        loggedin = True
                else:
                    guis = [DEFAULT_GUI]
                    loggedin = False

    return {
        "session_data": session_data,
        "gui": gui,
        "guis": guis,
        "loggedin": loggedin,
    }


def get_mb_user_session_data(request: HttpRequest):
    """ Wertet die PHP-Session mit Blick auf den angemeldeten Nutzer aus.

    Args:
        request (HttpRequest):
    Returns:
        dict: nutzerbezogene Angaben
    """
    session_data = get_session_data(request)
    ret_dict = {}
    guest_gui = [DEFAULT_GUI]
    guest_id = get_mapbender_config_value(PROJECT_DIR, "ANONYMOUS_USER")

    if session_data["loggedin"]:
        raw = session_data["session_data"]
        ret_dict["user"] = _as_text(raw.get(b"mb_user_name", b""))
        try:
            ret_dict["userid"] = int(_as_text(raw.get(b"mb_user_id", b"")) or 0)
        except ValueError:
            ret_dict["userid"] = 0
        ret_dict["gui"] = session_data["gui"]
        ret_dict["guis"] = session_data["guis"]
        ret_dict["loggedin"] = True
        ret_dict["dsgvo"] = _as_text(raw.get(b"dsgvo", b""))
        ret_dict["preferred_gui"] = _as_text(raw.get(b"preferred_gui", b"")) or DEFAULT_GUI
    else:
        try:
            ret_dict["username"] = MbUser.objects.get(mb_user_id=guest_id).mb_user_name
        except (MbUser.DoesNotExist, ValueError):
            ret_dict["username"] = _("Anonymous")

        ret_dict["userid"] = guest_id
        ret_dict["gui"] = guest_gui
        ret_dict["guis"] = guest_gui
        ret_dict["loggedin"] = False

    return ret_dict
