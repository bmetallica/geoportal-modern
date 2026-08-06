#!/bin/bash
# =============================================================================
#  Aktualisierung auf demselben Server (native Installation, ohne Docker)
#
#  Gedacht für den Fall, dass Anwendung und Datenbank auf EINEM Rechner liegen
#  und dieser Rechner mitsamt Betriebssystem angehoben wird:
#
#      Debian 11 · PostgreSQL 13 · PHP 7.4   →   Debian 13 · PostgreSQL 17 · PHP 8.4
#                                            oder  Debian 12 · PostgreSQL 15 · PHP 8.2
#
#  Die Aktualisierung läuft in zwei Phasen um das Debian-Upgrade herum, weil
#  das Upgrade die Datenbank UND den PHP-Stapel austauscht. Zwischen den
#  Phasen liegt der Neustart des Rechners.
#
#      1.  upgrade-inplace.sh prepare      auf dem ALTEN System
#          -> sichert Datenbank, Dateien und Konfiguration nach
#             /var/backups/geoportal-upgrade
#
#      2.  Debian-Upgrade durchführen (apt full-upgrade / Release-Wechsel)
#          -> danach ist PostgreSQL neu, der alte Cluster liegt noch da
#
#      3.  upgrade-inplace.sh finish       auf dem NEUEN System
#          -> installiert die neue Anwendung, spielt die Sicherung ein,
#             ergänzt Fehlendes und prüft das Ergebnis
#
#  Warum nicht in einem Rutsch? Weil zwischen "prepare" und "finish" der
#  Rechner neu startet und sich die Paketwelt komplett austauscht. Ein Skript,
#  das das überleben will, müsste sich selbst wieder aufrufen — das ist
#  fehleranfälliger als zwei klar getrennte Aufrufe.
#
#  Der Abzug bleibt nach "finish" liegen. Er ist der Rückweg.
#
#  Aufruf:  migration/upgrade-inplace.sh --help
# =============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

GREEN='\033[0;32m'; RED='\033[0;31m'; BLUE='\033[0;34m'; YELLOW='\033[0;33m'; NC='\033[0m'
step() { printf "${BLUE}==>${NC} %s\n" "$*"; }
ok()   { printf "${GREEN} ok${NC} %s\n" "$*"; }
warn() { printf "${YELLOW} !!${NC} %s\n" "$*"; }
fail() { printf "${RED}FEHLER${NC} %s\n" "$*" >&2; exit 1; }

BACKUP_DIR=/var/backups/geoportal-upgrade
SRC_ROOT=/data
DB_NAME=mapbender
DB_SUPERUSER=postgres
APP_USER=mapbenderdbuser
ENV_FILE=/etc/geoportal/geoportal.env
ASSUME_YES=0
KEEP_SERVICES=0
# all = Anwendung und Datenbank auf diesem Rechner (Regelfall)
# db  = nur der Datenbankteil   } fuer getrennte Rechner: auf jedem Rechner
# app = nur der Anwendungsteil  } mit der passenden Rolle aufrufen
ROLE=all

usage() {
    cat <<'EOF'
Aktualisierung auf demselben Server (native Installation)

  migration/upgrade-inplace.sh <phase> [Optionen]

Phasen
  prepare     auf dem ALTEN System, VOR dem Debian-Upgrade:
              Datenbank sichern, Dateien sichern, Konfiguration auslesen
  finish      auf dem NEUEN System, NACH dem Debian-Upgrade:
              Anwendung installieren, Sicherung einspielen, prüfen
  verify      nur prüfen, ob das Ergebnis stimmig ist (ändert nichts)

Optionen
  --backup-dir PFAD    Ablage der Sicherung (Vorgabe: /var/backups/geoportal-upgrade)
  --src PFAD           Wurzel der Altinstallation (Vorgabe: /data)
  --db NAME            Datenbankname (Vorgabe: mapbender)
  --db-superuser NAME  Datenbank-Superuser (Vorgabe: postgres)
  --app-user NAME      Anwendungsnutzer der Datenbank (Vorgabe: mapbenderdbuser)
  --env DATEI          Umgebungsdatei (Vorgabe: /etc/geoportal/geoportal.env)
  --keep-services      Dienste bei "prepare" NICHT anhalten (Abzug kann dann
                       inkonsistent sein — nur für Trockenläufe)
  --role ROLLE         all (Vorgabe) | db | app
                       Bei getrennten Rechnern auf jedem Rechner mit der
                       passenden Rolle aufrufen. Reihenfolge bei "finish":
                       erst der Datenbankrechner, dann der Anwendungsrechner.
  --yes                Rückfragen überspringen

Ablauf im Ganzen

  # 1. auf Debian 11, altes GeoPortal läuft
  migration/upgrade-inplace.sh prepare

  # 2. Betriebssystem anheben (Beispiel 11 -> 12 -> 13, jeweils einzeln!)
  sed -i 's/bullseye/bookworm/g' /etc/apt/sources.list
  apt update && apt full-upgrade && reboot
  #    ... danach dasselbe nach trixie

  # 3. auf Debian 13
  migration/upgrade-inplace.sh finish
EOF
}

