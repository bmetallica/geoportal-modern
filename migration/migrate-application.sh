#!/bin/bash
# =============================================================================
#  Anwendungs-Migration: Altinstanz -> Neuinstanz
#
#  Überträgt alles, was NICHT in der Datenbank liegt: Konfiguration, Branding,
#  hochgeladene Dateien, zwischengespeicherte Kartenzusammenstellungen und
#  erzeugte Metadatendokumente.
#
#  Bewusst getrennt von migrate-database.sh. Die Datenbank ist der wertvolle,
#  aber leicht übertragbare Teil; die Dateiebene enthält gewachsene Anpassungen,
#  die man einzeln betrachten will.
#
#  Grundsatz: Konfigurationsdateien werden NICHT einfach kopiert. Die Vorlagen
#  haben sich geändert (neue Konstanten wie SERVERIP, korrigierte LOGIN-Zeile),
#  und eine alte mapbender.conf würde die Korrekturen wieder zunichtemachen.
#  Stattdessen werden die abweichenden Werte herausgezogen und als Vorschlag
#  für die .env ausgegeben.
#
#  Aufruf:  migration/migrate-application.sh --help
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
Anwendungs-Migration GeoPortal.rlp — Altinstanz nach Neuinstanz

  migration/migrate-application.sh [Betriebsart] [Optionen]

Betriebsarten
  analyze     Altinstanz untersuchen, Abweichungen zeigen (ändert nichts)
  collect     übertragbare Dateien einsammeln (in ein Archiv)
  apply       eingesammelte Dateien in die Neuinstanz übernehmen
  full        analyze + collect + apply

Quelle
  --src PFAD              Wurzel der Altinstallation (mit mapbender/ und
                          GeoPortal.rlp/ darunter), Vorgabe: /data
  --src-ssh BENUTZER@HOST Altinstanz liegt auf einem anderen Rechner
  --custom-files DATEI    Liste zusätzlicher Dateien (eine je Zeile),
                          entspricht custom_files.txt der Altinstallation

Ziel
  --dst PFAD              Wurzel der Neuinstallation, Vorgabe: ./app
  --dst-docker DIENST     Ziel ist ein Docker-Compose-Dienst (z.B. portal)

Weiteres
  --archive DATEI         Pfad des Archivs (Vorgabe: ./geoportal-dateien-<Datum>.tar.gz)
  --with-tmp              auch tmp/ übernehmen (Zwischenspeicher, meist unnötig)
  --yes                   Rückfragen überspringen

Beispiele
  # Erst ansehen, was sich unterscheidet
  migration/migrate-application.sh analyze --src-ssh root@altserver:/data

  # Einsammeln und in den laufenden Container übernehmen
  migration/migrate-application.sh full \
      --src-ssh root@altserver:/data --dst-docker portal
EOF
}

MODE="full"
SRC="/data"; SRC_SSH=""; DST="$REPO_DIR/app"; DST_DOCKER=""
ARCHIVE=""; CUSTOM_FILES=""; WITH_TMP=0; ASSUME_YES=0

case "${1:-}" in
    analyze|collect|apply|full) MODE="$1"; shift ;;
    -h|--help) usage; exit 0 ;;
esac

while [ $# -gt 0 ]; do
    case "$1" in
        --src) SRC="$2"; shift 2 ;;
        --src-ssh) SRC_SSH="${2%%:*}"; [ "${2#*:}" != "$2" ] && SRC="${2#*:}"; shift 2 ;;
        --dst) DST="$2"; shift 2 ;;
        --dst-docker) DST_DOCKER="$2"; shift 2 ;;
        --archive) ARCHIVE="$2"; shift 2 ;;
        --custom-files) CUSTOM_FILES="$2"; shift 2 ;;
        --with-tmp) WITH_TMP=1; shift ;;
        --yes|-y) ASSUME_YES=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) fail "Unbekannte Option: $1  (--help für die Übersicht)" ;;
    esac
done

[ -n "$ARCHIVE" ] || ARCHIVE="./geoportal-dateien-$(date +%Y%m%d-%H%M).tar.gz"

# Auf der Quelle ausführen — lokal oder über SSH.
src_run() {
    if [ -n "$SRC_SSH" ]; then ssh "$SRC_SSH" "$1"; else bash -c "$1"; fi
}
src_exists() { src_run "[ -e '$1' ]" 2>/dev/null; }

confirm() {
    [ "$ASSUME_YES" = "1" ] && return 0
    printf "%s [j/N] " "$1"; read -r a
    case "$a" in j|J|y|Y) return 0 ;; *) return 1 ;; esac
}

