#!/bin/bash
# =============================================================================
#  Datenbank-Migration: Altinstanz -> Neuinstanz
#
#  Überträgt die Mapbender-Datenbank einer bestehenden GeoPortal.rlp-Installation
#  (Debian 11, PostgreSQL 13, PostGIS 3.1) auf den neuen Stand
#  (Debian 13, PostgreSQL 17, PostGIS 3.5).
#
#  Bewusst getrennt von der Anwendungsmigration (migrate-application.sh):
#  beide lassen sich unabhängig voneinander und zu verschiedenen Zeitpunkten
#  ausführen, und ein Fehlschlag des einen macht den anderen nicht zunichte.
#
#  Betriebsarten:
#     dump     nur einen Abzug der Altdatenbank erstellen
#     restore  einen vorhandenen Abzug einspielen
#     full     beides nacheinander (Vorgabe)
#     verify   nur prüfen, ohne etwas zu ändern
#
#  Aufruf:
#     migration/migrate-database.sh --help
# =============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

GREEN='\033[0;32m'; RED='\033[0;31m'; BLUE='\033[0;34m'; YELLOW='\033[0;33m'; NC='\033[0m'
step() { printf "${BLUE}==>${NC} %s\n" "$*"; }
ok()   { printf "${GREEN} ok${NC} %s\n" "$*"; }
warn() { printf "${YELLOW} !!${NC} %s\n" "$*"; }
fail() { printf "${RED}FEHLER${NC} %s\n" "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Datenbank-Migration GeoPortal.rlp — Altinstanz nach Neuinstanz

  migration/migrate-database.sh [Betriebsart] [Optionen]

Betriebsarten
  full        Abzug erstellen und einspielen (Vorgabe)
  dump        nur Abzug der Altdatenbank erstellen
  restore     nur einen vorhandenen Abzug einspielen
  verify      nur prüfen (ändert nichts)

Quelle (Altinstanz)
  --src-host HOST         Vorgabe: localhost
  --src-port PORT         Vorgabe: 5432
  --src-db NAME           Vorgabe: mapbender
  --src-user NUTZER       Vorgabe: postgres
  --src-password PASSWORT (oder Umgebungsvariable SRC_PGPASSWORD)
  --src-ssh BENUTZER@HOST Abzug per SSH auf dem entfernten Rechner erstellen
  --src-sudo              dort per "sudo -n -u <src-user>" (lokale Anmeldung
                          ohne Passwort; kein root-Login noetig)

Ziel (Neuinstanz)
  --dst-host HOST         Vorgabe: localhost
  --dst-port PORT         Vorgabe: 5432
  --dst-db NAME           Vorgabe: mapbender
  --dst-user NUTZER       Vorgabe: postgres
  --dst-password PASSWORT (oder Umgebungsvariable DST_PGPASSWORD)
  --dst-docker DIENST     Ziel ist ein Docker-Compose-Dienst (z.B. postgis)

Weiteres
  --dump-file DATEI       Pfad des Abzugs (Vorgabe: ./geoportal-<Datum>.dump)
  --app-user NUTZER       Anwendungsnutzer, dem die Objekte gehören sollen
                          (Vorgabe: mapbenderdbuser)
  --app-password PASSWORT Passwort fuer einen NEU angelegten Anwendungsnutzer
                          (oder APP_PGPASSWORD / SQL_PASSWORD aus der Umgebung)
  --without-logs          Protokolltabellen nur als Struktur uebernehmen (ohne
                          Daten). Verkuerzt die Ausfallzeit erheblich – sie machen
                          in gewachsenen Installationen oft >90 % aus. Die
                          Sequenzstaende werden gesichert, damit spaeter
                          nachgeladene Zeilen nicht mit neuen kollidieren.
  --exclude-data MUSTER   weitere Tabelle ohne Daten (pg_dump-Muster, mehrfach)
  --drop                  Zieldatenbank vorher leeren (VORSICHT)
  --yes                   Rückfragen überspringen

Beispiele
  # Alles in einem Schritt, Ziel ist der Docker-Stack
  migration/migrate-database.sh full \
      --src-host altserver.example.de --src-user postgres \
      --dst-docker postgis --drop

  # Nur Abzug auf dem Altserver ziehen
  migration/migrate-database.sh dump --src-ssh root@altserver.example.de

  # Ohne root-Login, ohne Protokolldaten (Umschalttermin)
  migration/migrate-database.sh dump --src-ssh admin@altserver --src-sudo --without-logs

  # Protokolldaten spaeter im laufenden Betrieb nachladen (Beispiel):
  #   ssh admin@altserver 'sudo -n -u postgres pg_dump -Fc --data-only \
  #       -t "*.mb_proxy_log" -t "*.mb_monitor" mapbender' > logs.dump
  #   pg_restore -h <ziel> -U postgres -d mapbender --data-only logs.dump
EOF
}

