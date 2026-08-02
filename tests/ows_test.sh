#!/bin/bash
# =============================================================================
#  Funktionstest der OWS-Kette mit echten externen Diensten.
#
#  Registriert einen WMS und einen WFS von einem oeffentlichen Anbieter
#  (Bundesamt fuer Kartographie und Geodaesie), prueft, dass die Capabilities
#  vollstaendig ausgewertet wurden, und ruft anschliessend die daraus
#  abgeleiteten Funktionen auf: Kartenbild, Sachdatenabfrage, Metadatenanzeige,
#  persistente URIs und den WFS-Client.
#
#  Braucht Internetzugang. Ohne Zugang bricht der Test mit einer klaren Meldung
#  ab statt stillschweigend zu bestehen.
#
#  Aufruf:  tests/ows_test.sh [Basis-URL]
# =============================================================================
set -uo pipefail

BASE="${1:-http://localhost:8100}"
GUI="${DEFAULT_GUI:-Geoportal-RLP}"

GREEN='\033[0;32m'; RED='\033[0;31m'; BLUE='\033[0;34m'; YELLOW='\033[0;33m'; NC='\033[0m'
pass=0; fail=0
ok()   { printf "  ${GREEN}[OK  ]${NC} %s\n" "$*"; pass=$((pass+1)); }
bad()  { printf "  ${RED}[FEHL]${NC} %s\n" "$*"; fail=$((fail+1)); }
info() { printf "${BLUE}==>${NC} %s\n" "$*"; }
skip() { printf "  ${YELLOW}[--  ]${NC} %s\n" "$*"; }

dexec()  { docker compose exec -T portal bash -c "$1"; }
dbq()    { docker compose exec -T postgis psql -U "${SQL_ADMIN_USER:-postgres}" -d "${SQL_DATABASE:-mapbender}" -tAc "$1" 2>/dev/null | head -1 | tr -d ' '; }

# Oeffentliche Testdienste. Bewusst zwei verschiedene Anbieter/Versionen,
# damit der Test nicht an einem einzelnen Ausfall haengt.
WMS_URL='https://sgx.geodatenzentrum.de/wms_topplus_open?SERVICE=WMS&REQUEST=GetCapabilities&VERSION=1.3.0'
WFS_URL='https://sgx.geodatenzentrum.de/wfs_vg250?SERVICE=WFS&REQUEST=GetCapabilities&VERSION=2.0.0'

# -----------------------------------------------------------------------------
# Aufraeumen: der Test registriert Dienste in einer echten Oberflaeche und muss
# sie wieder entfernen.
#
# Ohne das sammelte jeder Lauf einen weiteren TopPlusOpen in "$GUI" an — und
# das ist nicht bloss unordentlich: Mapbender fasst Layer mit gleicher
# GetMap-Adresse zu EINER Anfrage zusammen. Bei mehrfacher Registrierung steht
# die komplette Layerliste mehrfach im LAYERS-Parameter, der Dienst weist die
# Anfrage ab, und die Karte bleibt weiss. Der Test machte also genau den
# Zustand kaputt, den er pruefen sollte.
#
# Alle Fremdschluessel auf wms/wfs sind ON DELETE CASCADE, ein DELETE raeumt
# Layer, Ausschnitte und Oberflaechenzuordnung vollstaendig mit ab.
cleanup() {
    local rc=$?
    [ -n "${WMS_ID:-}" ] && dbq "DELETE FROM mapbender.wms WHERE wms_id=$WMS_ID" > /dev/null
    [ -n "${WFS_ID:-}" ] && dbq "DELETE FROM mapbender.wfs WHERE wfs_id=$WFS_ID" > /dev/null
    if [ -n "${WMS_ID:-}${WFS_ID:-}" ]; then
        dbq "UPDATE mapbender.gui_wms g SET gui_wms_position = s.pos
               FROM (SELECT fkey_gui_id, fkey_wms_id,
                            row_number() OVER (PARTITION BY fkey_gui_id
                                                   ORDER BY gui_wms_position, fkey_wms_id) - 1 AS pos
                       FROM mapbender.gui_wms) s
              WHERE g.fkey_gui_id = s.fkey_gui_id AND g.fkey_wms_id = s.fkey_wms_id
                AND g.gui_wms_position <> s.pos" > /dev/null
        printf "${BLUE}==>${NC} Testdienste wieder entfernt (wms=%s wfs=%s)\n" \
               "${WMS_ID:--}" "${WFS_ID:--}"
    fi
    return $rc
}
trap cleanup EXIT