PHASE="${1:-}"
case "$PHASE" in
    prepare|finish|verify) shift ;;
    -h|--help|"") usage; exit 0 ;;
    *) fail "Unbekannte Phase: $PHASE  (--help für die Übersicht)" ;;
esac

while [ $# -gt 0 ]; do
    case "$1" in
        --backup-dir) BACKUP_DIR="$2"; shift 2 ;;
        --src) SRC_ROOT="$2"; shift 2 ;;
        --db) DB_NAME="$2"; shift 2 ;;
        --db-superuser) DB_SUPERUSER="$2"; shift 2 ;;
        --app-user) APP_USER="$2"; shift 2 ;;
        --env) ENV_FILE="$2"; shift 2 ;;
        --keep-services) KEEP_SERVICES=1; shift ;;
        --role) ROLE="$2"; shift 2 ;;
        --yes|-y) ASSUME_YES=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) fail "Unbekannte Option: $1" ;;
    esac
done

[ "$(id -u)" -eq 0 ] || fail "Bitte als root ausführen."
case "$ROLE" in all|db|app) ;; *) fail "Unbekannte Rolle: $ROLE (all|db|app)" ;; esac
macht_db()  { [ "$ROLE" = all ] || [ "$ROLE" = db ]; }
macht_app() { [ "$ROLE" = all ] || [ "$ROLE" = app ]; }

frage() {
    [ "$ASSUME_YES" -eq 1 ] && return 0
    printf "%s [j/N] " "$1"; read -r a; [ "$a" = "j" ] || [ "$a" = "J" ]
}

als_postgres() { su - "$DB_SUPERUSER" -c "$1"; }

DUMP_FILE="$BACKUP_DIR/mapbender.dump"
FILES_ARCHIVE="$BACKUP_DIR/dateien.tar.gz"
INFO_FILE="$BACKUP_DIR/altstand.txt"
ENV_VORSCHLAG="$BACKUP_DIR/geoportal.env.vorschlag"