# --- Vorgaben ----------------------------------------------------------------
MODE="full"
SRC_HOST=localhost; SRC_PORT=5432; SRC_DB=mapbender; SRC_USER=postgres; SRC_SSH=""
DST_HOST=localhost; DST_PORT=5432; DST_DB=mapbender; DST_USER=postgres; DST_DOCKER=""
DUMP_FILE=""
SRC_SUDO=0
APP_USER=mapbenderdbuser
APP_PASSWORD="${APP_PGPASSWORD:-${SQL_PASSWORD:-}}"
WITHOUT_LOGS=0
EXCLUDE_DATA=()
# Protokoll- und Sitzungstabellen: wachsen unbegrenzt, werden fuer den Betrieb
# der Neuinstanz nicht gebraucht und lassen sich nachladen.
LOG_TABLES=("*.mb_proxy_log" "*.oaf_proxy_log" "*.mb_monitor" "*.si_log"
            "*.mb_log" "*.django_session")
DO_DROP=0
ASSUME_YES=0

case "${1:-}" in
    full|dump|restore|verify) MODE="$1"; shift ;;
    -h|--help) usage; exit 0 ;;
esac

while [ $# -gt 0 ]; do
    case "$1" in
        --src-host) SRC_HOST="$2"; shift 2 ;;
        --src-port) SRC_PORT="$2"; shift 2 ;;
        --src-db) SRC_DB="$2"; shift 2 ;;
        --src-user) SRC_USER="$2"; shift 2 ;;
        --src-password) SRC_PGPASSWORD="$2"; shift 2 ;;
        --src-ssh) SRC_SSH="$2"; shift 2 ;;
        --src-sudo) SRC_SUDO=1; shift ;;
        --app-password) APP_PASSWORD="$2"; shift 2 ;;
        --without-logs) WITHOUT_LOGS=1; shift ;;
        --exclude-data) EXCLUDE_DATA+=("$2"); shift 2 ;;
        --dst-host) DST_HOST="$2"; shift 2 ;;
        --dst-port) DST_PORT="$2"; shift 2 ;;
        --dst-db) DST_DB="$2"; shift 2 ;;
        --dst-user) DST_USER="$2"; shift 2 ;;
        --dst-password) DST_PGPASSWORD="$2"; shift 2 ;;
        --dst-docker) DST_DOCKER="$2"; shift 2 ;;
        --dump-file) DUMP_FILE="$2"; shift 2 ;;
        --app-user) APP_USER="$2"; shift 2 ;;
        --drop) DO_DROP=1; shift ;;
        --yes|-y) ASSUME_YES=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) fail "Unbekannte Option: $1  (--help für die Übersicht)" ;;
    esac
done

: "${SRC_PGPASSWORD:=}"
: "${DST_PGPASSWORD:=}"
[ -n "$DUMP_FILE" ] || DUMP_FILE="./geoportal-$(date +%Y%m%d-%H%M).dump"
[ "$WITHOUT_LOGS" = "1" ] && EXCLUDE_DATA+=("${LOG_TABLES[@]}")
SEQ_FILE="${DUMP_FILE%.dump}.sequences.sql"

