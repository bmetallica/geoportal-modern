#!/bin/bash
# =============================================================================
#  Registriert Startdienste für die Karten-Oberflächen.
#
#  Ersetzt install.bash Zeile 632-650. Dort wurden sechs WMS fest verdrahtet
#  registriert, alle von geoportal.rlp.de. Ohne diesen Schritt bleibt jede
#  Karten-Oberfläche ohne Datenquelle — und Mapbender bricht dann beim Aufbau
#  des Kartenrahmens ab, weil es den Kartenausschnitt aus dem ersten Dienst
#  ableitet (class_map.php -> Mapbender_bbox).
#
#  Der Dienst ist über INITIAL_WMS_URL einstellbar. Vorgabe ist TopPlusOpen des
#  Bundesamts für Kartographie und Geodäsie: frei nutzbar, deckt ganz
#  Deutschland ab und liefert die Koordinatensysteme, die die mitgelieferten
#  Oberflächen erwarten.
#
#  Idempotent: Oberflächen, denen bereits ein Dienst zugeordnet ist, werden
#  übersprungen. Ohne Internetzugang wird der Schritt mit einem Hinweis
#  übersprungen statt abzubrechen.
# =============================================================================
set -uo pipefail
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"

: "${INITIAL_WMS_URL:=https://sgx.geodatenzentrum.de/wms_topplus_open?SERVICE=WMS&REQUEST=GetCapabilities&VERSION=1.3.0}"
: "${REGISTER_INITIAL_SERVICES:=1}"

if [ "$REGISTER_INITIAL_SERVICES" != "1" ] || [ -z "$INITIAL_WMS_URL" ]; then
    ok "Startdienste abgeschaltet (REGISTER_INITIAL_SERVICES=0)"
    exit 0
fi

export PGPASSWORD="$SQL_PASSWORD"
gui_has_service() {
    local n
    n=$(psql -tAc "SELECT count(*) FROM mapbender.gui_wms WHERE fkey_gui_id='$1'" \
        -h "$SQL_HOST" -p "$SQL_PORT" -U "$SQL_USER" -d "$SQL_DATABASE" 2>/dev/null | tr -d ' ')
    [ "${n:-0}" -gt 0 ]
}

# Nur die Karten-Oberflächen; die Verwaltungsoberflächen brauchen keine
# eigene Datenquelle.
TARGET_GUIS="${DEFAULT_GUI} ${MODERN_GUI} ${EXTENDED_SEARCH_GUI}"

needed=""
for gui in $TARGET_GUIS; do
    if gui_has_service "$gui"; then
        ok "'$gui' hat bereits einen Dienst — uebersprungen"
    else
        needed="$needed $gui"
    fi
done

[ -n "$needed" ] || exit 0

# Erreichbarkeit vorab prüfen, damit ein fehlender Internetzugang eine klare
# Meldung ergibt und nicht eine halbe Registrierung hinterlässt.
if ! curl -sf -o /dev/null --max-time 25 "$INITIAL_WMS_URL"; then
    warn "Startdienst nicht erreichbar: ${INITIAL_WMS_URL%%\?*}"
    warn "Die Karten-Oberflaechen bleiben ohne Datenquelle. Nachholen mit:"
    warn "  scripts/register-initial-services.sh"
    exit 0
fi

for gui in $needed; do
    step "Startdienst fuer '$gui' registrieren"
    out=$(cd "$MB_DIR/tools" && php -f registerOwsCli.php \
            userId=1 guiId="$gui" serviceType="wms" \
            serviceAccessUrl="$INITIAL_WMS_URL" 2>&1)
    if [ $? -eq 0 ] && gui_has_service "$gui"; then
        ok "'$gui' -> WMS registriert"
    else
        warn "'$gui': Registrierung fehlgeschlagen"
        printf '%s\n' "$out" | grep -iE "fatal|error" | tail -2 | sed 's/^/     /'
    fi
done
