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

# Katalogdienst (Suche).
#
# install.bash registriert in Zeile 649 einen Dienst mit userId=3 in die
# Oberflaeche "service_container1_free" — nicht zur Anzeige, sondern damit die
# Suche ueberhaupt einen Bestand hat.
#
# Der Unterschied ist wesentlich: search_wms_view listet nur Dienste, die einer
# Registrierungsstelle zugeordnet sind — also einem Bereichsadmin (Gruppe
# MB_SUBADMIN_GROUP_ID) gehoeren oder einer veroeffentlichenden Gruppe
# zugewiesen sind. Ein als root registrierter Dienst taucht in der Suche
# NIEMALS auf, egal wie er sonst konfiguriert ist. Zusaetzlich prueft die
# Ueberwachung (run-cron.sh monitor) nur Dienste von Mitgliedern dieser Gruppe
# und schreibt nur fuer diese einen Eintrag in mb_wms_availability — den die
# Suchsicht per Verbund ebenfalls voraussetzt.
#
# Der Dienst aus dem Original (gis.mffjiv.rlp.de) ist nicht mehr erreichbar;
# Vorgabe ist deshalb ein oeffentlicher BKG-Dienst. Ueber
# INITIAL_CATALOG_WMS_URL einstellbar, mit leerem Wert abschaltbar.
: "${INITIAL_CATALOG_WMS_URL:=https://sgx.geodatenzentrum.de/wms_vg250?SERVICE=WMS&REQUEST=GetCapabilities&VERSION=1.3.0}"
: "${CATALOG_GUI:=service_container1_free}"
: "${MB_SUBADMIN_USER_ID:=3}"

if [ "$REGISTER_INITIAL_SERVICES" != "1" ] || [ -z "$INITIAL_WMS_URL" ]; then
    ok "Startdienste abgeschaltet (REGISTER_INITIAL_SERVICES=0)"
    exit 0
fi

export PGPASSWORD="$SQL_PASSWORD"

psql_q() {
    psql -tAc "$1" -h "$SQL_HOST" -p "$SQL_PORT" -U "$SQL_USER" -d "$SQL_DATABASE" 2>/dev/null
}