# --- Zugriffshelfer ----------------------------------------------------------
# Das Ziel kann ein Docker-Dienst oder ein erreichbarer Host sein. Beide Wege
# werden hier vereinheitlicht, damit der Rest des Skripts gleich bleibt.
dst_psql() {
    if [ -n "$DST_DOCKER" ]; then
        docker compose exec -T "$DST_DOCKER" psql -U "$DST_USER" -d "$DST_DB" "$@"
    else
        PGPASSWORD="$DST_PGPASSWORD" psql -h "$DST_HOST" -p "$DST_PORT" -U "$DST_USER" -d "$DST_DB" "$@"
    fi
}
dst_psql_maint() {   # Verbindung auf die Wartungsdatenbank (zum Anlegen/Löschen)
    if [ -n "$DST_DOCKER" ]; then
        docker compose exec -T "$DST_DOCKER" psql -U "$DST_USER" -d postgres "$@"
    else
        PGPASSWORD="$DST_PGPASSWORD" psql -h "$DST_HOST" -p "$DST_PORT" -U "$DST_USER" -d postgres "$@"
    fi
}
dst_restore() {
    if [ -n "$DST_DOCKER" ]; then
        docker compose exec -T "$DST_DOCKER" pg_restore -U "$DST_USER" -d "$DST_DB" "$@"
    else
        PGPASSWORD="$DST_PGPASSWORD" pg_restore -h "$DST_HOST" -p "$DST_PORT" -U "$DST_USER" -d "$DST_DB" "$@"
    fi
}

confirm() {
    [ "$ASSUME_YES" = "1" ] && return 0
    printf "%s [j/N] " "$1"; read -r a
    case "$a" in j|J|y|Y) return 0 ;; *) return 1 ;; esac
}

# =============================================================================
#  Abzug erstellen
# =============================================================================
do_dump() {
    step "Abzug der Altdatenbank ${SRC_DB}@${SRC_HOST}:${SRC_PORT}"

    # --format=custom, damit beim Einspielen einzelne Objekte übersprungen
    # werden können und die Reihenfolge automatisch aufgelöst wird.
    #
    # --no-owner / --no-acl: die Eigentümer der Altinstanz heißen unter
    # Umständen anders. Die Rechte werden nach dem Einspielen ohnehin neu
    # gesetzt (Schritt "Eigentümer und Rechte").
    #
    # --exclude-schema: PostGIS und topology bringt die Zielinstallation selbst
    # mit — in neuerer Version. Ein Abzug der alten Funktionsdefinitionen würde
    # die neue Erweiterung überschreiben und PostGIS unbrauchbar machen.
    local args=(
        --format=custom --compress=6 --no-owner --no-acl
        --exclude-schema=topology
        --exclude-table=spatial_ref_sys
    )
    local pat
    for pat in "${EXCLUDE_DATA[@]}"; do args+=("--exclude-table-data=$pat"); done
    [ "${#EXCLUDE_DATA[@]}" -eq 0 ] || warn "ohne Daten: ${EXCLUDE_DATA[*]}"

    # Verbindung: mit --src-sudo lokal als Datenbanknutzer ueber den Socket
    # (peer-Anmeldung), sonst ueber TCP mit Passwort.
    local conn=(-p "$SRC_PORT" -U "$SRC_USER" "$SRC_DB")
    if [ "$SRC_SUDO" != "1" ] || [ "$SRC_HOST" != "localhost" ]; then
        conn=(-h "$SRC_HOST" "${conn[@]}")
    fi
    local remote_prefix="PGPASSWORD=$(printf '%q' "$SRC_PGPASSWORD")"
    [ "$SRC_SUDO" = "1" ] && remote_prefix="sudo -n -u $(printf '%q' "$SRC_USER")"

    # Sequenzstaende sichern, wenn Tabellendaten ausgelassen werden: die
    # Neuinstanz vergibt sonst IDs, die beim spaeteren Nachladen kollidieren.
    if [ "${#EXCLUDE_DATA[@]}" -gt 0 ]; then
        local seq_sql="SELECT format('SELECT setval(%L, GREATEST(%s, (SELECT last_value FROM %s)));', quote_ident(schemaname)||'.'||quote_ident(sequencename), last_value, quote_ident(schemaname)||'.'||quote_ident(sequencename)) FROM pg_sequences WHERE last_value IS NOT NULL"
        if [ -n "$SRC_SSH" ]; then
            # shellcheck disable=SC2029
            ssh "$SRC_SSH" "$remote_prefix psql -qAt $(printf '%q ' "${conn[@]}") -c $(printf '%q' "$seq_sql")" > "$SEQ_FILE" \
                || fail "Sequenzstaende konnten nicht gelesen werden"
        else
            local runas=(); [ "$SRC_SUDO" = "1" ] && runas=(sudo -n -u "$SRC_USER")
            PGPASSWORD="$SRC_PGPASSWORD" "${runas[@]}" psql -qAt "${conn[@]}" -c "$seq_sql" > "$SEQ_FILE" \
                || fail "Sequenzstaende konnten nicht gelesen werden"
        fi
        ok "$(grep -c setval "$SEQ_FILE") Sequenzstaende gesichert: $SEQ_FILE"
    fi

    if [ -n "$SRC_SSH" ]; then
        step "Abzug wird auf $SRC_SSH erzeugt"
        # shellcheck disable=SC2029
        ssh "$SRC_SSH" "$remote_prefix pg_dump $(printf '%q ' "${args[@]}" "${conn[@]}")" > "$DUMP_FILE" \
            || fail "pg_dump über SSH fehlgeschlagen"
    else
        args+=("${conn[@]}")
        local runas=(); [ "$SRC_SUDO" = "1" ] && runas=(sudo -n -u "$SRC_USER")
        PGPASSWORD="$SRC_PGPASSWORD" "${runas[@]}" pg_dump "${args[@]}" > "$DUMP_FILE" \
            || fail "pg_dump fehlgeschlagen"
    fi

    [ -s "$DUMP_FILE" ] || fail "Der Abzug ist leer: $DUMP_FILE"
    ok "Abzug erstellt: $DUMP_FILE ($(du -h "$DUMP_FILE" | cut -f1))"

    # Kurzer Inhaltsüberblick — fällt sofort auf, wenn die falsche Datenbank
    # erwischt wurde.
    local tables
    tables=$(pg_restore --list "$DUMP_FILE" 2>/dev/null | grep -c 'TABLE DATA' || echo 0)
    ok "$tables Tabellen mit Daten im Abzug"
}

