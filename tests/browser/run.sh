#!/bin/bash
# Startet den Browsertest in einem Container mit Chromium.
# Screenshots landen unter tests/browser/shots/.
set -uo pipefail
DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
BASE="${GEOPORTAL_TEST_URL:-http://192.168.66.23:8100}"
mkdir -p "$DIR/shots"
LISTE="$DIR/shots/registrierte_dienste.txt"

# -----------------------------------------------------------------------------
# Aufraeumen: die Gruppe "dienste" registriert einen echten WMS ueber das
# Formular und schreibt dessen wms_id nach shots/registrierte_dienste.txt.
#
# Ohne Aufraeumen sammelt jeder Lauf einen weiteren TopPlusOpen in
# Geoportal-RLP an. Das ist nicht bloss unordentlich: Mapbender fasst Layer
# mit gleicher GetMap-Adresse zu EINER Anfrage zusammen, bei mehrfacher
# Registrierung steht die komplette Layerliste mehrfach im LAYERS-Parameter,
# der Dienst weist die Anfrage ab und die Karte bleibt weiss. Der Test wuerde
# also genau den Zustand kaputtmachen, den er prueft — dieselbe Ueberlegung
# wie in tests/ows_test.sh.
#
# Alle Fremdschluessel auf wms sind ON DELETE CASCADE; ein DELETE raeumt
# Layer, Ausschnitte und Oberflaechenzuordnung vollstaendig mit ab.
# -----------------------------------------------------------------------------
dbq() {
    docker compose -f "$REPO/docker-compose.yml" exec -T postgis \
        psql -U "${SQL_ADMIN_USER:-postgres}" -d "${SQL_DATABASE:-mapbender}" \
        -tAc "$1" 2>/dev/null
}

# Zeilenformat der Liste: "wms:933" bzw. "wfs:12". Eine Zeile nur mit Ziffern
# gilt als WMS -- so bleibt eine aeltere Liste weiterhin lesbar.
cleanup() {
    local rc=$?
    [ -s "$LISTE" ] || { rm -f "$LISTE"; return $rc; }
    local wms_ids wfs_ids
    wms_ids=$(grep -oE '^(wms:)?[0-9]+$' "$LISTE" | sed 's/^wms://' | sort -u)
    wfs_ids=$(grep -oE '^wfs:[0-9]+$'   "$LISTE" | sed 's/^wfs://' | sort -u)
    for id in $wms_ids; do
        dbq "DELETE FROM mapbender.wms WHERE wms_id=$id" > /dev/null
    done
    for id in $wfs_ids; do
        dbq "DELETE FROM mapbender.wfs WHERE wfs_id=$id" > /dev/null
    done
    # Die Positionen in gui_wms muessen luecklenlos bleiben, sonst rutscht die
    # Reihenfolge der uebrigen Dienste durcheinander.
    dbq "UPDATE mapbender.gui_wms g SET gui_wms_position = s.pos
           FROM (SELECT fkey_gui_id, fkey_wms_id,
                        row_number() OVER (PARTITION BY fkey_gui_id
                                               ORDER BY gui_wms_position, fkey_wms_id) - 1 AS pos
                   FROM mapbender.gui_wms) s
          WHERE g.fkey_gui_id = s.fkey_gui_id AND g.fkey_wms_id = s.fkey_wms_id
            AND g.gui_wms_position <> s.pos" > /dev/null
    echo "==> Testdienste wieder entfernt (wms=$(echo $wms_ids | tr '\n' ' ')" \
         "wfs=$(echo $wfs_ids | tr '\n' ' '))"
    rm -f "$LISTE"
    return $rc
}
trap cleanup EXIT

# Die Liste wird bewusst NICHT geleert: bricht ein Lauf ab, bevor er
# aufraeumen konnte, holt der naechste Lauf die uebriggebliebenen Dienste mit
# weg. Ein zweimal registrierter Dienst laesst die Karte weiss werden — das
# soll kein abgebrochener Testlauf hinterlassen.

# Zugangsdaten ueber die Umgebung, damit ein geaendertes Passwort nicht im
# Test steht: GEOPORTAL_TEST_USER / GEOPORTAL_TEST_PASSWORD
docker run --rm --network host \
    -e GEOPORTAL_TEST_USER="${GEOPORTAL_TEST_USER:-root}" \
    -e GEOPORTAL_TEST_PASSWORD="${GEOPORTAL_TEST_PASSWORD:-root}" \
    -v "$DIR:/tests:ro" -v "$DIR/shots:/shots" \
    geoportal-browsertest /tests/browser_test.py --base "$BASE" "$@"