# =============================================================================
#  Phase 1 — auf dem alten System
# =============================================================================
phase_prepare() {
    printf "${BLUE}=====================================================${NC}\n"
    printf " Phase 1: Sicherung auf dem Altsystem\n"
    printf "${BLUE}=====================================================${NC}\n"

    printf "     Rolle: %s\n" "$ROLE"
    macht_db  && { command -v pg_dump >/dev/null \
        || fail "pg_dump nicht gefunden — laeuft PostgreSQL auf diesem Rechner? (--role app?)"; }
    macht_app && { [ -d "$SRC_ROOT/mapbender" ] \
        || fail "$SRC_ROOT/mapbender nicht gefunden (--src setzen, oder --role db?)"; }

    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"

    # ---------------------------------------------------------------- Bestand
    step "Bestand aufnehmen"
    {
        echo "# Aufgenommen am $(date -Is) auf $(hostname)"
        echo "debian_version=$(cat /etc/debian_version 2>/dev/null)"
        echo "php_version=$(php -r 'echo PHP_VERSION;' 2>/dev/null)"
        echo "postgres_version=$(als_postgres 'psql -tAc "SHOW server_version"' 2>/dev/null | tr -d ' ')"
        echo "postgis_version=$(als_postgres "psql -d $DB_NAME -tAc \"SELECT postgis_version()\"" 2>/dev/null | tr -d ' ')"
        echo "src_root=$SRC_ROOT"
        echo "db_name=$DB_NAME"
        echo "# Tabellen und Zeilen (Anhaltspunkt für die Prüfung nach dem Einspielen)"
        for t in wms layer wfs wfs_featuretype wmc mb_user mb_group gui gui_wms; do
            n=$(als_postgres "psql -d $DB_NAME -tAc 'SELECT count(*) FROM $t'" 2>/dev/null | tr -d ' ')
            echo "rows_${t}=${n:-?}"
        done
    } > "$INFO_FILE"
    sed 's/^/     /' "$INFO_FILE"
    ok "Bestand in $INFO_FILE"

    # -------------------------------------------------- Konfiguration auslesen
    step "Konfiguration der Altinstallation auslesen"
    if [ -x "$SCRIPT_DIR/migrate-application.sh" ]; then
        "$SCRIPT_DIR/migrate-application.sh" analyze --src "$SRC_ROOT" \
            > "$BACKUP_DIR/konfigurations-analyse.txt" 2>&1 \
            && ok "Analyse in $BACKUP_DIR/konfigurations-analyse.txt" \
            || warn "Analyse meldete Probleme (siehe Datei)"
    fi
    # Die Werte, die in die neue .env gehören, direkt mitschreiben.
    if [ -f "$SRC_ROOT/mapbender/conf/mapbender.conf" ]; then
        {
            echo "# Vorschlag, erzeugt aus der alten mapbender.conf."
            echo "# Vor dem Einsatz mit .env.example abgleichen!"
            grep -oP 'define\("(SESSION_NAME|DBNAME|DBUSER|DBSERVER|DBPORT)"\s*,\s*"\K[^"]*' \
                "$SRC_ROOT/mapbender/conf/mapbender.conf" 2>/dev/null \
                | paste -d= <(echo -e "SESSION_NAME\nSQL_DATABASE\nSQL_USER\nSQL_HOST\nSQL_PORT") - 2>/dev/null
        } > "$ENV_VORSCHLAG"
        ok "Vorschlag für die .env in $ENV_VORSCHLAG"
    fi

    # ------------------------------------------------------- Dienste anhalten
    if [ "$KEEP_SERVICES" -eq 0 ]; then
        step "Dienste anhalten, damit der Abzug in sich stimmt"
        for d in apache2 geoportal-gunicorn; do
            systemctl is-active --quiet "$d" 2>/dev/null && systemctl stop "$d" \
                && ok "$d angehalten" || true
        done
    else
        warn "Dienste laufen weiter (--keep-services) — der Abzug kann inkonsistent sein"
    fi

    # ------------------------------------------------------------- Datenbank
    if macht_db; then
    step "Datenbank sichern"
    # Eigenes Format: pg_restore einer neueren Version liest es. Als Klartext
    # wäre es zwar lesbarer, aber deutlich größer und langsamer einzuspielen.
    if als_postgres "pg_dump --format=custom --encoding=UTF8 --no-owner --no-privileges \
                     --file='$DUMP_FILE.tmp' '$DB_NAME'"; then
        mv "$DUMP_FILE.tmp" "$DUMP_FILE"
        ok "Abzug: $DUMP_FILE ($(du -h "$DUMP_FILE" | cut -f1))"
    else
        fail "pg_dump fehlgeschlagen"
    fi
    # Rollen getrennt sichern: sie hängen am Cluster, nicht an der Datenbank,
    # und ein Release-Wechsel legt einen neuen Cluster an.
    als_postgres "pg_dumpall --roles-only" > "$BACKUP_DIR/rollen.sql" 2>/dev/null \
        && ok "Rollen: $BACKUP_DIR/rollen.sql" || warn "Rollen konnten nicht gesichert werden"
    fi

    # --------------------------------------------------------------- Dateien
    if macht_app; then
    step "Dateiebene sichern"
    # Nur das, was nicht aus dem Repository kommt: Konfiguration, Branding,
    # Hochgeladenes, erzeugte Metadaten. tmp/ bleibt bewusst draußen.
    tar czf "$FILES_ARCHIVE" \
        --exclude="*/http/tmp/*" --exclude="*/tools/tmp/*" --exclude="*/log/*" \
        -C "$(dirname "$SRC_ROOT")" "$(basename "$SRC_ROOT")" 2>/dev/null \
        && ok "Dateien: $FILES_ARCHIVE ($(du -h "$FILES_ARCHIVE" | cut -f1))" \
        || warn "Dateisicherung unvollständig"

    [ -f "$ENV_FILE" ] && cp -a "$ENV_FILE" "$BACKUP_DIR/geoportal.env.alt"
    [ -d /etc/apache2/sites-available ] && \
        tar czf "$BACKUP_DIR/apache-sites.tar.gz" -C /etc/apache2 sites-available 2>/dev/null
    [ -f /etc/cron.d/geoportal ] && cp -a /etc/cron.d/geoportal "$BACKUP_DIR/"
    crontab -l > "$BACKUP_DIR/crontab-root.alt" 2>/dev/null || true
    fi

    printf "${GREEN}=====================================================${NC}\n"
    printf "${GREEN} Phase 1 abgeschlossen${NC}\n"
    printf "  Sicherung: %s\n" "$BACKUP_DIR"
    printf "\n  Als Nächstes das Betriebssystem anheben — Debian empfiehlt\n"
    printf "  Release für Release (11 -> 12 -> 13), nicht in einem Sprung:\n\n"
    printf "    sed -i 's/bullseye/bookworm/g' /etc/apt/sources.list\n"
    printf "    apt update && apt full-upgrade && reboot\n"
    printf "    (danach dasselbe nach trixie)\n\n"
    printf "  Danach:  migration/upgrade-inplace.sh finish\n"
    printf "${GREEN}=====================================================${NC}\n"
}

