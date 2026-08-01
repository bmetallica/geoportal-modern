#!/bin/bash
# =============================================================================
#  Gemeinsame Grundlage aller Installations- und Betriebsskripte.
#
#  Wird sowohl im Container als auch bei der nativen Installation auf Debian 13
#  eingebunden. Enthaelt keine Docker-Annahmen.
#
#  Konfiguration kommt ausschliesslich aus Umgebungsvariablen; die Vorgaben
#  entsprechen dem Layout der Altinstallation (installation_folder=/data/),
#  damit bestehende Systeme ohne Pfadumbau uebernommen werden koennen.
# =============================================================================

# --- Pfade -------------------------------------------------------------------
: "${INSTALL_ROOT:=/data}"
: "${MB_DIR:=${INSTALL_ROOT}/mapbender}"          # Mapbender 2.8
: "${GP_DIR:=${INSTALL_ROOT}/GeoPortal.rlp}"      # Django-Anwendung
: "${SESSION_SAVE_PATH:=${INSTALL_ROOT}/sessions}" # PHP-Sessions (von Django mitgelesen)
: "${ACCESS_DIR:=${INSTALL_ROOT}/access}"         # Digest-Auth fuer /tools
: "${VENV_DIR:=/opt/venv}"

# --- Datenbank ---------------------------------------------------------------
# Anwendungsserver und Datenbankserver duerfen auf verschiedenen Maschinen
# liegen. SQL_HOST ist der einzige Ort, an dem das eingestellt wird — sowohl
# Django (settings.py) als auch Mapbender (conf/mapbender.conf) beziehen ihre
# Verbindung daraus.
: "${SQL_HOST:=127.0.0.1}"
: "${SQL_PORT:=5432}"
: "${SQL_DATABASE:=mapbender}"
# Anwendungsnutzer — mit diesem verbinden sich Django und Mapbender im Betrieb.
: "${SQL_USER:=mapbenderdbuser}"
: "${SQL_PASSWORD:=mapbenderdbpassword}"
# Administrativer Zugang — wird ausschliesslich fuer die Erstinitialisierung
# und fuer Migrationen gebraucht (Extensions anlegen, Eigentuemer setzen).
# Entspricht dem "postgres"-Superuser der Altinstallation. Im laufenden Betrieb
# wird er nicht verwendet.
: "${SQL_ADMIN_USER:=postgres}"
: "${SQL_ADMIN_PASSWORD:=${SQL_PASSWORD}}"

# --- Webserver / Anwendung ---------------------------------------------------
: "${GEOPORTAL_HOSTNAME:=localhost}"
: "${GEOPORTAL_SERVERNAME:=${GEOPORTAL_HOSTNAME}}"
: "${HTTP_OR_SSL:=http://}"
: "${SERVER_URL:=${HTTP_OR_SSL}${GEOPORTAL_HOSTNAME}}"
: "${WEBADMIN_EMAIL:=webmaster@localhost}"
: "${WEB_USER:=www-data}"
: "${WEB_GROUP:=www-data}"

# --- Sessions ----------------------------------------------------------------
# Muss mit Geoportal/settings.py (SESSION_NAME) uebereinstimmen, sonst findet
# Django den PHP-Session-Cookie nicht.
: "${SESSION_NAME:=MAPBENDER}"
# files    = PHP-Sessions als Dateien (Vorgabe; App-Server und Django auf einer Maschine)
# memcached= gemeinsamer memcached, noetig bei mehreren Anwendungsservern
: "${SESSION_BACKEND:=files}"
: "${MEMCACHED_HOST:=127.0.0.1}"
: "${MEMCACHED_PORT:=11211}"

# --- Mapbender-Stammdaten (Vorgaben aus install.bash) ------------------------
: "${MB_GUEST_USER_ID:=2}"
: "${MB_GUEST_GROUP_ID:=22}"
: "${MB_SUBADMIN_GROUP_ID:=21}"
: "${MB_SUBADMIN_USER_ID:=3}"
: "${MB_SUBADMIN_DEFAULT_GROUP_ID:=23}"
: "${DEFAULT_GUI:=Geoportal-RLP}"
: "${MODERN_GUI:=${DEFAULT_GUI}_2019}"
: "${EXTENDED_SEARCH_GUI:=Geoportal-RLP_erwSuche2}"
: "${MB_TOOLS_USER:=mbtools}"
: "${MB_TOOLS_PASSWORD:=change-me}"

# --- Kartenvoreinstellungen (install.bash Zeile 54-78) -----------------------
: "${MAP_EXTENT_CSV:=289000,5423000,465000,5647000}"
: "${MAP_EPSG:=EPSG:25832}"
: "${MAP_CENTER_X:=385000}"
: "${MAP_CENTER_Y:=5543000}"
: "${MAP_INITIAL_SCALE:=1500000}"
: "${BBOX_WGS84:=5.8,48.9,8.6,51.0}"
: "${BACKGROUND_TMS_URL:=}"
: "${BACKGROUND_WMS_URL:=}"
: "${BACKGROUND_WMS_CSV:=}"
: "${DHM_WMS_URL:=}"

# --- Netzwerk ----------------------------------------------------------------
: "${HOSTNAME_WHITELIST:=${GEOPORTAL_HOSTNAME},127.0.0.1,localhost}"
: "${NOT_PROXY_HOSTS:=localhost,127.0.0.1,${GEOPORTAL_HOSTNAME}}"
: "${WIKI_URL:=${SERVER_URL}/mediawiki}"

# --- Ausgabe -----------------------------------------------------------------
_BLUE='\033[0;34m'; _GREEN='\033[0;32m'; _RED='\033[0;31m'; _YELLOW='\033[0;33m'; _NC='\033[0m'
step() { printf "${_BLUE}==>${_NC} %s\n" "$*"; }
ok()   { printf "${_GREEN} ok${_NC} %s\n" "$*"; }
warn() { printf "${_YELLOW} !!${_NC} %s\n" "$*"; }
fail() { printf "${_RED}FEHLER${_NC} %s\n" "$*" >&2; exit 1; }

# --- Hilfsfunktionen ---------------------------------------------------------
# psql gegen die Mapbender-Datenbank, unabhaengig davon ob lokal oder entfernt.
mb_psql() {
    PGPASSWORD="$SQL_PASSWORD" psql -q -h "$SQL_HOST" -p "$SQL_PORT" \
        -U "$SQL_USER" -d "$SQL_DATABASE" "$@"
}

# psql mit administrativen Rechten (Erstinitialisierung, Migration).
mb_psql_admin() {
    PGPASSWORD="$SQL_ADMIN_PASSWORD" psql -q -h "$SQL_HOST" -p "$SQL_PORT" \
        -U "$SQL_ADMIN_USER" -d "$SQL_DATABASE" "$@"
}

# Wartet auf einen TCP-Endpunkt (Datenbank kann auf einem anderen Host liegen).
wait_for_tcp() {
    local host="$1" port="$2" timeout="${3:-90}" label="${4:-$1:$2}" start
    start=$(date +%s)
    until (exec 3<>"/dev/tcp/$host/$port") 2>/dev/null; do
        [ $(( $(date +%s) - start )) -ge "$timeout" ] && { warn "$label nach ${timeout}s nicht erreichbar"; return 1; }
        sleep 1
    done
    exec 3<&- 2>/dev/null || true
    return 0
}
