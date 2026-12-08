#!/bin/bash
# =============================================================================
#  Migration GeoPortal.rlp — Einstiegspunkt für alle Fälle
#
#  Es gibt nicht DEN einen Migrationsweg. Je nachdem, ob die Anwendung nachher
#  nativ oder im Container läuft, ob Anwendung und Datenbank zusammen oder
#  getrennt liegen, und ob der alte Rechner angehoben oder ein neuer aufgesetzt
#  wird, ist die Reihenfolge eine andere.
#
#  Dieses Skript kennt die Fälle und ruft die Bausteine in der richtigen
#  Reihenfolge mit den richtigen Werten auf:
#
#      upgrade-inplace.sh      Aktualisierung auf demselben Rechner
#      migrate-database.sh     Datenbank von A nach B
#      migrate-application.sh  Dateiebene und Konfiguration von A nach B
#
#  Zwei Betriebsarten:
#      plan   zeigt die Schritte fuer den gewaehlten Fall (aendert nichts)
#      run    fuehrt die Schritte aus, die auf DIESEM Rechner laufen koennen
#
#  "plan" ist die Vorgabe. Bei einer Migration will man die Schritte erst
#  gelesen haben.
#
#  Aufruf:  migration/migrate.sh --help
# =============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

GREEN='\033[0;32m'; RED='\033[0;31m'; BLUE='\033[0;34m'; YELLOW='\033[0;33m'
BOLD='\033[1m'; NC='\033[0m'
titel()  { printf "\n${BOLD}%s${NC}\n" "$*"; }
schritt(){ printf "${BLUE}%2s.${NC} %s\n" "$1" "$2"; }
befehl() { printf "      ${GREEN}%s${NC}\n" "$*"; }
hinweis(){ printf "      ${YELLOW}%s${NC}\n" "$*"; }
fail()   { printf "${RED}FEHLER${NC} %s\n" "$*" >&2; exit 1; }

SZENARIO=""
MODUS=plan
SRC_ROOT=/data
SRC_HOST=""            # Altrechner (bei getrennten Rechnern / neuem Server)
SRC_DB_HOST=""         # Alter Datenbankrechner, falls abweichend
DST_HOST=""            # Zielrechner
DST_DB_HOST=""         # Ziel-Datenbankrechner, falls abweichend
BACKUP_DIR=/var/backups/geoportal-upgrade
ENV_FILE=/etc/geoportal/geoportal.env
COMPOSE_DIR="$REPO_DIR"

usage() {
    cat <<'EOF'
Migration GeoPortal.rlp — Einstiegspunkt für alle Fälle

  migration/migrate.sh <szenario> [plan|run] [Optionen]

Szenarien

  A  inplace-single        Ein Rechner, nativ. Debian-Upgrade dazwischen.
                           Anwendung und Datenbank bleiben, wo sie sind.

  B  inplace-split         Zwei Rechner (Anwendung, Datenbank), nativ.
                           Beide werden angehoben.

  C  newhost-native        Neuer Rechner, nativ, Anwendung und Datenbank
                           zusammen. Der Altrechner bleibt unangetastet.

  D  newhost-native-split  Neue Rechner, nativ, Anwendung und Datenbank
                           getrennt.

  E  newhost-docker        Neuer Rechner, kompletter Docker-Stack
                           (Portal + PostGIS + Wiki).

  F  newhost-docker-extdb  Neuer Rechner, Portal im Container, Datenbank
                           ausserhalb (nativ oder verwaltet).

  G  inplace-to-docker     Bestehender Rechner wird auf Docker umgestellt.
                           Die Daten bleiben auf dem Rechner.

Betriebsarten
  plan   Schritte zeigen (Vorgabe, aendert nichts)
  run    ausfuehren, was auf DIESEM Rechner moeglich ist

Optionen
  --src PFAD           Wurzel der Altinstallation      (Vorgabe: /data)
  --src-host HOST      Altrechner (Anwendung)          fuer B, C, D, E, F
  --src-db-host HOST   alter Datenbankrechner          fuer B, D  (sonst = --src-host)
  --dst-host HOST      Zielrechner (Anwendung)
  --dst-db-host HOST   Ziel-Datenbankrechner           fuer D, F
  --backup-dir PFAD    Ablage der Sicherung            (Vorgabe: /var/backups/geoportal-upgrade)
  --env DATEI          Umgebungsdatei nativ            (Vorgabe: /etc/geoportal/geoportal.env)
  --compose-dir PFAD   Verzeichnis mit docker-compose.yml (Vorgabe: Repo-Wurzel)

Beispiele
  migration/migrate.sh inplace-single
  migration/migrate.sh inplace-single run --yes
  migration/migrate.sh newhost-docker --src-host alt.example.de
  migration/migrate.sh inplace-split run --role db      # auf dem DB-Rechner
EOF
}

