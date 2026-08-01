#!/bin/bash
# =============================================================================
#  Karten-Oberflächen einrichten (Ausschnitt, Koordinatensystem, Übersicht).
#
#  Ersetzt install.bash Zeile 658-668. Dieser Schritt läuft NACH der
#  Registrierung der Dienste, weil er den Kartenausschnitt am Wurzel-Layer des
#  ersten Dienstes der Oberfläche setzt.
#
#  Ohne ihn erbt die Oberfläche den Ausschnitt aus dem Capabilities-Dokument
#  des Dienstes — bei einem deutschland- oder weltweiten Dienst steht die Karte
#  dann beim Öffnen auf Maßstab 1:50.000.000 statt auf dem Gebiet, um das es
#  geht. Sichtbar wird das als weiße Kartenfläche.
#
#  Idempotent.
# =============================================================================
set -uo pipefail
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"

export PGPASSWORD="$SQL_PASSWORD"
psql_q() {
    psql -q -h "$SQL_HOST" -p "$SQL_PORT" -U "$SQL_USER" -d "$SQL_DATABASE" "$@"
}

# MAP_EXTENT_CSV ist "minx,miny,maxx,maxy" (siehe .env)
IFS=',' read -r MINX MINY MAXX MAXY <<< "$MAP_EXTENT_CSV"
if [ -z "${MAXY:-}" ]; then
    warn "MAP_EXTENT_CSV ist unbrauchbar ('$MAP_EXTENT_CSV') — Ausschnitt bleibt unveraendert"
    exit 0
fi

for gui in "$DEFAULT_GUI" "$MODERN_GUI" "$EXTENDED_SEARCH_GUI"; do
    n=$(psql_q -tAc "SELECT count(*) FROM mapbender.gui_wms WHERE fkey_gui_id='$gui'" 2>/dev/null | tr -d ' ')
    if [ "${n:-0}" -eq 0 ]; then
        warn "'$gui' hat keinen Dienst — uebersprungen"
        continue
    fi

    step "Oberflaeche '$gui' einrichten"

    psql_q > /dev/null 2>&1 <<SQL || warn "'$gui': Einrichtung unvollstaendig"
-- Koordinatensystem der Oberflaeche
UPDATE mapbender.gui_wms SET gui_wms_epsg = '${MAP_EPSG}' WHERE fkey_gui_id = '${gui}';

-- Startausschnitt am Wurzel-Layer des ERSTEN Dienstes der Oberflaeche.
-- Mapbender leitet den Ausschnitt beim Oeffnen genau von dort ab
-- (class_map.php -> selectByApplication).
UPDATE mapbender.layer_epsg
   SET minx = '${MINX}', miny = '${MINY}', maxx = '${MAXX}', maxy = '${MAXY}'
 WHERE fkey_layer_id IN (
         SELECT layer_id FROM mapbender.layer
          WHERE fkey_wms_id IN (
                  SELECT fkey_wms_id FROM mapbender.gui_wms
                   WHERE fkey_gui_id = '${gui}' AND gui_wms_position = 0)
            AND layer_parent = '')
   AND epsg = '${MAP_EPSG}';

-- Ersten Dienst in der Uebersichtskarte zeigen
UPDATE mapbender.gui_element_vars SET var_value = '0'
 WHERE fkey_gui_id = '${gui}' AND fkey_e_id = 'overview' AND var_name = 'overview_wms';

-- Kartenfenster an die Fenstergroesse anpassen
UPDATE mapbender.gui_element_vars SET var_value = 'auto'
 WHERE fkey_gui_id = '${gui}' AND fkey_e_id = 'resizeMapsize' AND var_name = 'resize_option';
SQL

    # Obergrenzen fuer die Groesse des Kartenfensters.
    #
    # install.bash setzte hier fest 1000 x 600 Pixel. Auf heutigen Bildschirmen
    # bleibt dadurch ein grosser grauer Rand rechts und unten stehen — die
    # Karte fuellt das Fenster nicht. Mit "false" entfaellt die Begrenzung und
    # das Kartenfenster passt sich der Fenstergroesse an (resize_option=auto).
    #
    # Ueber MAP_MAX_WIDTH / MAP_MAX_HEIGHT einstellbar, falls eine feste
    # Obergrenze gewuenscht ist.
    for pair in "max_width:${MAP_MAX_WIDTH:-false}:define a max mapframe width (units pixel) f.e. 700 or false" \
                "max_height:${MAP_MAX_HEIGHT:-false}:define a max mapframe height (units pixel) f.e. 700 or false"; do
        name="${pair%%:*}"; rest="${pair#*:}"; value="${rest%%:*}"; ctx="${rest#*:}"
        psql_q > /dev/null 2>&1 <<SQL || true
INSERT INTO mapbender.gui_element_vars(fkey_gui_id, fkey_e_id, var_name, var_value, context, var_type)
     SELECT '${gui}', 'resizeMapsize', '${name}', '${value}', '${ctx}', 'var'
      WHERE NOT EXISTS (
            SELECT 1 FROM mapbender.gui_element_vars
             WHERE fkey_gui_id='${gui}' AND fkey_e_id='resizeMapsize' AND var_name='${name}');
UPDATE mapbender.gui_element_vars SET var_value = '${value}'
 WHERE fkey_gui_id='${gui}' AND fkey_e_id='resizeMapsize' AND var_name='${name}';
SQL
    done

    extent=$(psql_q -tAc "
        SELECT minx||','||miny||','||maxx||','||maxy
          FROM mapbender.layer_epsg
         WHERE fkey_layer_id IN (
                 SELECT layer_id FROM mapbender.layer
                  WHERE fkey_wms_id IN (SELECT fkey_wms_id FROM mapbender.gui_wms
                                         WHERE fkey_gui_id='${gui}' AND gui_wms_position=0)
                    AND layer_parent='')
           AND epsg='${MAP_EPSG}' LIMIT 1" 2>/dev/null | tr -d ' ')
    ok "'$gui': ${MAP_EPSG}, Ausschnitt ${extent:-unveraendert}"
done