echo "=============================================================================="
echo " OWS-Funktionstest gegen $BASE"
echo "=============================================================================="

# -----------------------------------------------------------------------------
info "Internetzugang pruefen"
if ! dexec "curl -sf -o /dev/null --max-time 25 '$WMS_URL'"; then
    echo "ABBRUCH: Die externen Testdienste sind nicht erreichbar."
    echo "         Der Test setzt ausgehenden Internetzugang voraus."
    exit 2
fi
ok "externe Dienste erreichbar"

# -----------------------------------------------------------------------------
info "Externen WMS registrieren (BKG TopPlusOpen)"
dexec ": > /data/mapbender/log/php_error.log"
WMS_ID=$(dexec "cd /data/mapbender/tools && php -f registerOwsCli.php userId=1 guiId='$GUI' serviceType='wms' serviceAccessUrl='$WMS_URL' 2>/dev/null | tail -1 | tr -dc '0-9'")
if [ -n "$WMS_ID" ] && [ "$WMS_ID" -gt 0 ] 2>/dev/null; then
    ok "WMS registriert (wms_id=$WMS_ID)"
else
    bad "WMS-Registrierung fehlgeschlagen"
    dexec "grep -E 'Fatal|Uncaught' /data/mapbender/log/php_error.log | tail -3" | sed 's/^/        /'
fi

if [ -n "${WMS_ID:-}" ]; then
    LAYERS=$(dbq "SELECT count(*) FROM mapbender.layer WHERE fkey_wms_id=$WMS_ID")
    EPSGS=$(dbq  "SELECT count(*) FROM mapbender.layer_epsg WHERE fkey_layer_id IN (SELECT layer_id FROM mapbender.layer WHERE fkey_wms_id=$WMS_ID)")
    [ "${LAYERS:-0}" -gt 0 ] && ok "Capabilities ausgewertet: $LAYERS Layer" || bad "keine Layer angelegt"
    [ "${EPSGS:-0}"  -gt 0 ] && ok "Koordinatensysteme uebernommen: $EPSGS" || bad "keine Koordinatensysteme"

    # Die Layer-Hierarchie muss uebernommen sein.
    #
    # Ohne sie sieht die Registrierung voellig unauffaellig aus — die richtige
    # Zahl Layer liegt in der Datenbank — aber im Ebenenbaum erscheinen alle
    # Layer flach untereinander statt nach Diensten gruppiert. Ursache war ein
    # Konstruktor nach PHP-4-Art in "class layer", den PHP 8 nicht mehr
    # aufruft; layer_parent und layer_pos blieben dadurch leer.
    KINDER=$(dbq "SELECT count(*) FROM mapbender.layer WHERE fkey_wms_id=$WMS_ID AND layer_parent <> ''")
    WURZEL=$(dbq "SELECT count(*) FROM mapbender.layer WHERE fkey_wms_id=$WMS_ID AND layer_parent = ''")
    if [ "${KINDER:-0}" -gt 0 ] && [ "${WURZEL:-0}" -eq 1 ]; then
        ok "Layer-Hierarchie uebernommen: 1 Wurzel, $KINDER untergeordnete"
    else
        bad "Layer-Hierarchie fehlt (Wurzeln: ${WURZEL:-0}, untergeordnet: ${KINDER:-0})"
        echo "        Alle Layer ohne Elternknoten -> Ebenenbaum wird flach dargestellt" >&2
    fi

    POSITIONEN=$(dbq "SELECT count(DISTINCT layer_pos) FROM mapbender.layer WHERE fkey_wms_id=$WMS_ID")
    if [ "${POSITIONEN:-0}" -gt 1 ]; then
        ok "Layer-Reihenfolge uebernommen: $POSITIONEN verschiedene Positionen"
    else
        bad "alle Layer haben dieselbe Position — Reihenfolge ging verloren"
    fi