# -----------------------------------------------------------------------------
#  Was übernommen wird — und was bewusst nicht
# -----------------------------------------------------------------------------
# Übernommen: alles, was der Betreiber selbst erzeugt oder angepasst hat.
COLLECT_PATHS=(
    "mapbender/http/geoportal"          # Branding, Logos, Vorschaubilder, News
    "mapbender/http/img/custom"         # eigene Symbole
    "mapbender/conf"                    # Konfiguration (nur zur AUSWERTUNG, s.u.)
    "mapbender/metadata"                # erzeugte ISO-Metadatendokumente
    "mapbender/http/tmp/wmc"            # gespeicherte Kartenzusammenstellungen
    "GeoPortal.rlp/templates"           # überschriebene Vorlagen
    "GeoPortal.rlp/useroperations/static/useroperations/images"  # Logos
    "GeoPortal.rlp/useroperations/static/useroperations/css"     # Farbschema
)

# NICHT übernommen und warum:
#   mapbender/http, mapbender/lib, mapbender/core   -> Programmcode; die neue
#       Fassung enthält die PHP-8-Anpassungen. Ein Rückkopieren würde sie
#       zunichtemachen.
#   mapbender/conf/*.conf   -> siehe Analyse: Werte werden ausgelesen, die
#       Dateien selbst nicht übernommen (neue Konstanten fehlen dort).
#   GeoPortal.rlp/Geoportal/settings.py -> Einstellungen kommen jetzt aus .env
#   sessions/               -> flüchtig
#   log/                    -> Protokolle

# =============================================================================
#  Analyse
# =============================================================================
do_analyze() {
    step "Altinstallation unter ${SRC_SSH:+$SRC_SSH:}$SRC untersuchen"

    src_exists "$SRC/mapbender" || fail "Kein mapbender/ unter $SRC gefunden"
    ok "Mapbender gefunden"
    src_exists "$SRC/GeoPortal.rlp" && ok "GeoPortal.rlp gefunden" \
        || warn "GeoPortal.rlp nicht gefunden — nur Mapbender wird betrachtet"

    echo
    step "Umfang der zu übernehmenden Verzeichnisse"
    for p in "${COLLECT_PATHS[@]}"; do
        if src_exists "$SRC/$p"; then
            local size files
            size=$(src_run "du -sh '$SRC/$p' 2>/dev/null | cut -f1")
            files=$(src_run "find '$SRC/$p' -type f 2>/dev/null | wc -l")
            printf "  %-58s %6s  %s Dateien\n" "$p" "${size:-?}" "${files:-?}"
        else
            printf "  %-58s %s\n" "$p" "(nicht vorhanden)"
        fi
    done

    # -------------------------------------------------------------------------
    echo
    step "Abweichende Einstellungen in der alten mapbender.conf"
    echo "  Diese Werte gehören in die .env der Neuinstallation."
    echo
    local conf="$SRC/mapbender/conf/mapbender.conf"
    if src_exists "$conf"; then
        # Bewusst nur sed und eine Schleife: die Quelle kann ein entfernter
        # Rechner mit minimaler Ausstattung sein, und match() mit drittem
        # Argument ist eine gawk-Erweiterung, die Debian nicht mitbringt.
        local seen=""
        # sed liefert "KONSTANTE=WERT", eine Zeile je Treffer.
        while IFS='=' read -r key val; do
            [ -n "$key" ] || continue
            local envname=""
            case "$key" in
                DBSERVER)                envname=SQL_HOST ;;
                PORT)                    envname=SQL_PORT ;;
                DB)                      envname=SQL_DATABASE ;;
                OWNER)                   envname=SQL_USER ;;
                PW)                      envname=SQL_PASSWORD ;;
                SESSION_NAME)            envname=SESSION_NAME ;;
                ANONYMOUS_USER)          envname=MB_GUEST_USER_ID ;;
                ANONYMOUS_GROUP)         envname=MB_GUEST_GROUP_ID ;;
                REGISTRATING_GROUP)      envname=MB_SUBADMIN_GROUP_ID ;;
                PUBLIC_USER_DEFAULT_GUI) envname=DEFAULT_GUI ;;
                HOSTNAME_WHITELIST)      envname=HOSTNAME_WHITELIST ;;
                CONNECTION_PROXY)        envname=MB_HTTP_PROXY_HOST ;;
                CONNECTION_PORT)         envname=MB_HTTP_PROXY_PORT ;;
                MEMCACHED_IP)            envname=MEMCACHED_HOST ;;
                MEMCACHED_PORT)          envname=MEMCACHED_PORT ;;
                SERVERIP)                envname=MB_SERVER_IP ;;
                SERVERNAME)              envname=MB_SERVER_NAME ;;
                *) continue ;;
            esac
            # Leere Werte weglassen: sie bedeuten "Vorgabe verwenden" und
            # wuerden in der .env nur Verwirrung stiften.
            [ -n "$val" ] || continue
            # Jede Zielvariable nur einmal ausgeben (ANONYMOUS_USER und
            # PUBLIC_USER zeigen beide auf MB_GUEST_USER_ID).
            case " $seen " in *" $envname "*) continue ;; esac
            seen="$seen $envname"
            printf "    %s=%s\n" "$envname" "$val"
        done < <(src_run "sed -n 's/^define(\"\([A-Za-z_]*\)\"[[:space:]]*,[[:space:]]*\"\([^\"]*\)\".*/\\1=\\2/p' '$conf'" 2>/dev/null)
    else
        warn "mapbender.conf nicht gefunden unter $conf"
    fi

    # -------------------------------------------------------------------------
    echo
    step "Alte Django-Einstellungen"
    local dj="$SRC/GeoPortal.rlp/Geoportal/settings.py"
    if src_exists "$dj"; then
        src_run "grep -E '^(HOSTNAME|HTTP_OR_SSL|DEFAULT_GUI|MODERN_GUI|EMAIL_HOST|DEFAULT_FROM_EMAIL|ROOT_EMAIL_ADDRESS|INSPIRE_ATOM_DIR|INSPIRE_ATOM_ALIAS|TWITTER_NAME|INTERNAL_PAGES_CATEGORY) *=' '$dj' 2>/dev/null" \
            | sed 's/^/    /'
    else
        warn "settings.py nicht gefunden"
    fi

    # -------------------------------------------------------------------------
    echo
    step "Eigene Anpassungen am Programmcode aufspüren"
    echo "  Dateien, die gegenüber dem Auslieferungsstand geändert wurden,"
    echo "  müssen von Hand nachgezogen werden — sie enthalten NICHT die"
    echo "  PHP-8-Anpassungen."
    echo
    if [ -n "$CUSTOM_FILES" ] && [ -f "$CUSTOM_FILES" ]; then
        while read -r f; do
            [ -z "$f" ] && continue
            src_exists "$f" && printf "    %s\n" "$f" || printf "    %s  (nicht vorhanden)\n" "$f"
        done < "$CUSTOM_FILES"
    elif src_exists "$SRC/custom_files.txt"; then
        ok "custom_files.txt in der Altinstallation gefunden:"
        src_run "cat '$SRC/custom_files.txt'" | sed 's/^/    /'
    else
        warn "keine custom_files.txt gefunden — bitte selbst prüfen, ob am"
        warn "Programmcode Anpassungen vorgenommen wurden"
    fi

    echo
    step "MediaWiki"
    if src_exists "/etc/mediawiki/LocalSettings.php"; then
        ok "LocalSettings.php gefunden — Wiki-Inhalte separat sichern:"
        echo "      mysqldump -u root -p <wiki-datenbank> > wiki.sql"
        echo "      tar czf wiki-images.tar.gz /var/lib/mediawiki/images"
    else
        warn "kein MediaWiki unter /etc/mediawiki gefunden"
    fi
}