case "${1:-}" in
    inplace-single|inplace-split|newhost-native|newhost-native-split|\
    newhost-docker|newhost-docker-extdb|inplace-to-docker) SZENARIO="$1"; shift ;;
    -h|--help|"") usage; exit 0 ;;
    *) fail "Unbekanntes Szenario: $1  (--help fuer die Uebersicht)" ;;
esac

case "${1:-}" in plan|run) MODUS="$1"; shift ;; esac

WEITERE=()
while [ $# -gt 0 ]; do
    case "$1" in
        --src) SRC_ROOT="$2"; shift 2 ;;
        --src-host) SRC_HOST="$2"; shift 2 ;;
        --src-db-host) SRC_DB_HOST="$2"; shift 2 ;;
        --dst-host) DST_HOST="$2"; shift 2 ;;
        --dst-db-host) DST_DB_HOST="$2"; shift 2 ;;
        --backup-dir) BACKUP_DIR="$2"; shift 2 ;;
        --env) ENV_FILE="$2"; shift 2 ;;
        --compose-dir) COMPOSE_DIR="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) WEITERE+=("$1"); shift ;;   # wird an das Unterskript durchgereicht
    esac
done
: "${SRC_DB_HOST:=$SRC_HOST}"
: "${DST_DB_HOST:=$DST_HOST}"

IP="$SCRIPT_DIR/upgrade-inplace.sh"
MDB="$SCRIPT_DIR/migrate-database.sh"
MAPP="$SCRIPT_DIR/migrate-application.sh"

# Fuehrt einen Befehl aus (run) oder zeigt ihn nur (plan).
tun() {
    if [ "$MODUS" = run ]; then
        printf "      ${GREEN}\$ %s${NC}\n" "$*"
        "$@" || fail "Schritt fehlgeschlagen: $*"
    else
        befehl "$*"
    fi
}
# Schritte, die auf einem ANDEREN Rechner laufen — nie ausfuehren, nur zeigen.
fremd() {
    befehl "$*"
    [ "$MODUS" = run ] && hinweis "laeuft auf einem anderen Rechner — dort ausfuehren"
    return 0
}
debian_upgrade_hinweis() {
    hinweis "Debian Release fuer Release anheben, nicht in einem Sprung:"
    hinweis "  sed -i 's/bullseye/bookworm/g' /etc/apt/sources.list"
    hinweis "  apt update && apt full-upgrade && reboot"
    hinweis "Zwischen den Releases jeweils pruefen, ob der Rechner sauber hochkommt."
    hinweis ""
    hinweis "Bei Debian 12 (bookworm) kann man stehenbleiben: PHP 8.2,"
    hinweis "PostgreSQL 15 und Python 3.11 tragen die neue Fassung."
    hinweis "Fuer Debian 13 anschliessend dasselbe nach trixie."
}

# =============================================================================
case "$SZENARIO" in

# -----------------------------------------------------------------------------
inplace-single)
    titel "A · Ein Rechner, nativ, mit Debian-Upgrade dazwischen"
    printf "   Anwendung und Datenbank bleiben auf diesem Rechner.\n"
    printf "   Ausfallzeit: die Dauer des Debian-Upgrades.\n\n"

    schritt 1 "Sichern, solange das Altsystem noch laeuft"
    tun "$IP" prepare --src "$SRC_ROOT" --backup-dir "$BACKUP_DIR" "${WEITERE[@]}"

    schritt 2 "Betriebssystem anheben"
    debian_upgrade_hinweis

    schritt 3 "Neuen Programmstand holen"
    befehl "git -C $REPO_DIR pull    # oder das Archiv der neuen Fassung entpacken"

    schritt 4 "Aktualisierung abschliessen"
    if [ "$MODUS" = run ]; then
        hinweis "Schritt 4 erst NACH dem Debian-Upgrade ausfuehren:"
        befehl "$IP finish --backup-dir $BACKUP_DIR --env $ENV_FILE"
    else
        befehl "$IP finish --backup-dir $BACKUP_DIR --env $ENV_FILE"
    fi

    schritt 5 "Ergebnis pruefen"
    befehl "$IP verify --backup-dir $BACKUP_DIR"
    ;;