# =============================================================================
#  Phase 2 — nach dem Debian-Upgrade
# =============================================================================
phase_finish() {
    printf "${BLUE}=====================================================${NC}\n"
    printf " Phase 2: Aktualisierung abschliessen\n"
    printf "${BLUE}=====================================================${NC}\n"

    printf "     Rolle: %s\n" "$ROLE"
    macht_db && { [ -f "$DUMP_FILE" ] \
        || fail "Kein Abzug unter $DUMP_FILE — lief Phase 1 (prepare) auf diesem Rechner?"; }

    step "Voraussetzungen prüfen"
    . /etc/os-release 2>/dev/null || true
    # Debian 13 ist die Vorgabe, 12 wird ebenfalls getragen — wer nicht sofort
    # auf ein junges Release wechseln will, bleibt zunaechst auf 12.
    case "${VERSION_ID:-}" in
        13*) ok "Debian ${VERSION_ID} (PHP 8.4, PostgreSQL 17)" ;;
        12*) ok "Debian ${VERSION_ID} (PHP 8.2, PostgreSQL 15) — ebenfalls unterstuetzt" ;;
        11*) fail "Debian 11 traegt die neue Fassung nicht (PHP 7.4). Erst anheben." ;;
        *)   warn "Erwartet wird Debian 12 oder 13, gefunden: ${VERSION_ID:-unbekannt}" ;;
    esac
    php_v=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' 2>/dev/null)
    case "$php_v" in
        8.*) ok "PHP $php_v" ;;
        "")  warn "Kein PHP gefunden" ;;
        *)   fail "PHP $php_v ist zu alt — noetig ist 8.0 oder neuer." ;;
    esac
    command -v psql >/dev/null || fail "psql nicht gefunden"

    # Ein Release-Wechsel laesst den alten Cluster stehen und legt einen neuen
    # daneben. Laeuft psql dann gegen den alten, landet der Abzug am falschen
    # Ort — deshalb hier ausdruecklich nachsehen.
    if command -v pg_lsclusters >/dev/null 2>&1; then
        anzahl=$(pg_lsclusters --no-header 2>/dev/null | wc -l)
        pg_lsclusters 2>/dev/null | sed 's/^/     /'
        if [ "${anzahl:-0}" -gt 1 ]; then
            warn "Mehrere PostgreSQL-Cluster vorhanden."
            warn "Der Abzug geht in den Cluster, auf den psql zeigt (Port ${PGPORT:-5432})."
            frage "Ist das der richtige?" || fail "Abgebrochen — Cluster mit PGPORT waehlen."
        fi
    fi

    # ------------------------------------------------------ Datenbank füllen
    if macht_db; then
    # Zuerst die Daten, dann die Anwendung: install.sh laesst am Ende
    # "manage.py migrate" laufen, und das soll auf den WIEDERHERGESTELLTEN
    # Bestand treffen. Andersherum legte Django seine Tabellen in eine leere
    # Datenbank, und das Einspielen danach ergaebe einen Mischzustand.
    step "Datenbank einspielen"
    als_postgres "psql -tAc \"SELECT 1 FROM pg_database WHERE datname='$DB_NAME'\"" \
        | grep -q 1 || als_postgres "createdb '$DB_NAME'"

    # Rollen zuerst: der Abzug verweist auf den Anwendungsnutzer.
    if [ -f "$BACKUP_DIR/rollen.sql" ]; then
        als_postgres "psql -q -f '$BACKUP_DIR/rollen.sql'" >/dev/null 2>&1 || true
    fi
    als_postgres "psql -q -d '$DB_NAME' -c 'CREATE EXTENSION IF NOT EXISTS postgis'" >/dev/null 2>&1

    if als_postgres "pg_restore --no-owner --no-privileges --clean --if-exists \
                     -d '$DB_NAME' '$DUMP_FILE'" 2>"$BACKUP_DIR/restore.log"; then
        ok "Abzug eingespielt"
    else
        # pg_restore meldet auch dann einen Fehlerstatus, wenn nur einzelne
        # Objekte schon vorhanden waren. Das ist kein Abbruchgrund.
        warn "pg_restore meldete Hinweise — siehe $BACKUP_DIR/restore.log"
    fi

    step "Rechte des Anwendungsnutzers setzen"
    als_postgres "psql -q -d '$DB_NAME' <<SQL