fi

# -----------------------------------------------------------------------------
info "Externen WFS registrieren (BKG Verwaltungsgebiete, WFS 2.0)"
dexec ": > /data/mapbender/log/php_error.log"
# Hoechste vorhandene Kennung merken, damit unten "der neue" sicher vom
# Bestand unterschieden werden kann. Sonst loescht das Aufraeumen bei einer
# fehlgeschlagenen Registrierung einen fremden Dienst.
WFS_BEFORE=$(dbq "SELECT coalesce(max(wfs_id),0) FROM mapbender.wfs")
WFS_OUT=$(dexec "cd /data/mapbender/tools && php -f registerOwsCli.php userId=1 guiId='$GUI' serviceType='wfs' serviceAccessUrl='$WFS_URL' >/dev/null 2>&1; echo \$?")
if [ "$WFS_OUT" = "0" ]; then
    ok "WFS registriert"
else
    bad "WFS-Registrierung fehlgeschlagen (Exit $WFS_OUT)"
    dexec "grep -E 'Fatal|Uncaught' /data/mapbender/log/php_error.log | tail -3" | sed 's/^/        /'
fi

WFS_ID=$(dbq "SELECT max(wfs_id) FROM mapbender.wfs WHERE wfs_id > ${WFS_BEFORE:-0}")
if [ -n "$WFS_ID" ]; then
    FT=$(dbq "SELECT count(*) FROM mapbender.wfs_featuretype WHERE fkey_wfs_id=$WFS_ID")
    EL=$(dbq "SELECT count(*) FROM mapbender.wfs_element WHERE fkey_featuretype_id IN (SELECT featuretype_id FROM mapbender.wfs_featuretype WHERE fkey_wfs_id=$WFS_ID)")
    [ "${FT:-0}" -gt 0 ] && ok "Featuretypes ausgewertet: $FT" || bad "keine Featuretypes"
    [ "${EL:-0}" -gt 0 ] && ok "Attribute ausgewertet: $EL"    || bad "keine Attribute"
fi

# -----------------------------------------------------------------------------
info "Abgeleitete Funktionen"

check_http() {
    local name="$1" url="$2" allow="${3:-200}"
    dexec ": > /data/mapbender/log/php_error.log"
    local code
    code=$(curl -s -o /tmp/ows_body -w '%{http_code}' --max-time 60 "$url")
    local fatal
    fatal=$(dexec "grep -cE 'Fatal error|Uncaught' /data/mapbender/log/php_error.log" | tr -d ' ')
    if [[ ",$allow," == *",$code,"* ]] && [ "${fatal:-0}" = "0" ]; then
        ok "$name (HTTP $code)"
    else
        bad "$name (HTTP $code, PHP-Fatals: ${fatal:-0})"
        [ "${fatal:-0}" != "0" ] && dexec "grep -E 'Fatal|Uncaught' /data/mapbender/log/php_error.log | tail -2" | sed 's/^/        /'
    fi
}

if [ -n "${WMS_ID:-}" ]; then
    LAYER_ID=$(dbq "SELECT min(layer_id) FROM mapbender.layer WHERE fkey_wms_id=$WMS_ID AND layer_parent <> ''")
    [ -z "$LAYER_ID" ] && LAYER_ID=$(dbq "SELECT min(layer_id) FROM mapbender.layer WHERE fkey_wms_id=$WMS_ID")

    check_http "Capabilities ueber Mapbender (wms.php)" \
        "$BASE/mapbender/php/wms.php?layer_id=$LAYER_ID&REQUEST=GetCapabilities&VERSION=1.1.1&SERVICE=WMS"
    check_http "Dienst-Metadaten (mod_showMetadata)" \
        "$BASE/mapbender/php/mod_showMetadata.php?resource=wms&languageCode=de&id=$WMS_ID"
    check_http "persistente URI /wms/$WMS_ID" "$BASE/wms/$WMS_ID" "200,302"
    check_http "persistente URI /layer/$LAYER_ID" "$BASE/layer/$LAYER_ID" "200,302"
    check_http "ISO-Metadaten (mod_dataISOMetadata)" \
        "$BASE/mapbender/php/mod_dataISOMetadata.php?outputFormat=iso19139&id=$WMS_ID" "200,404"
    check_http "Kartenvorschau (mod_showPreview)" \
        "$BASE/mapbender/php/mod_layerPreview.php?id=$LAYER_ID" "200,404"