# -----------------------------------------------------------------------------
inplace-split)
    titel "B · Zwei Rechner (Anwendung + Datenbank), nativ, mit Debian-Upgrade"
    printf "   Anwendungsrechner: %s\n" "${SRC_HOST:-dieser Rechner}"
    printf "   Datenbankrechner : %s\n\n" "${SRC_DB_HOST:-dieser Rechner}"
    hinweis "Auf jedem Rechner mit der passenden Rolle aufrufen."

    schritt 1 "Sichern — auf dem DATENBANKRECHNER"
    fremd "$IP prepare --role db --backup-dir $BACKUP_DIR"

    schritt 2 "Sichern — auf dem ANWENDUNGSRECHNER"
    fremd "$IP prepare --role app --src $SRC_ROOT --backup-dir $BACKUP_DIR"

    schritt 3 "Beide Rechner anheben"
    debian_upgrade_hinweis
    hinweis "Reihenfolge egal, aber beide vor Schritt 4 fertig."

    schritt 4 "Datenbank zuerst abschliessen"
    fremd "$IP finish --role db --backup-dir $BACKUP_DIR"
    hinweis "zuerst, damit die Anwendung sie beim Start schon vorfindet"

    schritt 5 "Dann die Anwendung"
    fremd "$IP finish --role app --backup-dir $BACKUP_DIR --env $ENV_FILE"
    hinweis "SQL_HOST in $ENV_FILE muss auf den Datenbankrechner zeigen"

    schritt 6 "Pruefen"
    fremd "$IP verify --role app --backup-dir $BACKUP_DIR"
    ;;

# -----------------------------------------------------------------------------
newhost-native)
    titel "C · Neuer Rechner, nativ, Anwendung und Datenbank zusammen"
    printf "   Altrechner: %s (bleibt unangetastet)\n\n" "${SRC_HOST:-?}"
    [ -n "$SRC_HOST" ] || hinweis "Ohne --src-host sind die Befehle unvollstaendig."

    schritt 1 "Neuen Rechner aufsetzen (Debian 13 oder 12) und Programmstand holen"
    befehl "git clone <repo> /opt/geoportal-ai/geoportal-modern"
    befehl "cp .env.example $ENV_FILE   # und ausfuellen"

    schritt 2 "Grundinstallation"
    tun "$REPO_DIR/deploy/bare-metal/install.sh" --env "$ENV_FILE"

    schritt 3 "Altbestand untersuchen (aendert nichts)"
    tun "$MAPP" analyze --src "$SRC_ROOT" ${SRC_HOST:+--src-ssh "root@$SRC_HOST"}

    schritt 4 "Datenbank uebernehmen"
    tun "$MDB" full ${SRC_HOST:+--src-ssh "root@$SRC_HOST"} \
        --dst-host localhost --drop "${WEITERE[@]}"

    schritt 5 "Dateiebene uebernehmen"
    tun "$MAPP" full --src "$SRC_ROOT" ${SRC_HOST:+--src-ssh "root@$SRC_HOST"} \
        --dst "$SRC_ROOT"

    schritt 6 "Suchindex aufbauen und pruefen"
    tun "$REPO_DIR/deploy/cron/run-cron.sh" all-matviews
    befehl "curl -s -o /dev/null -w '%{http_code}\\n' http://127.0.0.1/"

    schritt 7 "Umschalten"
    hinweis "Erst jetzt DNS bzw. Reverse Proxy auf den neuen Rechner legen."
    hinweis "Der Altrechner bleibt als Rueckweg stehen."
    ;;