# =============================================================================
#  Einspielen
# =============================================================================
do_restore() {
    [ -f "$DUMP_FILE" ] || fail "Abzug nicht gefunden: $DUMP_FILE"
    step "Einspielen nach ${DST_DB}@${DST_DOCKER:-$DST_HOST}"

    if [ "$DO_DROP" = "1" ]; then
        warn "Die Zieldatenbank '$DST_DB' wird VOLLSTAENDIG GELEERT."
        confirm "Wirklich fortfahren?" || fail "Abgebrochen"
        dst_psql_maint -c "DROP DATABASE IF EXISTS \"$DST_DB\"" >/dev/null 2>&1
        dst_psql_maint -c "CREATE DATABASE \"$DST_DB\" ENCODING 'UTF8' TEMPLATE template0" >/dev/null \
            || fail "Zieldatenbank konnte nicht angelegt werden"
        ok "Zieldatenbank neu angelegt"
    fi

    # --- PostGIS in der ZIEL-Version bereitstellen ---------------------------
    # Muss vor dem Einspielen geschehen: die Tabellen der Altinstanz enthalten
    # Spalten vom Typ "geometry", der ohne die Erweiterung nicht existiert.
    step "PostGIS und Schemata im Ziel bereitstellen"
    dst_psql >/dev/null 2>&1 <<'SQL'
CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS postgis_topology;
CREATE SCHEMA IF NOT EXISTS mapbender;
CREATE SCHEMA IF NOT EXISTS django;
SQL
    ok "PostGIS $(dst_psql -tAc 'SELECT postgis_lib_version()' 2>/dev/null | tr -d ' ')"

    # --- Kompatibilitätsschicht ----------------------------------------------
    # Mapbender 2.8 ruft Geometriefunktionen ohne ST_-Präfix auf. Die
    # Altinstallation bekam diese Namen über legacy.sql von PostGIS 2.x;
    # PostGIS 3.x liefert sie nicht mehr aus.
    step "PostGIS-Kompatibilitätsschicht einspielen"
    if [ -n "$DST_DOCKER" ]; then
        docker compose exec -T "$DST_DOCKER" psql -U "$DST_USER" -d "$DST_DB" \
            < "$REPO_DIR/scripts/sql/postgis-legacy-compat.sql" 2>&1 | grep -ai notice | head -2
    else
        PGPASSWORD="$DST_PGPASSWORD" psql -h "$DST_HOST" -p "$DST_PORT" -U "$DST_USER" -d "$DST_DB" \
            -f "$REPO_DIR/scripts/sql/postgis-legacy-compat.sql" 2>&1 | grep -ai notice | head -2
    fi

    # --- Rolle des Anwendungsnutzers ----------------------------------------
    step "Anwendungsnutzer '$APP_USER' sicherstellen"
    local role_exists
    role_exists=$(dst_psql -tAc "SELECT 1 FROM pg_roles WHERE rolname = '$APP_USER'" 2>/dev/null | tr -d ' ')
    if [ "$role_exists" = "1" ]; then
        ok "Rolle vorhanden (Passwort unveraendert)"
    elif [ -n "$APP_PASSWORD" ]; then
        # Passwort ueber psql-Variable, damit Sonderzeichen sicher gequotet werden
        printf "CREATE ROLE %s LOGIN PASSWORD :'pw';\n" "\"$APP_USER\"" \
            | dst_psql -v pw="$APP_PASSWORD" >/dev/null || fail "Rolle konnte nicht angelegt werden"
        ok "Rolle mit Passwort angelegt"
    else
        dst_psql -c "CREATE ROLE \"$APP_USER\" LOGIN" >/dev/null || fail "Rolle konnte nicht angelegt werden"
        warn "Rolle OHNE Passwort angelegt – die Anwendung kommt so nicht an die Datenbank."
        warn "Nachholen: ALTER ROLE \"$APP_USER\" PASSWORD '…';  (Wert wie SQL_PASSWORD)"
    fi

    # --- Daten einspielen ----------------------------------------------------
    # --no-owner: Eigentümer werden anschließend einheitlich gesetzt.
    # Ein Abzug einer gewachsenen Installation erzeugt beim Einspielen fast
    # immer einige Meldungen (bereits vorhandene Erweiterungen, Kommentare auf
    # Systemobjekten). Sie werden gesammelt und am Ende eingeordnet.
    step "Daten einspielen (das kann bei großen Beständen dauern)"
    local errlog; errlog=$(mktemp)
    # pg_restore bricht ohne "--exit-on-error" nicht beim ersten Problem ab —
    # das ist hier gewollt, weil ein Abzug aus einer gewachsenen Installation
    # praktisch immer einzelne Objekte enthaelt, die im Ziel schon existieren.
    # Ohne Dateiargument liest pg_restore von der Standardeingabe.
    if [ -n "$DST_DOCKER" ]; then
        docker compose exec -T "$DST_DOCKER" pg_restore -U "$DST_USER" -d "$DST_DB" \
            --no-owner --no-acl --verbose < "$DUMP_FILE" 2>"$errlog"
    else
        PGPASSWORD="$DST_PGPASSWORD" pg_restore -h "$DST_HOST" -p "$DST_PORT" -U "$DST_USER" \
            -d "$DST_DB" --no-owner --no-acl --verbose "$DUMP_FILE" 2>"$errlog"
    fi
    local rc=$?

    local benign='already exists|existiert bereits|must be owner|Eigentümer|extension "postgis"|multiple primary keys|mehrere Primär'
    local n_all n_bad
    n_all=$(grep -ciE '^pg_restore: (error|Fehler)' "$errlog" 2>/dev/null | tr -d ' ')
    n_bad=$(grep -aiE '^pg_restore: (error|Fehler)' "$errlog" 2>/dev/null | grep -avciE "$benign" | tr -d ' ')

    # Ein Abbruch VOR dem ersten Objekt bedeutet, dass gar nichts eingespielt
    # wurde — das muss auffallen und nicht als "erwartete Meldung" durchgehen.
    if [ "${rc:-1}" -ne 0 ] && [ "${n_all:-0}" -eq 0 ]; then
        warn "pg_restore endete mit Rueckgabewert $rc, ohne eine Meldung zu hinterlassen:"
        head -5 "$errlog" | sed 's/^/     /'
    fi
    if [ "${n_bad:-0}" -gt 0 ]; then
        warn "$n_bad unerwartete Meldungen beim Einspielen:"
        grep -aiE '^pg_restore: (error|Fehler)' "$errlog" | grep -avE "$benign" | head -10 | sed 's/^/     /'
    else
        ok "eingespielt (${n_all:-0} erwartete Meldungen, 0 unerwartete)"
    fi

    # Sofortige Plausibilitaetspruefung: wurde ueberhaupt etwas angelegt?
    local ntables
    ntables=$(dst_psql -tAc "SELECT count(*) FROM information_schema.tables WHERE table_schema='mapbender'" 2>/dev/null | tr -d ' ')
    if [ "${ntables:-0}" -lt 10 ]; then
        fail "Nach dem Einspielen stehen nur ${ntables:-0} Tabellen im Schema mapbender — der Abzug wurde nicht uebernommen. Vollstaendige Ausgabe: $errlog"
    fi
    ok "$ntables Tabellen im Schema mapbender"
    rm -f "$errlog"

    # --- Eigentümer und Rechte ----------------------------------------------
    step "Eigentümer und Rechte auf '$APP_USER' setzen"
    dst_psql >/dev/null 2>&1 <<SQL
DO \$\$
DECLARE r record;
BEGIN
    FOR r IN SELECT schemaname, tablename FROM pg_tables
              WHERE schemaname IN ('mapbender','django','public')
                AND tablename <> 'spatial_ref_sys' LOOP
        EXECUTE format('ALTER TABLE %I.%I OWNER TO %I', r.schemaname, r.tablename, '$APP_USER');
    END LOOP;
    FOR r IN SELECT sequence_schema, sequence_name FROM information_schema.sequences
              WHERE sequence_schema IN ('mapbender','django','public') LOOP
        EXECUTE format('ALTER SEQUENCE %I.%I OWNER TO %I', r.sequence_schema, r.sequence_name, '$APP_USER');
    END LOOP;
    FOR r IN SELECT table_schema, table_name FROM information_schema.views
              WHERE table_schema IN ('mapbender','django','public')
                AND table_name NOT LIKE 'geometry%' AND table_name NOT LIKE 'geography%' LOOP
        EXECUTE format('ALTER VIEW %I.%I OWNER TO %I', r.table_schema, r.table_name, '$APP_USER');
    END LOOP;
END
\$\$;
GRANT USAGE, CREATE ON SCHEMA mapbender, django, public TO "$APP_USER";
GRANT ALL PRIVILEGES ON ALL TABLES    IN SCHEMA mapbender, django, public TO "$APP_USER";
GRANT USAGE, SELECT ON ALL SEQUENCES  IN SCHEMA mapbender, django, public TO "$APP_USER";
SQL
    ok "Eigentümer gesetzt"

    # --- Suchpfad ------------------------------------------------------------
    dst_psql -c "ALTER DATABASE \"$DST_DB\" SET search_path TO mapbender,public,pg_catalog,topology" >/dev/null 2>&1
    ok "Suchpfad gesetzt"

    # --- Suchpfad der Funktionen (PostgreSQL 17) ----------------------------
    # Ab PostgreSQL 17 laufen REFRESH MATERIALIZED VIEW, CREATE INDEX und
    # ANALYZE mit dem festen Suchpfad "pg_catalog, pg_temp". Mapbender-
    # Funktionen sprechen Tabellen ohne Schema an (z.B. f_getmd_tou ->
    # md_termsofuse) und scheitern dann; search_application_view bleibt leer
    # – auch beim regelmaessigen Neuaufbau per Cron. Abhilfe: jeder Funktion
    # ohne eigenen Suchpfad einen festen geben. Unschaedlich fuer aeltere
    # Versionen.
    step "Suchpfad der Funktionen festlegen (PostgreSQL 17)"
    fix_function_search_path

    # --- Materialisierte Sichten -------------------------------------------
    # Der Suchkatalog liest aus materialisierten Sichten. Ein Abzug enthält sie
    # als Definition, aber ohne Inhalt.
    step "Materialisierte Sichten neu aufbauen"
    local mviews
    mviews=$(dst_psql -tAc "SELECT schemaname||'.'||matviewname FROM pg_matviews WHERE schemaname IN ('mapbender','public')" 2>/dev/null)
    if [ -n "$mviews" ]; then
        while read -r mv; do
            [ -z "$mv" ] && continue
            local out
            if out=$(dst_psql -v ON_ERROR_STOP=1 -c "REFRESH MATERIALIZED VIEW $mv" 2>&1); then
                ok "aktualisiert: $mv"
            else
                warn "konnte nicht aktualisiert werden: $mv"
                printf '%s\n' "$out" | grep -E 'ERROR|FEHLER|CONTEXT|KONTEXT' | head -3 | sed 's/^/       /'
            fi
        done <<< "$mviews"
    else
        warn "keine materialisierten Sichten gefunden"
    fi

    # --- Statistiken ---------------------------------------------------------
    step "Statistiken erneuern (ANALYZE)"
    dst_psql -c "ANALYZE" >/dev/null 2>&1
    ok "abgeschlossen"
}

