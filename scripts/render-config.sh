#!/bin/bash
# =============================================================================
#  Erzeugt die Mapbender-Laufzeitkonfiguration aus den *-dist Vorlagen.
#
#  Ersetzt Zeile 493-630 von resources/maintenance/install.bash. Die Reihenfolge
#  und die einzelnen Substitutionen entsprechen bewusst dem Original, damit der
#  Abgleich mit der Altinstallation nachvollziehbar bleibt. Werte kommen jetzt
#  aus Umgebungsvariablen statt aus Variablen am Skriptanfang.
#
#  Idempotent: laeuft bei jedem Containerstart, ueberschreibt aber keine Datei,
#  die bereits ohne Platzhalter existiert (MB_FORCE_CONFIG=1 erzwingt Neuaufbau).
# =============================================================================
set -euo pipefail
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"

CONF="$MB_DIR/conf"

log() { printf '\033[0;36m[config]\033[0m %s\n' "$*"; }

# --- 1. Vorlagen ausrollen ---------------------------------------------------
# install.bash Zeile 309-313: cp conf/ + rename "s/-dist//"
for dist in "$CONF"/*-dist; do
    [ -e "$dist" ] || continue
    target="${dist%-dist}"
    if [ -e "$target" ] && [ "${MB_FORCE_CONFIG:-0}" != "1" ]; then
        continue
    fi
    cp -a "$dist" "$target"
    log "ausgerollt: $(basename "$target")"
done

MBCONF="$CONF/mapbender.conf"

# Wenn die Konfiguration schon fertig gerendert ist, nichts weiter tun.
if ! grep -q '%%' "$MBCONF" 2>/dev/null && [ "${MB_FORCE_CONFIG:-0}" != "1" ]; then
    log "mapbender.conf bereits gerendert — uebersprungen"
    exit 0
fi

# --- 2. Datenbankverbindung (install.bash Zeile 554-558) ---------------------
sed -i "s/%%DBSERVER%%/${SQL_HOST}/g"       "$MBCONF"
sed -i "s/%%DBPORT%%/${SQL_PORT}/g"         "$MBCONF"
sed -i "s/%%DBNAME%%/${SQL_DATABASE}/g"     "$MBCONF"
sed -i "s/%%DBOWNER%%/${SQL_USER}/g"        "$MBCONF"
sed -i "s/%%DBPASSWORD%%/${SQL_PASSWORD}/g" "$MBCONF"

# --- 3. Pfade, Kontakt, Hostnamen (install.bash Zeile 559-564) ---------------
sed -i "s#%%INSTALLATIONFOLDER%%#${INSTALL_ROOT}/#g"    "$MBCONF"
sed -i "s/%%WEBADMINMAIL%%/${WEBADMIN_EMAIL}/g"     "$MBCONF"
sed -i "s#%%DOMAINNAME%%#${GEOPORTAL_HOSTNAME}#g"   "$MBCONF"

# Vertrauenswuerdige Netze in Einzeladressen aufloesen und an beide Listen
# anhaengen. Beide vergleichen mit in_array(), also exakt — ein CIDR-Eintrag
# waere dort wirkungslos.
MB_PORT="${GEOPORTAL_HOSTNAME##*:}"
[ "$MB_PORT" = "$GEOPORTAL_HOSTNAME" ] && MB_PORT=""   # kein Port im Hostnamen

if [ -n "${TRUSTED_NETWORKS:-}" ]; then
    TRUSTED_EXPANDED=$(expand_networks "$TRUSTED_NETWORKS" "$MB_PORT" 2>/tmp/expand.err)
    if grep -q ZU_GROSS /tmp/expand.err 2>/dev/null; then
        log "WARNUNG: uebersprungene Netze (zu gross fuer eine Whitelist):"
        sed 's/ZU_GROSS:/     /' /tmp/expand.err
    fi
    rm -f /tmp/expand.err
    if [ -n "$TRUSTED_EXPANDED" ]; then
        HOSTNAME_WHITELIST="${HOSTNAME_WHITELIST},${TRUSTED_EXPANDED}"
        NOT_PROXY_HOSTS="${NOT_PROXY_HOSTS},${TRUSTED_EXPANDED}"
        log "vertrauenswuerdige Netze: ${TRUSTED_NETWORKS} -> $(printf '%s' "$TRUSTED_EXPANDED" | tr ',' '\n' | wc -l) Adressen"
    fi
fi

# HOSTNAME_WHITELIST: Module, die URLs aus einem hostName-GET-Parameter bauen,
# akzeptieren nur Namen von dieser Liste. Ohne Eintrag bricht u.a. der
# WMC-Export und die Metadatenanzeige.
sed -i "s#define(\"HOSTNAME_WHITELIST\", \"\");#define(\"HOSTNAME_WHITELIST\", \"${HOSTNAME_WHITELIST}\");#g" "$MBCONF"

# NOT_PROXY_HOSTS: interne Aufrufe duerfen nicht ueber den ausgehenden Proxy
sed -i "s#define(\"NOT_PROXY_HOSTS\", \"<ip>,<ip>,<ip>\");#define(\"NOT_PROXY_HOSTS\", \"${NOT_PROXY_HOSTS}\");#g" "$MBCONF"

# OWSPROXY: die Basisadresse des OWS-Sicherheitsproxys. Die Vorlage enthaelt
# hier den Platzhalter "<ip or name>", den install.bash NICHT ersetzt hat —
# in der Altinstallation blieb er stehen, und jede aus OWSPROXY gebaute URL
# war unbrauchbar. Wird jetzt aus SERVER_URL abgeleitet.
sed -i "s#define(\"OWSPROXY\", \"http://<ip or name>/owsproxy\");#define(\"OWSPROXY\", \"${SERVER_URL}/owsproxy\");#g" "$MBCONF"

# SERVERIP/SERVERNAME: siehe Erlaeuterung in mapbender.conf-dist. Leer bedeutet
# "keine Ersetzung" und entspricht dem bisherigen Verhalten.
sed -i "s#%%SERVERIP%%#${MB_SERVER_IP:-}#g"                            "$MBCONF"
sed -i "s#%%SERVERNAME%%#${MB_SERVER_NAME:-${GEOPORTAL_SERVERNAME}}#g" "$MBCONF"

# LOGIN: In der Vorlage steht das Schema fest als "https://" im Quelltext, und
# install.bash hat es nicht angepasst — die Variable use_ssl blieb dort ohne
# Wirkung. Eine reine HTTP-Installation leitete dadurch bei jedem Zugriff auf
# eine geschuetzte Oberflaeche nach https um und war nicht erreichbar.
# Das Schema kommt jetzt aus HTTP_OR_SSL.
MB_SCHEME="${HTTP_OR_SSL%://*}"
sed -i "s#define(\"LOGIN\", \"https://\"#define(\"LOGIN\", \"${MB_SCHEME}://\"#g"                 "$MBCONF"
sed -i "s#define(\"MAPBENDER_PATH\", \"http://\"#define(\"MAPBENDER_PATH\", \"${MB_SCHEME}://\"#g" "$MBCONF"

# MAPSERVER: CGI-Adresse fuer die Metadaten-Footprints (extents.map)
sed -i "s#define(\"MAPSERVER\", \"http://localhost/cgi-bin/mapserv\");#define(\"MAPSERVER\", \"${SERVER_URL}/cgi-bin/mapserv\");#g" "$MBCONF"

# --- 4. Ausgehender HTTP-Proxy (install.bash Zeile 526-534) ------------------
if [ -n "${MB_HTTP_PROXY_HOST:-}" ] && [ -n "${MB_HTTP_PROXY_PORT:-}" ]; then
    sed -i "s#define(\"CONNECTION_PROXY\", \"\");#define(\"CONNECTION_PROXY\", \"${MB_HTTP_PROXY_HOST}\");#g" "$MBCONF"
    sed -i "s#define(\"CONNECTION_PORT\", \"\");#define(\"CONNECTION_PORT\", \"${MB_HTTP_PROXY_PORT}\");#g"   "$MBCONF"
    if [ -n "${MB_HTTP_PROXY_USER:-}" ]; then
        sed -i "s#define(\"CONNECTION_USER\", \"\");#define(\"CONNECTION_USER\", \"${MB_HTTP_PROXY_USER}\");#g"         "$MBCONF"
        sed -i "s#define(\"CONNECTION_PASSWORD\", \"\");#define(\"CONNECTION_PASSWORD\", \"${MB_HTTP_PROXY_PASS:-}\");#g" "$MBCONF"
    fi
    log "ausgehender Proxy: ${MB_HTTP_PROXY_HOST}:${MB_HTTP_PROXY_PORT}"
fi

# --- 5. Nutzer und Gruppen (install.bash Zeile 570-574) ----------------------
sed -i "s/%%PUBLICUSERID%%/${MB_GUEST_USER_ID}/g"           "$MBCONF"
sed -i "s/%%PORTALADMINUSERID%%/1/g"                        "$MBCONF"
sed -i "s/%%ANONYMOUSUSER%%/${MB_GUEST_USER_ID}/g"          "$MBCONF"
sed -i "s/%%ANONYMOUSGROUP%%/${MB_GUEST_GROUP_ID}/g"        "$MBCONF"
sed -i "s/%%REGISTRATINGGROUP%%/${MB_SUBADMIN_GROUP_ID}/g"  "$MBCONF"

# --- 5b. Betriebsart: Django-Portal ------------------------------------------
# DJANGO_PORTAL steuert, wohin Mapbender nach Anmeldung, Kontoaktivierung und
# Fehlversuchen weiterleitet.
#
#   false  -> /portal/success.html, /portal/failed.html
#             Das sind Seiten der reinen Mapbender-Installation. In dieser
#             Zusammenstellung liefert Django die Portalseiten; die Adressen
#             existieren nicht und der Nutzer landet nach erfolgreicher
#             Anmeldung auf der 404-Seite ("Etwas ist schiefgelaufen").
#
#   true   -> /?status=success bzw. ?status=fail|fail3|notactive
#             Die Startseite von Django wertet diese Angabe aus und zeigt die
#             passende Meldung.
#
# In der Vorlage steht false, und install.bash hat den Wert nie angepasst —
# der Fehler bestand also bereits in der Altinstallation.
sed -i "s#define(\"DJANGO_PORTAL\", *false);#define(\"DJANGO_PORTAL\", ${DJANGO_PORTAL:-true});#g" "$MBCONF"

# --- 6. Standard-GUI (install.bash Zeile 579) --------------------------------
sed -i "s#define(\"PUBLIC_USER_DEFAULT_GUI\", \"Geoportal-RLP\");#define(\"PUBLIC_USER_DEFAULT_GUI\", \"${DEFAULT_GUI}\");#g" "$MBCONF"

# --- 7. Sessions -------------------------------------------------------------
# Zwei unterstuetzte Betriebsarten (SESSION_BACKEND):
#
#   files     (Vorgabe) — PHP legt Sessions als Dateien unter SESSION_SAVE_PATH ab,
#                         Django liest dieselben Dateien. Voraussetzung: Django und
#                         PHP laufen auf demselben Anwendungsserver. Das ist der
#                         robuste Weg, weil damit die unter PHP 8 nicht mehr
#                         verfuegbare "memcache"-Extension vollstaendig entfaellt.
#
#   memcached           — gemeinsamer memcached. Nur noetig, wenn mehrere
#                         Anwendungsserver hinter einem Loadbalancer dieselbe
#                         Session sehen muessen. Nutzt php8.4-memcached
#                         (nicht die alte, unter PHP 8 tote "memcache"-Extension).
sed -i "s#define(\"MEMCACHED_IP\", \"[^\"]*\");#define(\"MEMCACHED_IP\", \"${MEMCACHED_HOST}\");#g"     "$MBCONF"
sed -i "s#define(\"MEMCACHED_PORT\", \"[^\"]*\");#define(\"MEMCACHED_PORT\", \"${MEMCACHED_PORT}\");#g" "$MBCONF"

if [ "$SESSION_BACKEND" = "memcached" ]; then
    MB_TMP_STORAGE="memcached"
else
    MB_TMP_STORAGE="file"
fi
sed -i "s#define(\"TMP_WMC_SAVE_STORAGE\", \"[^\"]*\");#define(\"TMP_WMC_SAVE_STORAGE\", \"${MB_TMP_STORAGE}\");#g"           "$MBCONF"
sed -i "s#define(\"TMP_SEARCH_RESULT_STORAGE\", \"[^\"]*\");#define(\"TMP_SEARCH_RESULT_STORAGE\", \"${MB_TMP_STORAGE}\");#g" "$MBCONF"

# SESSION_NAME muss mit Geoportal/settings.py SESSION_NAME uebereinstimmen,
# sonst findet Django den PHP-Session-Cookie nicht (install.bash Zeile 587-589).
if ! grep -q 'define("SESSION_NAME"' "$MBCONF"; then
    echo "define(\"SESSION_NAME\", \"${SESSION_NAME}\");" >> "$MBCONF"
else
    sed -i "s#define(\"SESSION_NAME\", \"[^\"]*\");#define(\"SESSION_NAME\", \"${SESSION_NAME}\");#g" "$MBCONF"
fi

# --- 8. geoportal.conf (install.bash Zeile 583-586) --------------------------
GPCONF="$CONF/geoportal.conf"
if [ -f "$GPCONF" ]; then
    sed -i "s#%%INSTALLATIONFOLDER%%#${INSTALL_ROOT}/#g"                                    "$GPCONF"
    sed -i "s#define(\"WIKI_URL\", \"[^\"]*\");#define(\"WIKI_URL\", \"${WIKI_URL}\");#g"    "$GPCONF"
    sed -i "s#define(\"RESULT_DIR\", \"[^\"]*\");#define(\"RESULT_DIR\", \"${MB_DIR}/http/tmp\");#g" "$GPCONF"
fi

# --- 9. Mapserver-Mapfile fuer Metadaten-Footprints (Zeile 597-604) ----------
for f in "$CONF/extents.map" "$CONF/extent_service.conf"; do
    [ -f "$f" ] || continue
    sed -i "s#%%INSTALLATIONFOLDER%%#${INSTALL_ROOT}/#g" "$f"
    sed -i "s#%%BBOXWGS84%%#${BBOX_WGS84}#g"   "$f"
    # Proxy-Zeilen bleiben auskommentiert, wenn kein Proxy gesetzt ist
    if [ -n "${MB_HTTP_PROXY_HOST:-}" ]; then
        sed -i "s@#\"wms_proxy_host\" \"%%PROXYHOST%%\"@\"wms_proxy_host\" \"${MB_HTTP_PROXY_HOST}\"@g" "$f"
        sed -i "s@#\"wms_proxy_port\" \"%%PROXYPORT%%\"@\"wms_proxy_port\" \"${MB_HTTP_PROXY_PORT}\"@g" "$f"
    fi
done

# --- 10. Kartenclient-Voreinstellungen (Zeile 607-625) ----------------------
for f in "$CONF/config.js" "$CONF/mm2_config.js" "$CONF/atomFeedClient.conf" "$CONF/mobilemap.conf" "$CONF/mobilemap2.conf"; do
    [ -f "$f" ] || continue
    sed -i "s#%%center_x_i%%#${MAP_CENTER_X}#g"                       "$f"
    sed -i "s#%%center_y_i%%#${MAP_CENTER_Y}#g"                       "$f"
    sed -i "s#%%initial_scale_i%%#${MAP_INITIAL_SCALE}#g"             "$f"
    sed -i "s#%%map_extent_csv%%#${MAP_EXTENT_CSV}#g"                 "$f"
    sed -i "s#%%server_url%%#${SERVER_URL}#g"                         "$f"
    sed -i "s#%%background_hybrid_tms_url%%#${BACKGROUND_TMS_URL}#g"  "$f"
    sed -i "s#%%background_aerial_wms_url%%#${BACKGROUND_WMS_URL}#g"  "$f"
    sed -i "s#%%dhm_wms_url%%#${DHM_WMS_URL}#g"                       "$f"
    sed -i "s#%%catalogue_interface%%#${SERVER_URL}/mapbender/php/mod_callMetadata.php?#g" "$f"
    sed -i "s#%%background_wms_csv%%#${BACKGROUND_WMS_CSV}#g"         "$f"
done

# --- 11. Verbliebene Platzhalter melden --------------------------------------
remaining=$(grep -o '%%[A-Za-z_]*%%' "$MBCONF" 2>/dev/null | sort -u | tr '\n' ' ')
if [ -n "$remaining" ]; then
    log "WARNUNG: unaufgeloeste Platzhalter in mapbender.conf: $remaining"
fi

# --- 12. Syntaxpruefung ------------------------------------------------------
# mapbender.conf ist ausfuehrbarer PHP-Code. Ein Tippfehler hier legt das
# gesamte Mapbender still, ohne verwertbare Fehlermeldung im Browser.
if ! php -l "$MBCONF" > /dev/null 2>&1; then
    log "FEHLER: mapbender.conf ist kein gueltiges PHP:"
    php -l "$MBCONF" || true
    exit 1
fi

log "Konfiguration erzeugt (DB=${SQL_DATABASE}@${SQL_HOST}, GUI=${DEFAULT_GUI}, Session=${SESSION_NAME})"