DO \\\$\\\$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='$APP_USER') THEN
    CREATE ROLE $APP_USER LOGIN;
  END IF;
END \\\$\\\$;
GRANT ALL ON SCHEMA public TO $APP_USER;
GRANT ALL ON ALL TABLES IN SCHEMA public TO $APP_USER;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO $APP_USER;
SQL" >/dev/null 2>&1 && ok "Rechte gesetzt" || warn "Rechte konnten nicht vollständig gesetzt werden"
    fi

    # -------------------------------------------------- Anwendung installieren
    if macht_app; then
    step "Neue Anwendung installieren"
    if [ ! -f "$ENV_FILE" ]; then
        [ -f "$BACKUP_DIR/geoportal.env.alt" ] \
            && cp -a "$BACKUP_DIR/geoportal.env.alt" "$ENV_FILE" \
            || cp -a "$REPO_DIR/.env.example" "$ENV_FILE"
        warn "$ENV_FILE neu angelegt — Werte prüfen (Vorschlag: $ENV_VORSCHLAG)"
        frage "Weiter mit dieser Umgebungsdatei?" || fail "Abgebrochen."
    fi
    # --skip-bootstrap: das Schema steht bereits aus dem Abzug. install.sh
    # laesst "manage.py migrate" trotzdem laufen — genau das ist hier
    # erwuenscht, denn es hebt die Django-Tabellen des Altbestands auf den
    # neuen Stand.
    "$REPO_DIR/deploy/bare-metal/install.sh" --env "$ENV_FILE" --skip-bootstrap \
        || fail "Installation der Anwendung fehlgeschlagen"
    ok "Anwendung installiert, Django-Migrationen angewandt"

    step "Suchindex neu aufbauen"
    "$REPO_DIR/deploy/cron/run-cron.sh" all-matviews \
        && ok "Suchindex aktualisiert" || warn "Suchindex konnte nicht aufgebaut werden"

    # ------------------------------------------------------------- Dateien
    if [ -f "$FILES_ARCHIVE" ]; then
        step "Gesicherte Dateien zurückspielen"
        # Konfigurationsdateien bewusst NICHT: die Vorlagen haben sich
        # geändert, render-config.sh erzeugt sie neu aus der .env.
        tmp=$(mktemp -d)
        tar xzf "$FILES_ARCHIVE" -C "$tmp" 2>/dev/null
        alt="$tmp/$(basename "$SRC_ROOT")"
        for teil in mapbender/http/geoportal/preview mapbender/http/geoportal/news \
                    mapbender/metadata GeoPortal.rlp/media; do
            if [ -d "$alt/$teil" ]; then
                mkdir -p "$SRC_ROOT/$teil"
                cp -an "$alt/$teil/." "$SRC_ROOT/$teil/" 2>/dev/null || true
                ok "übernommen: $teil"
            fi
        done
        rm -rf "$tmp"
        warn "Konfigurationsdateien wurden bewusst NICHT zurückkopiert —"
        warn "sie entstehen neu aus $ENV_FILE (scripts/render-config.sh)"
    fi

    systemctl restart apache2 geoportal-gunicorn 2>/dev/null || true
    fi
    phase_verify
}