# =============================================================================
#  Einsammeln
# =============================================================================
do_collect() {
    step "Dateien einsammeln nach $ARCHIVE"

    local paths=()
    for p in "${COLLECT_PATHS[@]}"; do
        src_exists "$SRC/$p" && paths+=("$p")
    done
    [ "${#paths[@]}" -gt 0 ] || fail "Nichts zu übernehmen gefunden"

    local excludes="--exclude=*.log --exclude=sess_* --exclude=.git"
    [ "$WITH_TMP" = "1" ] || excludes="$excludes --exclude=http/tmp/ramdisk"

    if [ -n "$SRC_SSH" ]; then
        # shellcheck disable=SC2029
        ssh "$SRC_SSH" "tar czf - -C '$SRC' $excludes ${paths[*]}" > "$ARCHIVE" \
            || fail "Einsammeln über SSH fehlgeschlagen"
    else
        # shellcheck disable=SC2086
        tar czf "$ARCHIVE" -C "$SRC" $excludes "${paths[@]}" \
            || fail "Einsammeln fehlgeschlagen"
    fi

    [ -s "$ARCHIVE" ] || fail "Das Archiv ist leer"
    ok "Archiv erstellt: $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"
    ok "$(tar tzf "$ARCHIVE" | wc -l) Einträge"
}