# =============================================================================
#  Prüfen
# =============================================================================
do_verify() {
    step "Zieldatenbank prüfen"
    local problems=0

    local pg_ver postgis_ver
    pg_ver=$(dst_psql -tAc "SHOW server_version" 2>/dev/null | tr -d ' ')
    postgis_ver=$(dst_psql -tAc "SELECT postgis_lib_version()" 2>/dev/null | tr -d ' ')
    [ -n "$pg_ver" ] || fail "Zieldatenbank nicht erreichbar"
    ok "PostgreSQL $pg_ver · PostGIS ${postgis_ver:-FEHLT}"
    [ -n "$postgis_ver" ] || { warn "PostGIS fehlt"; problems=$((problems+1)); }

    # Pflichttabellen
    # Hinweis: Kartenzusammenstellungen liegen in mb_user_wmc, nicht in einer
    # Tabelle namens "wmc" — dieser Name existiert im Schema nicht.
    for t in mb_user mb_group gui gui_element wms layer wfs wfs_featuretype mb_user_wmc mb_metadata; do
        local n
        n=$(dst_psql -tAc "SELECT to_regclass('mapbender.$t') IS NOT NULL" 2>/dev/null | tr -d ' ')
        if [ "$n" != "t" ]; then
            warn "Tabelle mapbender.$t fehlt"
            problems=$((problems+1))
        fi
    done
    [ "$problems" -eq 0 ] && ok "alle Pflichttabellen vorhanden"

    # Kompatibilitätsschicht
    local compat
    compat=$(dst_psql -tAc "SELECT count(*) FROM pg_proc WHERE proname IN ('astext','transform','srid','ndims','multi','geomfromtext')" 2>/dev/null | tr -d ' ')
    if [ "${compat:-0}" -ge 5 ]; then
        ok "PostGIS-Kompatibilitätsschicht aktiv ($compat Altnamen)"
    else
        warn "PostGIS-Kompatibilitätsschicht fehlt — Mapbender wird Fehler werfen"
        problems=$((problems+1))
    fi

    # Bestandszahlen
    printf "\n  %-28s %s\n" "Objekt" "Anzahl"
    printf "  %-28s %s\n" "----------------------------" "------"
    for pair in "Nutzer:mb_user" "Gruppen:mb_group" "Oberflächen:gui" \
                "WMS:wms" "Layer:layer" "WFS:wfs" "Featuretypes:wfs_featuretype" \
                "Kartenzusammenstellungen:mb_user_wmc" "Metadatensätze:mb_metadata"; do
        local label="${pair%%:*}" tbl="${pair##*:}" cnt
        cnt=$(dst_psql -tAc "SELECT count(*) FROM mapbender.$tbl" 2>/dev/null | tr -d ' ')
        printf "  %-28s %s\n" "$label" "${cnt:-–}"
    done
    echo

    # Sequenzen — häufigste Fehlerquelle nach einer Migration: der Zähler steht
    # unter dem höchsten vergebenen Wert, das nächste INSERT bricht ab.
    step "Sequenzen prüfen"
    local seqfix
    seqfix=$(dst_psql -tAc "
        SELECT count(*) FROM (
          SELECT s.relname
            FROM pg_class s
            JOIN pg_depend d ON d.objid = s.oid AND d.deptype = 'a'
            JOIN pg_class t ON t.oid = d.refobjid
            JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum = d.refobjsubid
            JOIN pg_namespace n ON n.oid = t.relnamespace
           WHERE s.relkind = 'S' AND n.nspname = 'mapbender'
        ) x" 2>/dev/null | tr -d ' ')
    ok "${seqfix:-0} Sequenzen im Schema mapbender"

    if [ "$problems" -eq 0 ]; then
        ok "Prüfung ohne Beanstandung"
    else
        warn "$problems Punkte offen — bitte oben nachsehen"
        return 1
    fi
}

# =============================================================================
#  Suchpfad der Funktionen (siehe do_restore)
# =============================================================================
fix_function_search_path() {
    local n
    n=$(dst_psql -v ON_ERROR_STOP=1 -tA 2>&1 <<'SQL'
DO $$
DECLARE r record; n int := 0;
BEGIN
    FOR r IN
        SELECT p.oid::regprocedure AS sig
          FROM pg_proc p
          JOIN pg_namespace ns ON ns.oid = p.pronamespace
         WHERE ns.nspname = 'mapbender'
           AND p.prokind IN ('f','p')
           AND NOT EXISTS (SELECT 1 FROM unnest(coalesce(p.proconfig, '{}')) c
                            WHERE c LIKE 'search_path=%')
    LOOP
        EXECUTE format('ALTER FUNCTION %s SET search_path = mapbender, public', r.sig);
        n := n + 1;
    END LOOP;
    RAISE NOTICE 'fixed=%', n;
END
$$;
SQL
)
    if printf '%s' "$n" | grep -q 'fixed='; then
        ok "$(printf '%s' "$n" | sed -n 's/.*fixed=\([0-9]*\).*/\1/p') Funktionen mit festem Suchpfad"
    else
        warn "Suchpfad der Funktionen konnte nicht gesetzt werden:"
        printf '%s\n' "$n" | head -3 | sed 's/^/       /'
    fi
}

# =============================================================================
#  Sequenzstaende aus dem Abzug wiederherstellen (--without-logs)
# =============================================================================
restore_sequence_states() {
    [ -s "$SEQ_FILE" ] || return 0
    step "Gesicherte Sequenzstaende einspielen ($SEQ_FILE)"
    # GREATEST im Skript: nie hinter einen bereits hoeheren Stand zurueck
    if [ -n "$DST_DOCKER" ]; then
        docker compose exec -T "$DST_DOCKER" psql -q -U "$DST_USER" -d "$DST_DB" < "$SEQ_FILE" >/dev/null
    else
        dst_psql -q -f "$SEQ_FILE" >/dev/null
    fi && ok "$(grep -c setval "$SEQ_FILE") Sequenzen" || warn "Sequenzstaende konnten nicht gesetzt werden"
}

# =============================================================================
#  Sequenzen nachziehen
# =============================================================================
fix_sequences() {
    step "Sequenzzähler auf den höchsten vergebenen Wert setzen"
    # Nach pg_restore stehen die Zähler zwar meist korrekt, bei einem
    # datenweisen Import (COPY/INSERT) aber nicht. Ohne diesen Schritt
    # scheitert das nächste Anlegen eines Dienstes oder Nutzers mit einer
    # Verletzung des Primärschlüssels.
    dst_psql >/dev/null 2>&1 <<'SQL'
DO $$
DECLARE r record; maxval bigint;
BEGIN
    FOR r IN
        SELECT s.relname AS seq, t.relname AS tbl, a.attname AS col, n.nspname AS sch
          FROM pg_class s
          JOIN pg_depend d ON d.objid = s.oid AND d.deptype = 'a'
          JOIN pg_class t ON t.oid = d.refobjid
          JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum = d.refobjsubid
          JOIN pg_namespace n ON n.oid = t.relnamespace
         WHERE s.relkind = 'S' AND n.nspname IN ('mapbender','django')
    LOOP
        EXECUTE format('SELECT COALESCE(max(%I),0) FROM %I.%I', r.col, r.sch, r.tbl) INTO maxval;
        EXECUTE format('SELECT setval(%L, GREATEST(%s,1))', r.sch||'.'||r.seq, maxval);
    END LOOP;
END
$$;
SQL
    ok "Sequenzen nachgezogen"
}

# =============================================================================
echo "=============================================================================="
echo " Datenbank-Migration GeoPortal.rlp   (Betriebsart: $MODE)"
echo "=============================================================================="

case "$MODE" in
    dump)    do_dump ;;
    restore) do_restore; fix_sequences; restore_sequence_states; do_verify ;;
    full)    do_dump; do_restore; fix_sequences; restore_sequence_states; do_verify ;;
    verify)  do_verify ;;
    *)       usage; exit 1 ;;
esac

echo "=============================================================================="
ok "Betriebsart '$MODE' abgeschlossen"
cat <<EOF

Nächste Schritte:
  1. Django-Migrationen anwenden:
       docker compose exec portal python manage.py migrate
       (nativ: deploy/bare-metal/install.sh --skip-bootstrap … erledigt das)
  2. Anwendungsdaten übertragen:
       migration/migrate-application.sh --help
  3. Anschließend prüfen:
       python3 tests/functional_test.py
EOF