# =============================================================================
#  Prüfung
# =============================================================================
phase_verify() {
    step "Ergebnis prüfen"
    local fehler=0

    if macht_app; then
        for d in apache2 geoportal-gunicorn cron; do
            if systemctl is-active --quiet "$d" 2>/dev/null; then
                ok "$d laeuft"
            else
                warn "$d laeuft nicht"; fehler=$((fehler+1))
            fi
        done
        [ -f /etc/cron.d/geoportal ] && ok "Cronjobs eingetragen" \
            || { warn "/etc/cron.d/geoportal fehlt"; fehler=$((fehler+1)); }
    fi

    # Zeilenzahlen gegen die Aufnahme aus Phase 1 halten.
    if [ -f "$INFO_FILE" ]; then
        while IFS='=' read -r schluessel wert; do
            case "$schluessel" in
                rows_*)
                    t="${schluessel#rows_}"
                    jetzt=$(als_postgres "psql -d $DB_NAME -tAc 'SELECT count(*) FROM $t'" 2>/dev/null | tr -d ' ')
                    if [ "${jetzt:-x}" = "$wert" ]; then
                        ok "$t: $jetzt Zeilen (unverändert)"
                    else
                        warn "$t: vorher $wert, jetzt ${jetzt:-?}"
                        fehler=$((fehler+1))
                    fi
                    ;;
            esac
        done < "$INFO_FILE"
    fi

    n=$(als_postgres "psql -d $DB_NAME -tAc 'SELECT count(*) FROM wms_search_table'" 2>/dev/null | tr -d ' ')
    [ "${n:-0}" -gt 0 ] 2>/dev/null && ok "Suchindex gefüllt ($n Zeilen)" \
        || { warn "Suchindex leer — run-cron.sh all-matviews ausführen"; fehler=$((fehler+1)); }

    if macht_app; then
        code=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/ 2>/dev/null)
        [ "$code" = "200" ] && ok "Portal antwortet (HTTP 200)" \
            || { warn "Portal antwortet mit HTTP ${code:-–}"; fehler=$((fehler+1)); }
    fi

    if [ "$fehler" -eq 0 ]; then
        printf "${GREEN}=====================================================${NC}\n"
        printf "${GREEN} Aktualisierung abgeschlossen, keine Beanstandung${NC}\n"
        printf "  Die Sicherung unter %s ist der Rueckweg\n" "$BACKUP_DIR"
        printf "  und kann nach einer Bewaehrungszeit geloescht werden.\n"
        printf "${GREEN}=====================================================${NC}\n"
    else
        printf "${YELLOW}=====================================================${NC}\n"
        printf "${YELLOW} %s Punkt(e) zu pruefen — siehe oben${NC}\n" "$fehler"
        printf "${YELLOW}=====================================================${NC}\n"
    fi
    return "$fehler"
}

case "$PHASE" in
    prepare) phase_prepare ;;
    finish)  phase_finish ;;
    verify)  phase_verify ;;
esac