# Ist GENAU DIESER Dienst der Oberfläche bereits zugeordnet?
#
# Frueher wurde hier nur gefragt, ob die Oberflaeche irgendeinen Dienst hat.
# Das reicht nicht: sobald ein zweiter Dienst von Hand hinzukam, galt die
# Oberflaeche als "belegt" — und umgekehrt wurde der Startdienst bei einem
# erneuten Lauf ein zweites Mal registriert, wenn die Abfrage fehlschlug.
#
# Mehrfach registriert ist der Dienst nicht bloss doppelt in der Liste:
# Mapbender fasst Layer mit gleicher GetMap-Adresse zu EINER Anfrage zusammen.
# Die Layerliste steht dann mehrfach im LAYERS-Parameter, die Anfrage wird
# ueberlang und der Dienst weist sie ab — sichtbar als leere Karte.
gui_has_service() {
    local gui="$1" url="$2" n
    n=$(psql_q "SELECT count(*) FROM mapbender.gui_wms gw
                  JOIN mapbender.wms w ON w.wms_id = gw.fkey_wms_id
                 WHERE gw.fkey_gui_id = '${gui}'
                   AND w.wms_upload_url = '${url}'" | tr -d ' ')
    [ "${n:-0}" -gt 0 ]
}

# Mehrfachregistrierungen desselben Dienstes in derselben Oberflaeche
# entfernen — die aelteste bleibt stehen. Alle Fremdschluessel auf "wms"
# sind ON DELETE CASCADE, ein DELETE auf wms raeumt also Layer, Ausschnitte
# und Oberflaechenzuordnung vollstaendig mit ab.
drop_duplicate_registrations() {
    local dupes
    dupes=$(psql_q "
        SELECT string_agg(wms_id::text, ',')
          FROM (SELECT gw.fkey_wms_id AS wms_id,
                       row_number() OVER (PARTITION BY gw.fkey_gui_id, w.wms_upload_url
                                              ORDER BY gw.fkey_wms_id) AS rn
                  FROM mapbender.gui_wms gw
                  JOIN mapbender.wms w ON w.wms_id = gw.fkey_wms_id
                 WHERE w.wms_upload_url <> '') d
         WHERE rn > 1" | tr -d ' ')
    [ -n "$dupes" ] || return 0

    warn "Mehrfach registrierte Dienste gefunden (wms_id ${dupes}) — werden entfernt"
    psql_q "DELETE FROM mapbender.wms WHERE wms_id IN (${dupes})" > /dev/null
    # Positionen wieder lueckenlos durchnummerieren
    psql_q "
        UPDATE mapbender.gui_wms g SET gui_wms_position = s.pos
          FROM (SELECT fkey_gui_id, fkey_wms_id,
                       row_number() OVER (PARTITION BY fkey_gui_id
                                              ORDER BY gui_wms_position, fkey_wms_id) - 1 AS pos
                  FROM mapbender.gui_wms) s
         WHERE g.fkey_gui_id = s.fkey_gui_id AND g.fkey_wms_id = s.fkey_wms_id
           AND g.gui_wms_position <> s.pos" > /dev/null
    ok "Mehrfachregistrierungen bereinigt"
}

drop_duplicate_registrations

# Nur die Karten-Oberflächen; die Verwaltungsoberflächen brauchen keine
# eigene Datenquelle.
TARGET_GUIS="${DEFAULT_GUI} ${MODERN_GUI} ${EXTENDED_SEARCH_GUI}"

needed=""
for gui in $TARGET_GUIS; do
    if gui_has_service "$gui" "$INITIAL_WMS_URL"; then
        ok "'$gui' hat bereits einen Dienst — uebersprungen"
    else
        needed="$needed $gui"
    fi
done

# Kein "exit 0", wenn hier nichts zu tun ist: der Katalogdienst weiter unten
# ist davon unabhaengig und muss auch dann geprueft werden.
if [ -n "$needed" ]; then
    # Erreichbarkeit vorab prüfen, damit ein fehlender Internetzugang eine klare
    # Meldung ergibt und nicht eine halbe Registrierung hinterlässt.
    if ! curl -sf -o /dev/null --max-time 25 "$INITIAL_WMS_URL"; then
        warn "Startdienst nicht erreichbar: ${INITIAL_WMS_URL%%\?*}"
        warn "Die Karten-Oberflaechen bleiben ohne Datenquelle. Nachholen mit:"
        warn "  scripts/register-initial-services.sh"
        needed=""
    fi

    for gui in $needed; do
        step "Startdienst fuer '$gui' registrieren"
        out=$(cd "$MB_DIR/tools" && php -f registerOwsCli.php \
                userId=1 guiId="$gui" serviceType="wms" \
                serviceAccessUrl="$INITIAL_WMS_URL" 2>&1)
        if [ $? -eq 0 ] && gui_has_service "$gui" "$INITIAL_WMS_URL"; then
            ok "'$gui' -> WMS registriert"
        else
            warn "'$gui': Registrierung fehlgeschlagen"
            printf '%s\n' "$out" | grep -iE "fatal|error" | tail -2 | sed 's/^/     /'
        fi
    done
fi

# -----------------------------------------------------------------------------
# Katalogdienst fuer die Suche
# -----------------------------------------------------------------------------
if [ -n "$INITIAL_CATALOG_WMS_URL" ]; then
    if gui_has_service "$CATALOG_GUI" "$INITIAL_CATALOG_WMS_URL"; then
        ok "Katalogdienst bereits vorhanden — uebersprungen"
    elif ! curl -sf -o /dev/null --max-time 25 "$INITIAL_CATALOG_WMS_URL"; then
        warn "Katalogdienst nicht erreichbar: ${INITIAL_CATALOG_WMS_URL%%\?*}"
    else
        step "Katalogdienst als Bereichsadmin (userId=${MB_SUBADMIN_USER_ID}) registrieren"
        out=$(cd "$MB_DIR/tools" && php -f registerOwsCli.php \
                userId="$MB_SUBADMIN_USER_ID" guiId="$CATALOG_GUI" serviceType="wms" \
                serviceAccessUrl="$INITIAL_CATALOG_WMS_URL" 2>&1)
        if gui_has_service "$CATALOG_GUI" "$INITIAL_CATALOG_WMS_URL"; then
            ok "Katalogdienst registriert -> '$CATALOG_GUI'"
            warn "Die Suche zeigt ihn erst, wenn die Ueberwachung gelaufen ist:"
            warn "  deploy/cron/run-cron.sh monitor"
        else
            warn "Katalogdienst: Registrierung fehlgeschlagen"
            printf '%s\n' "$out" | grep -iE "fatal|error" | tail -2 | sed 's/^/     /'
        fi
    fi
fi