# -----------------------------------------------------------------------------
newhost-native-split)
    titel "D · Neue Rechner, nativ, Anwendung und Datenbank getrennt"
    printf "   Ziel Anwendung: %s\n" "${DST_HOST:-?}"
    printf "   Ziel Datenbank: %s\n\n" "${DST_DB_HOST:-?}"

    schritt 1 "Datenbankrechner aufsetzen (Debian 13/PG 17 oder Debian 12/PG 15, mit PostGIS)"
    befehl "apt install postgresql postgresql-postgis"
    hinweis "listen_addresses und pg_hba.conf fuer den Anwendungsrechner oeffnen"

    schritt 2 "Datenbank uebernehmen — vom Anwendungsrechner aus aufrufen"
    befehl "$MDB full ${SRC_DB_HOST:+--src-ssh root@$SRC_DB_HOST} --dst-host ${DST_DB_HOST:-<db>} --drop"

    schritt 3 "Anwendungsrechner aufsetzen"
    befehl "cp .env.example $ENV_FILE"
    hinweis "SQL_HOST=${DST_DB_HOST:-<db>} eintragen — das ist die einzige Stelle dafuer"
    hinweis "Gruppen-IDs (MB_GUEST_GROUP_ID, MB_SUBADMIN_GROUP_ID) mit der migrierten Datenbank abgleichen"
    # --skip-bootstrap: die Datenbank ist bereits migriert. Ohne die Angabe
    # schreibt install.sh Startdienste und Oberflaechen in den Bestand.
    befehl "$REPO_DIR/deploy/bare-metal/install.sh --env $ENV_FILE --no-database --skip-bootstrap"
    hinweis "Testbetrieb unter der IP, solange der DNS-Name noch auf das Altsystem zeigt:"
    befehl "$REPO_DIR/scripts/switch-hostname.sh --test <ip-des-anwendungsrechners>"

    schritt 4 "Dateiebene uebernehmen"
    hinweis "Kein root-Login auf dem Altrechner? Konto mit sudo und --src-sudo verwenden"
    befehl "$MAPP full --src $SRC_ROOT ${SRC_HOST:+--src-ssh root@$SRC_HOST} --dst $SRC_ROOT"

    schritt 5 "Suchindex und Pruefung"
    befehl "$REPO_DIR/deploy/cron/run-cron.sh all-matviews"
    befehl "$IP verify --role app"

    schritt 6 "Umschalten"
    hinweis "Altsystem sperren, Datenbank erneut uebertragen (--without-logs verkuerzt die Ausfallzeit),"
    hinweis "Dateiebene erneut abgleichen, dann:"
    befehl "$REPO_DIR/scripts/switch-hostname.sh --prod --name <dns-name>"
    hinweis "Erst danach DNS umstellen. Protokolldaten koennen im Betrieb nachgeladen werden."
    ;;

# -----------------------------------------------------------------------------
newhost-docker)
    titel "E · Neuer Rechner, kompletter Docker-Stack"
    printf "   Altrechner: %s\n\n" "${SRC_HOST:-?}"

    schritt 1 "Docker einrichten und Programmstand holen"
    befehl "apt install docker.io docker-compose-plugin"
    befehl "git clone <repo> && cd $COMPOSE_DIR && cp .env.example .env"
    hinweis "In der .env mindestens setzen: GEOPORTAL_HOSTNAME, TRUSTED_NETWORKS,"
    hinweis "DJANGO_SECRET_KEY, SQL_PASSWORD, SQL_ADMIN_PASSWORD"
    hinweis "Fuer Debian 12 als Basis zusaetzlich: DEBIAN_RELEASE=bookworm,"
    hinweis "PHP_VERSION=8.2, POSTGIS_IMAGE_TAG=15-3.3"

    schritt 2 "Stack starten (legt ein leeres, funktionsfaehiges Portal an)"
    tun docker compose -f "$COMPOSE_DIR/docker-compose.yml" up -d

    schritt 3 "Altbestand untersuchen"
    tun "$MAPP" analyze --src "$SRC_ROOT" ${SRC_HOST:+--src-ssh "root@$SRC_HOST"}

    schritt 4 "Datenbank in den Container uebernehmen"
    tun "$MDB" full ${SRC_HOST:+--src-ssh "root@$SRC_HOST"} \
        --dst-docker postgis --drop "${WEITERE[@]}"

    schritt 5 "Dateiebene in den Container uebernehmen"
    tun "$MAPP" full --src "$SRC_ROOT" ${SRC_HOST:+--src-ssh "root@$SRC_HOST"} \
        --dst-docker portal

    schritt 6 "Konfiguration neu erzeugen und Suchindex aufbauen"
    tun docker compose -f "$COMPOSE_DIR/docker-compose.yml" exec -T portal \
        bash -c 'MB_FORCE_CONFIG=1 /opt/geoportal/scripts/render-config.sh'
    tun docker compose -f "$COMPOSE_DIR/docker-compose.yml" exec -T portal \
        /opt/geoportal/deploy/cron/run-cron.sh all-matviews

    schritt 7 "Pruefen"
    befehl "curl -s -o /dev/null -w '%{http_code}\\n' http://127.0.0.1:8100/"
    befehl "GEOPORTAL_TEST_PASSWORD=<pw> $REPO_DIR/tests/browser/run.sh"
    ;;

