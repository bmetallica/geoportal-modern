#!/bin/bash
# =============================================================================
#  Zwischen Testbetrieb (Zugriff ueber die IP, http) und Produktivbetrieb
#  (DNS-Name, https) umschalten – native Installation.
#
#    switch-hostname.sh --test 192.0.2.10
#    switch-hostname.sh --prod --name geoportal.example.org
#    switch-hostname.sh --prod --name geoportal.example.org --http   (ohne TLS)
#
#  Typischer Ablauf einer Migration: die Neuinstallation laeuft zunaechst unter
#  ihrer IP, waehrend der DNS-Name noch auf das Altsystem zeigt. Nach dem Test
#  wird umgeschaltet und danach der DNS-Eintrag geaendert.
#
#  Was passiert:
#   - Umgebungsdatei: GEOPORTAL_HOSTNAME, GEOPORTAL_SERVERNAME, HTTP_OR_SSL,
#     SERVER_URL, DJANGO_COOKIE_SECURE (Sicherung daneben)
#   - Apache: ServerName in geoportal-env.conf
#   - Mapbender: NUR mapbender.conf neu erzeugen (MB_FORCE_MBCONF=1). Die
#     uebrigen conf-Dateien enthalten oft Standortwerte und bleiben unberuehrt.
#   - gunicorn und Apache neu starten
#
#  Nicht betroffen: absolute URLs in der Datenbank (Dienste, Oberflaechen,
#  WMC) – im Testbetrieb zeigen solche Aufrufe weiter auf den alten Namen.
# =============================================================================
set -euo pipefail

ENV_FILE=/etc/geoportal/geoportal.env
APACHE_ENV=/etc/apache2/conf-available/geoportal-env.conf
SCRIPTS="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
MODE=""; IP=""; NAME=""; SCHEME=https

usage() { sed -n '2,24p' "$0" | sed 's/^# \?//'; }

while [ $# -gt 0 ]; do
    case "$1" in
        --test) MODE=test; IP="${2:-}"; shift 2 ;;
        --prod|--produktiv) MODE=prod; shift ;;
        --name) NAME="$2"; shift 2 ;;
        --http) SCHEME=http; shift ;;
        --env) ENV_FILE="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unbekannte Option: $1 (--help)" >&2; exit 1 ;;
    esac
done
[ "$(id -u)" = 0 ] || { echo "Bitte als root ausfuehren." >&2; exit 1; }
[ -f "$ENV_FILE" ] || { echo "$ENV_FILE fehlt" >&2; exit 1; }
case "$MODE" in
    test) [ -n "$IP" ] || { echo "--test braucht eine IP" >&2; exit 1; } ;;
    prod) [ -n "$NAME" ] || { echo "--prod braucht --name <dns-name>" >&2; exit 1; } ;;
    *) usage; exit 1 ;;
esac

# setze SCHLUESSEL WERT – ersetzt eine vorhandene Zeile oder haengt an.
# perl statt sed: Werte duerfen /, # und & enthalten.
setze() {
    local k="$1" v="$2"
    if grep -q "^${k}=" "$ENV_FILE"; then
        K="$k" V="$v" perl -pi -e 's/^\Q$ENV{K}\E=.*/$ENV{K}=$ENV{V}/' "$ENV_FILE"
    else
        printf '%s=%s\n' "$k" "$v" >> "$ENV_FILE"
    fi
    printf "  %-22s = %s\n" "$k" "$v"
}

cp -a "$ENV_FILE" "$ENV_FILE.$(date +%Y%m%d-%H%M%S)"
echo "==> $ENV_FILE ($MODE)"
if [ "$MODE" = test ]; then
    setze GEOPORTAL_HOSTNAME   "$IP"
    setze GEOPORTAL_SERVERNAME "$IP"
    setze HTTP_OR_SSL          "http://"
    setze SERVER_URL           "http://$IP"
    setze DJANGO_COOKIE_SECURE 0          # sonst kein Login ueber http
else
    setze GEOPORTAL_HOSTNAME   "$NAME"
    setze GEOPORTAL_SERVERNAME "$NAME"
    setze HTTP_OR_SSL          "${SCHEME}://"
    setze SERVER_URL           "${SCHEME}://$NAME"
    setze DJANGO_COOKIE_SECURE "$([ "$SCHEME" = https ] && echo 1 || echo 0)"
fi

set -a; . "$ENV_FILE"; set +a
. "$SCRIPTS/lib/common.sh"

if [ -f "$APACHE_ENV" ]; then
    echo "==> Apache ServerName"
    sed -i "s|^Define GEOPORTAL_SERVERNAME .*|Define GEOPORTAL_SERVERNAME ${GEOPORTAL_SERVERNAME}|" "$APACHE_ENV"
fi

echo "==> mapbender.conf neu erzeugen (nur diese Datei)"
cp -a "$MB_DIR/conf/mapbender.conf" "$MB_DIR/conf/mapbender.conf.vor-umschalten" 2>/dev/null || true
MB_FORCE_MBCONF=1 "$SCRIPTS/render-config.sh"

echo "==> Neustart"
apache2ctl configtest
systemctl restart geoportal-gunicorn apache2
echo "==> fertig: ${SERVER_URL}"