# =============================================================================
#  Übernehmen
# =============================================================================
do_apply() {
    [ -f "$ARCHIVE" ] || fail "Archiv nicht gefunden: $ARCHIVE"
    step "Dateien in die Neuinstallation übernehmen"

    warn "Die folgenden Verzeichnisse werden ERGAENZT bzw. UEBERSCHRIEBEN:"
    printf "    %s\n" "${COLLECT_PATHS[@]}"
    confirm "Fortfahren?" || fail "Abgebrochen"

    local tmpdir; tmpdir=$(mktemp -d)
    tar xzf "$ARCHIVE" -C "$tmpdir" || fail "Archiv konnte nicht entpackt werden"

    # -------------------------------------------------------------------------
    # Konfiguration NICHT einfach überschreiben.
    #
    # Die neuen -dist-Vorlagen enthalten Korrekturen (LOGIN ohne festes https,
    # SERVERIP/SERVERNAME als Konstanten, entschärfte doppelte Definition).
    # Eine alte mapbender.conf zurückzuspielen würde diese Korrekturen
    # rückgängig machen und die Installation wieder kaputt machen.
    # -------------------------------------------------------------------------
    if [ -d "$tmpdir/mapbender/conf" ]; then
        mkdir -p "$REPO_DIR/migration/alte-konfiguration"
        cp -a "$tmpdir/mapbender/conf/." "$REPO_DIR/migration/alte-konfiguration/" 2>/dev/null
        rm -rf "$tmpdir/mapbender/conf"
        ok "alte Konfiguration zum Nachschlagen abgelegt unter migration/alte-konfiguration/"
        warn "sie wird bewusst NICHT eingespielt — die Werte gehören in die .env"
        warn "(migration/migrate-application.sh analyze zeigt die Zuordnung)"
    fi

    # Fachliche Konfigurationsdateien ohne Programmbezug dürfen übernommen werden.
    for f in excludeFromMonitoring.json excludeHarvestMetadataUrls.json \
             hvd_cats.json inspire_legislation.json remoteCsw.json \
             attributeCategories-Schema.json geoJsonDefaultStyle.json; do
        if [ -f "$REPO_DIR/migration/alte-konfiguration/$f" ]; then
            cp -a "$REPO_DIR/migration/alte-konfiguration/$f" "$DST/mapbender/conf/$f"
            ok "übernommen: conf/$f (reine Fachdaten)"
        fi
    done

    # -------------------------------------------------------------------------
    # Dateiebene übernehmen
    # -------------------------------------------------------------------------
    local applied=0
    for p in mapbender GeoPortal.rlp; do
        [ -d "$tmpdir/$p" ] || continue
        local target
        case "$p" in
            mapbender)     target="$DST/mapbender" ;;
            GeoPortal.rlp) target="$DST/geoportal" ;;
        esac
        [ -d "$target" ] || { warn "Ziel fehlt: $target"; continue; }
        cp -a "$tmpdir/$p/." "$target/" && applied=$((applied+1))
        ok "übernommen: $p -> $target"
    done
    rm -rf "$tmpdir"

    # -------------------------------------------------------------------------
    # In den Container spiegeln und Rechte richten
    # -------------------------------------------------------------------------
    if [ -n "$DST_DOCKER" ]; then
        step "Rechte im Container richten"
        docker compose exec -T "$DST_DOCKER" bash -c '
            chown -R www-data:www-data /data/mapbender/http/geoportal \
                                       /data/mapbender/metadata \
                                       /data/mapbender/http/tmp 2>/dev/null || true' \
            && ok "Rechte gesetzt"

        step "Statische Dateien neu einsammeln"
        docker compose exec -T "$DST_DOCKER" bash -c \
            'cd /data/GeoPortal.rlp && python manage.py collectstatic --noinput >/dev/null 2>&1' \
            && ok "collectstatic ausgeführt" || warn "collectstatic meldete Probleme"
    fi

    ok "$applied Bereiche übernommen"
}

# =============================================================================
echo "=============================================================================="
echo " Anwendungs-Migration GeoPortal.rlp   (Betriebsart: $MODE)"
echo "=============================================================================="

case "$MODE" in
    analyze) do_analyze ;;
    collect) do_collect ;;
    apply)   do_apply ;;
    full)    do_analyze; echo; do_collect; echo; do_apply ;;
    *)       usage; exit 1 ;;
esac

echo "=============================================================================="
ok "Betriebsart '$MODE' abgeschlossen"
cat <<EOF

Nächste Schritte:
  1. Die unter "Abweichende Einstellungen" genannten Werte in die .env eintragen
  2. Konfiguration neu erzeugen:
       docker compose exec portal bash -c 'MB_FORCE_CONFIG=1 /opt/geoportal/scripts/render-config.sh'
       docker compose restart portal
  3. Prüfen:
       python3 tests/functional_test.py
EOF