# -----------------------------------------------------------------------------
newhost-docker-extdb)
    titel "F · Neuer Rechner, Portal im Container, Datenbank ausserhalb"
    printf "   Datenbank: %s\n\n" "${DST_DB_HOST:-?}"

    schritt 1 "Datenbank bereitstellen (nativ oder verwaltet), PostGIS aktivieren"
    befehl "CREATE EXTENSION postgis;"

    schritt 2 "Compose ohne den postgis-Dienst starten"
    befehl "cp .env.example .env"
    hinweis "SQL_HOST=${DST_DB_HOST:-<db>} eintragen"
    befehl "docker compose -f $COMPOSE_DIR/docker-compose.yml up -d portal mediawiki mariadb"
    hinweis "Der postgis-Dienst bleibt ungestartet; das Portal spricht die externe Datenbank an."

    schritt 3 "Datenbank uebernehmen (direkt, ohne Container)"
    befehl "$MDB full ${SRC_HOST:+--src-ssh root@$SRC_HOST} --dst-host ${DST_DB_HOST:-<db>} --drop"

    schritt 4 "Dateiebene in den Container uebernehmen"
    befehl "$MAPP full --src $SRC_ROOT ${SRC_HOST:+--src-ssh root@$SRC_HOST} --dst-docker portal"

    schritt 5 "Suchindex und Pruefung"
    befehl "docker compose exec -T portal /opt/geoportal/deploy/cron/run-cron.sh all-matviews"
    hinweis "CRON_ENABLED=1 laesst die regelmaessigen Aufgaben im Portal-Container laufen."
    hinweis "Bei mehreren Portal-Containern an derselben Datenbank: nur bei einem auf 1 lassen."
    ;;

# -----------------------------------------------------------------------------
inplace-to-docker)
    titel "G · Bestehender Rechner wird auf Docker umgestellt"
    printf "   Die Daten bleiben auf diesem Rechner.\n\n"
    hinweis "Reihenfolge ist hier wichtig: erst sichern, dann die native"
    hinweis "Installation stilllegen, dann den Stack starten. Sonst streiten"
    hinweis "sich Apache und der Container um Port 80."

    schritt 1 "Vollstaendig sichern"
    tun "$IP" prepare --src "$SRC_ROOT" --backup-dir "$BACKUP_DIR" "${WEITERE[@]}"

    schritt 2 "Native Installation stilllegen (nicht entfernen)"
    befehl "systemctl disable --now apache2 geoportal-gunicorn"
    hinweis "PostgreSQL kann laufen bleiben, wenn die Datenbank dort bleiben soll"
    hinweis "— dann ist Fall F der richtige, nicht G."

    schritt 3 "Docker einrichten und Stack starten"
    befehl "apt install docker.io docker-compose-plugin"
    befehl "cp .env.example .env    # GEOPORTAL_PORT=80 setzen, wenn der Container nach aussen soll"
    tun docker compose -f "$COMPOSE_DIR/docker-compose.yml" up -d

    schritt 4 "Gesicherte Datenbank in den Container einspielen"
    befehl "$MDB restore --dump-file $BACKUP_DIR/mapbender.dump --dst-docker postgis --drop"

    schritt 5 "Dateiebene uebernehmen"
    befehl "$MAPP full --src $SRC_ROOT --dst-docker portal"

    schritt 6 "Suchindex und Pruefung"
    befehl "docker compose exec -T portal /opt/geoportal/deploy/cron/run-cron.sh all-matviews"
    befehl "curl -s -o /dev/null -w '%{http_code}\\n' http://127.0.0.1:8100/"
    ;;
esac

printf "\n"
if [ "$MODUS" = plan ]; then
    printf "${YELLOW}Nur angezeigt — mit '%s run' ausfuehren,${NC}\n" "$SZENARIO"
    printf "${YELLOW}soweit die Schritte auf diesem Rechner laufen koennen.${NC}\n"
fi
printf "Ausfuehrliche Beschreibung: migration/MIGRATION.md\n"