fi

if [ -n "${WFS_ID:-}" ]; then
    FT_ID=$(dbq "SELECT min(featuretype_id) FROM mapbender.wfs_featuretype WHERE fkey_wfs_id=$WFS_ID")
    check_http "WFS-Metadaten (mod_showMetadata)" \
        "$BASE/mapbender/php/mod_showMetadata.php?resource=wfs&languageCode=de&id=$WFS_ID"
    check_http "WFS-Konfiguration (mod_showWfsConf)" \
        "$BASE/mapbender/php/mod_wfsConfSelect_server.php?featuretype_id=$FT_ID" "200,400,404"
fi

check_http "Suchschnittstelle (mod_callMetadata)" \
    "$BASE/mapbender/php/mod_callMetadata.php?outputFormat=json&resultTarget=web&searchText=Verwaltungsgebiete&maxResults=5"

# Der Statuscode allein sagt nichts: die Suche antwortet auch mit HTTP 200,
# wenn der Katalog leer ist. Genau das war der Fall — ein als root
# registrierter Dienst erscheint nie im Katalog, und die Momentaufnahme
# wms_search_table muss ausserdem aufgebaut sein (run-cron.sh all-matviews).
info "Katalog hat einen Bestand"
CAT_ROWS=$(dbq "SELECT count(*) FROM mapbender.wms_search_table")
if [ "${CAT_ROWS:-0}" -gt 0 ]; then
    ok "wms_search_table: $CAT_ROWS Zeilen"
else
    bad "wms_search_table ist leer — die Suche findet nichts"
    echo "        Ursachen: kein Dienst einer Registrierungsstelle zugeordnet," >&2
    echo "        Ueberwachung nicht gelaufen (run-cron.sh monitor) oder" >&2
    echo "        Momentaufnahme nicht aufgebaut (run-cron.sh all-matviews)" >&2
fi

TREFFER=$(curl -s -m 60 "$BASE/mapbender/php/mod_callMetadata.php?outputFormat=json&resultTarget=web&searchText=Verwaltungsgebiete&maxResults=5" \
          | python3 -c "import sys,json; print(json.load(sys.stdin).get('wms',{}).get('md',{}).get('nresults') or 0)" 2>/dev/null)
if [ "${TREFFER:-0}" -gt 0 ]; then
    ok "Suche liefert $TREFFER Treffer"
else
    bad "Suche liefert 0 Treffer trotz HTTP 200"
fi
check_http "Katalogsuche in Django" \
    "$BASE/search/search/?keywords=Verwaltungsgebiete&page=1" "200,302,400"
check_http "Autovervollstaendigung" \
    "$BASE/mapbender/geoportal/mod_getCatalogueKeywordSuggestion.php?searchText=verw&outputFormat=json" "200,400"
# Der Proxy ersetzt eine ungueltige Sitzungskennung durch eine neu angelegte
# und leitet darauf um — 302 ist hier das erwartete Verhalten.
check_http "OWS-Proxy-Einstieg" "$BASE/owsproxy/aaa/bbb" "200,302,400,403,404"

# -----------------------------------------------------------------------------
echo "=============================================================================="
printf " Ergebnis: %s bestanden, %s fehlgeschlagen\n" "$pass" "$fail"
echo "=============================================================================="
[ "$fail" -eq 0 ] || exit 1
