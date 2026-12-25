#!/bin/bash
# =============================================================================
#  GeoPortal.rlp — Installation auf Debian 13 ohne Container
#
#  Nachfolger von resources/maintenance/install.bash (72 KB, Debian 11).
#  Deutlich kürzer, weil die eigentliche Arbeit in scripts/ liegt und dort
#  gemeinsam mit dem Container-Weg benutzt wird — beide können sich dadurch
#  nicht auseinanderentwickeln.
#
#  Anwendungs- und Datenbankserver dürfen getrennt sein: --no-database
#  überspringt die lokale PostgreSQL-Installation, SQL_HOST zeigt dann auf
#  den entfernten Server.
#
#  Aufruf:
#      deploy/bare-metal/install.sh --help
# =============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENV_FILE=/etc/geoportal/geoportal.env

GREEN='\033[0;32m'; RED='\033[0;31m'; BLUE='\033[0;34m'; YELLOW='\033[0;33m'; NC='\033[0m'
step() { printf "\n${BLUE}==>${NC} %s\n" "$*"; }
ok()   { printf "${GREEN} ok${NC} %s\n" "$*"; }
warn() { printf "${YELLOW} !!${NC} %s\n" "$*"; }
fail() { printf "${RED}FEHLER${NC} %s\n" "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
GeoPortal.rlp — Installation auf Debian 13 ohne Container

  deploy/bare-metal/install.sh [Optionen]

Optionen
  --env DATEI        Umgebungsdatei (Vorgabe: /etc/geoportal/geoportal.env)
  --php-version X.Y  PHP-Zweig erzwingen (sonst aus der Debian-Fassung abgeleitet:
                     Debian 13 -> 8.4, Debian 12 -> 8.2)
  --no-database      keine lokale PostgreSQL installieren (entfernter Server)
  --no-wiki          kein MediaWiki installieren
  --no-packages      Paketinstallation überspringen (bereits erledigt)
  --skip-bootstrap   Datenbank nicht aufsetzen (z.B. nach einer Migration)
  --site-hook SKRIPT nach dem Ausrollen ausfuehren (Standortanpassungen, die ein
                     erneuter Lauf sonst ueberschreiben wuerde); auch per
                     GEOPORTAL_SITE_HOOK in der Umgebungsdatei
  --yes              Rückfragen überspringen

Vorbereitung
  1. Repository nach /opt/geoportal-src klonen
  2. cp .env.example /etc/geoportal/geoportal.env
  3. Werte anpassen, mindestens DJANGO_SECRET_KEY und die Passwörter
  4. Dieses Skript als root ausführen

Ergebnis
  /data/mapbender          Mapbender 2.8
  /data/GeoPortal.rlp      Django-Anwendung
  /opt/venv                Python-Umgebung
  /etc/apache2/sites-available/geoportal.conf
  systemd-Unit "geoportal-gunicorn"
EOF
}

WITH_DB=1; WITH_WIKI=1; WITH_PACKAGES=1; SKIP_BOOTSTRAP=0; ASSUME_YES=0
while [ $# -gt 0 ]; do
    case "$1" in
        --env) ENV_FILE="$2"; shift 2 ;;
        --php-version) PHP_VERSION="$2"; shift 2 ;;
        --no-database) WITH_DB=0; shift ;;
        --no-wiki) WITH_WIKI=0; shift ;;
        --no-packages) WITH_PACKAGES=0; shift ;;
        --skip-bootstrap) SKIP_BOOTSTRAP=1; shift ;;
        --site-hook) SITE_HOOK="$2"; shift 2 ;;
        --yes|-y) ASSUME_YES=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) fail "Unbekannte Option: $1" ;;
    esac
done

[ "$(id -u)" = "0" ] || fail "Dieses Skript muss als root laufen."

# -----------------------------------------------------------------------------
step "Umgebung laden"
if [ ! -f "$ENV_FILE" ]; then
    mkdir -p "$(dirname "$ENV_FILE")"
    cp "$REPO_DIR/.env.example" "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    fail "Es wurde eine Vorlage nach $ENV_FILE gelegt.
       Bitte mindestens DJANGO_SECRET_KEY, SQL_PASSWORD und SQL_ADMIN_PASSWORD
       setzen und das Skript erneut starten."
fi
# Einlesefehler duerfen nicht untergehen: ein unquotierter Wert mit Leerzeichen
# fuehrt sonst zu "... command not found" und teilweise gesetzten Variablen.
if ! ( set -a; . "$ENV_FILE" ) 2>/tmp/geoportal-env-check; then
    fail "$ENV_FILE laesst sich nicht einlesen:
$(cat /tmp/geoportal-env-check)"
fi
if [ -s /tmp/geoportal-env-check ]; then
    warn "Beim Einlesen von $ENV_FILE:"
    sed 's/^/     /' /tmp/geoportal-env-check
    warn "Werte mit Leerzeichen gehoeren in Anfuehrungszeichen."
fi
rm -f /tmp/geoportal-env-check
# Doppelte Schluessel: beim Einlesen gewinnt stillschweigend der letzte Eintrag.
# Das passiert leicht, wenn Werte an die kopierte Vorlage angehaengt werden.
dups=$(sed -n 's/^[[:space:]]*\(export[[:space:]]\+\)\?\([A-Za-z_][A-Za-z0-9_]*\)=.*/\2/p' "$ENV_FILE" | sort | uniq -d)
if [ -n "$dups" ]; then
    fail "$ENV_FILE enthaelt Schluessel mehrfach – bitte bereinigen:
$(for k in $dups; do grep -n "^[[:space:]]*\(export[[:space:]]\+\)\?$k=" "$ENV_FILE" | sed 's/=.*/=…/; s/^/       /'; done)"
fi
set -a; . "$ENV_FILE"; set +a
: "${SITE_HOOK:=${GEOPORTAL_SITE_HOOK:-}}"
. "$REPO_DIR/scripts/lib/common.sh"

if [ "$DJANGO_SECRET_KEY" = "bitte-ersetzen-nicht-fuer-produktivbetrieb-geeignet" ]; then
    fail "DJANGO_SECRET_KEY in $ENV_FILE ist noch der Vorgabewert."
fi
ok "Konfiguration aus $ENV_FILE"
ok "Ziel: $MB_DIR (Mapbender) · $GP_DIR (Django) · Datenbank ${SQL_DATABASE}@${SQL_HOST}"

# -----------------------------------------------------------------------------
# PHP-Version der Distribution ermitteln.
#
# Debian 13 (trixie)   -> PHP 8.4, PostgreSQL 17, PostGIS 3.5
# Debian 12 (bookworm) -> PHP 8.2, PostgreSQL 15, PostGIS 3.3
#
# Beides trägt die Anwendung: alle Korrekturen der Migration betreffen
# Verhalten, das sich mit PHP 8.0 geändert hat, nicht erst mit 8.3 oder 8.4.
# Django 5.2 braucht Python 3.10 oder neuer — Debian 12 liefert 3.11.
#
# Mit --php-version laesst sich eine abweichende Fassung erzwingen, etwa wenn
# PHP aus einer Fremdquelle (deb.sury.org) installiert ist.
# os-release immer einlesen (auch bei vorgegebenem PHP_VERSION), sonst
# meldet die Ausgabe "Debian ?".
VERSION_ID=$(. /etc/os-release 2>/dev/null; echo "${VERSION_ID:-}")
if [ -z "${PHP_VERSION:-}" ]; then
    case "${VERSION_ID:-}" in
        13*) PHP_VERSION=8.4 ;;
        12*) PHP_VERSION=8.2 ;;
        *)
            # Unbekannte Fassung: nehmen, was apt anbietet.
            PHP_VERSION=$(apt-cache policy php 2>/dev/null \
                          | sed -n 's/.*[0-9]:\([0-9]\+\.[0-9]\+\).*/\1/p' | head -1)
            [ -n "$PHP_VERSION" ] || PHP_VERSION=8.2
            warn "Unbekannte Debian-Fassung '${VERSION_ID:-?}' — nehme PHP $PHP_VERSION"
            ;;
    esac
fi
case "$PHP_VERSION" in
    8.[0-9]*) ok "PHP-Zweig: $PHP_VERSION (Debian ${VERSION_ID:-?})" ;;
    *) fail "PHP $PHP_VERSION wird nicht unterstuetzt — noetig ist 8.0 oder neuer." ;;
esac
PHP_CONF_DIR=/etc/php/$PHP_VERSION

if [ "$WITH_PACKAGES" = "1" ]; then
    step "Systempakete installieren"
    # Gegenstueck zu install.bash Zeile 245 + 941, auf PHP 8 gehoben.
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq || fail "apt-get update fehlgeschlagen"
    apt-get install -y --no-install-recommends \
        apache2 "libapache2-mod-php$PHP_VERSION" libapache2-mod-security2 \
        "php$PHP_VERSION" "php$PHP_VERSION-cli" "php$PHP_VERSION-pgsql" \
        "php$PHP_VERSION-gd" "php$PHP_VERSION-curl" "php$PHP_VERSION-mbstring" \
        "php$PHP_VERSION-xml" "php$PHP_VERSION-zip" "php$PHP_VERSION-intl" \
        "php$PHP_VERSION-bcmath" "php$PHP_VERSION-imagick" \
        "php$PHP_VERSION-apcu" "php$PHP_VERSION-opcache" "php$PHP_VERSION-soap" \
        python3 python3-venv python3-dev \
        postgresql-client gdal-bin cgi-mapserver proj-bin imagemagick \
        gettext zip unzip curl git ca-certificates locales cron \
        build-essential libpq-dev ghostscript poppler-utils \
        || fail "Paketinstallation fehlgeschlagen"

    # SVG fuer ImageMagick/php-imagick: der Druck rendert Zeichnungen und
    # Nordpfeil als SVG ("no decode delegate for this image format SVG").
    # Der Codec steckt in libmagickcore-*-extra, das wegen
    # --no-install-recommends sonst fehlt. Paketname je Debian-Fassung
    # (12: 6.q16-6, 13: 7.q16-10) – daher ermitteln.
    magick_extra=$(apt-cache pkgnames libmagickcore- 2>/dev/null | grep -E -- '-extra$' | sort -V | tail -1)
    if [ -n "$magick_extra" ]; then
        apt-get install -y --no-install-recommends "$magick_extra" librsvg2-common \
            && ok "ImageMagick mit SVG ($magick_extra)" \
            || warn "$magick_extra konnte nicht installiert werden – Druck mit SVG-Elementen scheitert"
    else
        warn "kein libmagickcore-*-extra gefunden – Druck mit SVG-Elementen scheitert"
    fi

    if [ "$WITH_DB" = "1" ]; then
        apt-get install -y --no-install-recommends postgresql postgresql-postgis \
            || warn "PostgreSQL/PostGIS konnte nicht installiert werden"
    fi
    if [ "$WITH_WIKI" = "1" ]; then
        apt-get install -y --no-install-recommends mediawiki mariadb-server "php$PHP_VERSION-mysql" \
            || warn "MediaWiki konnte nicht installiert werden"
    fi
    ok "Pakete installiert (PHP $(php -r 'echo PHP_VERSION;'), Python $(python3 -V | cut -d' ' -f2))"

    sed -i 's/^# *\(de_DE.UTF-8\|en_US.UTF-8\)/\1/' /etc/locale.gen && locale-gen >/dev/null
fi

# -----------------------------------------------------------------------------
step "Anwendungsdateien ausrollen"
mkdir -p "$MB_DIR" "$GP_DIR"
# -a erhaelt Rechte und Zeitstempel; --delete bewusst NICHT, damit vorhandene
# Anpassungen (Branding, Metadaten) nicht verschwinden.
cp -a "$REPO_DIR/app/mapbender/."  "$MB_DIR/"
cp -a "$REPO_DIR/app/geoportal/."  "$GP_DIR/"
mkdir -p /opt/geoportal
cp -a "$REPO_DIR/scripts" /opt/geoportal/
cp -a "$REPO_DIR/deploy"  /opt/geoportal/
chmod +x /opt/geoportal/scripts/*.sh /opt/geoportal/deploy/cron/*.sh
ok "Dateien unter $INSTALL_ROOT ausgerollt"

step "Laufzeitverzeichnisse anlegen"
mkdir -p "$SESSION_SAVE_PATH" "$ACCESS_DIR" \
         "$MB_DIR/http/tmp/wmc" "$MB_DIR/log" "$MB_DIR/metadata" "$MB_DIR/tools/tmp" \
         "$MB_DIR/http/geoportal/preview" "$MB_DIR/http/geoportal/news" \
         "$GP_DIR/static"
touch "$MB_DIR/log/php_error.log"
chown -R "$WEB_USER:$WEB_GROUP" \
         "$SESSION_SAVE_PATH" "$MB_DIR/http/tmp" "$MB_DIR/log" "$MB_DIR/metadata" \
         "$MB_DIR/tools/tmp" "$MB_DIR/http/geoportal" "$GP_DIR/static"
chmod 1770 "$SESSION_SAVE_PATH"
ok "Verzeichnisse bereit"

# -----------------------------------------------------------------------------
step "PHP einrichten"
cp "$REPO_DIR/docker/portal/php/99-geoportal.ini" "$PHP_CONF_DIR/apache2/conf.d/99-geoportal.ini"
cp "$REPO_DIR/docker/portal/php/99-geoportal.ini" "$PHP_CONF_DIR/cli/conf.d/99-geoportal.ini"
# Die Kompatibilitaetsschicht wird ueber auto_prepend_file geladen; der Pfad
# haengt vom Installationsort ab.
sed -i "s#^auto_prepend_file = .*#auto_prepend_file = ${MB_DIR}/core/php8-compat.php#" \
    "$PHP_CONF_DIR/apache2/conf.d/99-geoportal.ini" "$PHP_CONF_DIR/cli/conf.d/99-geoportal.ini"
sed -i "s#^session.save_path = .*#session.save_path = \"${SESSION_SAVE_PATH}\"#" \
    "$PHP_CONF_DIR/apache2/conf.d/99-geoportal.ini" "$PHP_CONF_DIR/cli/conf.d/99-geoportal.ini"
sed -i "s#^error_log = .*#error_log = ${MB_DIR}/log/php_error.log#" \
    "$PHP_CONF_DIR/apache2/conf.d/99-geoportal.ini" "$PHP_CONF_DIR/cli/conf.d/99-geoportal.ini"
ok "PHP $PHP_VERSION eingerichtet (Kompatibilitaetsschicht aktiv)"

# -----------------------------------------------------------------------------
step "Python-Umgebung"
# Ausgehender Proxy auch fuer pip – apt nutzt ihn ueber Acquire::http::Proxy,
# pip kennt diese Einstellung nicht und scheitert sonst mit
# "No matching distribution found".
if [ -n "${MB_HTTP_PROXY_HOST:-}" ] && [ -n "${MB_HTTP_PROXY_PORT:-}" ] \
   && [ -z "${https_proxy:-}${HTTPS_PROXY:-}" ] && ! grep -qs '^proxy' /etc/pip.conf; then
    export https_proxy="http://${MB_HTTP_PROXY_HOST}:${MB_HTTP_PROXY_PORT}"
    export http_proxy="$https_proxy"
    ok "pip nutzt den Proxy ${MB_HTTP_PROXY_HOST}:${MB_HTTP_PROXY_PORT}"
fi
[ -d "$VENV_DIR" ] || python3 -m venv "$VENV_DIR"
"$VENV_DIR/bin/pip" install --quiet --upgrade pip setuptools wheel
"$VENV_DIR/bin/pip" install --quiet -r "$GP_DIR/requirements.txt" \
    || fail "Python-Abhaengigkeiten konnten nicht installiert werden"
ok "Django $("$VENV_DIR/bin/python" -c 'import django;print(django.get_version())')"

# -----------------------------------------------------------------------------
step "Apache einrichten"
a2dismod -f mpm_event mpm_worker >/dev/null 2>&1 || true
a2enmod mpm_prefork "php$PHP_VERSION" rewrite proxy proxy_http headers \
        auth_digest access_compat cgi deflate setenvif expires >/dev/null

# Der VirtualHost enthaelt feste Pfade unter /data; bei abweichendem
# INSTALL_ROOT werden sie hier angepasst.
sed -e "s#/data/mapbender#${MB_DIR}#g" \
    -e "s#/data/GeoPortal.rlp#${GP_DIR}#g" \
    -e "s#/data/access#${ACCESS_DIR}#g" \
    -e 's#^\([[:space:]]*\)ErrorLog[[:space:]]\+/dev/stderr#\1ErrorLog  ${APACHE_LOG_DIR}/error.log#' \
    -e 's#^\([[:space:]]*\)CustomLog[[:space:]]\+/dev/stdout#\1CustomLog ${APACHE_LOG_DIR}/access.log#' \
    "$REPO_DIR/docker/portal/apache/geoportal.conf" > /etc/apache2/sites-available/geoportal.conf
# Nativ: Logs in Dateien (unter systemd gibt es kein /dev/stdout – Apache
# startete sonst nur aus einem Terminal heraus).
mkdir -p /etc/apache2/geoportal.d

# Lokales Wiki: nicht per Proxy auf sich selbst weiterleiten (Endlosschleife),
# sondern den Alias aus dem Debian-Paket (conf-available/mediawiki.conf) nutzen.
if [ "$WITH_WIKI" = "1" ] && [ -f /etc/apache2/conf-available/mediawiki.conf ] \
   && [ "${WIKI_UPSTREAM:-http://127.0.0.1}" = "http://127.0.0.1" ]; then
    sed -i -e 's#^\([[:space:]]*\)ProxyPass[[:space:]]\+/mediawiki .*#\1ProxyPass /mediawiki !#' \
           -e '/^[[:space:]]*ProxyPassReverse[[:space:]]\+\/mediawiki /d' \
        /etc/apache2/sites-available/geoportal.conf
    a2enconf mediawiki >/dev/null 2>&1 || true
    ok "MediaWiki lokal unter /mediawiki"
fi
cp "$REPO_DIR/docker/portal/apache/security-hardening.conf" \
   /etc/apache2/conf-available/geoportal-security.conf

# Die Platzhalter ${...} im VirtualHost werden von Apache aus der Umgebung
# gefuellt; envvars ist die dafuer vorgesehene Stelle.
cat > /etc/apache2/conf-available/geoportal-env.conf <<EOF
# Von deploy/bare-metal/install.sh erzeugt — nicht von Hand aendern.
Define GEOPORTAL_SERVERNAME ${GEOPORTAL_SERVERNAME}
Define GEOPORTAL_ADMIN_EMAIL ${WEBADMIN_EMAIL}
Define APACHE_LOG_LEVEL ${APACHE_LOG_LEVEL:-warn}
Define WIKI_UPSTREAM ${WIKI_UPSTREAM:-http://127.0.0.1}
EOF
# Die Define-Direktiven muessen VOR dem VirtualHost stehen.
sed -i '1i IncludeOptional /etc/apache2/conf-available/geoportal-env.conf' \
    /etc/apache2/sites-available/geoportal.conf

a2dissite 000-default >/dev/null 2>&1 || true
a2ensite geoportal >/dev/null
a2enconf geoportal-security >/dev/null
apache2ctl configtest 2>&1 | grep -qi "syntax ok" \
    && ok "Apache-Konfiguration gueltig" || fail "Apache-Konfiguration fehlerhaft (apache2ctl configtest)"

# Digest-Auth fuer /tools
if [ ! -f "$ACCESS_DIR/.mb_tools" ]; then
    ha1=$(printf '%s:mb_tools:%s' "$MB_TOOLS_USER" "$MB_TOOLS_PASSWORD" | md5sum | cut -d' ' -f1)
    printf '%s:mb_tools:%s\n' "$MB_TOOLS_USER" "$ha1" > "$ACCESS_DIR/.mb_tools"
    chmod 640 "$ACCESS_DIR/.mb_tools"; chown "root:$WEB_GROUP" "$ACCESS_DIR/.mb_tools"
    ok "/tools abgesichert"
fi

# -----------------------------------------------------------------------------
if [ "$WITH_DB" = "1" ]; then
    step "Lokale Datenbank vorbereiten"
    systemctl enable --now postgresql >/dev/null 2>&1 || true
    # Passwort des Administrators setzen, damit die Skripte sich verbinden koennen.
    su - postgres -c "psql -q -c \"ALTER ROLE ${SQL_ADMIN_USER} WITH PASSWORD '${SQL_ADMIN_PASSWORD}'\"" >/dev/null 2>&1
    su - postgres -c "psql -q -tAc \"SELECT 1 FROM pg_database WHERE datname='${SQL_DATABASE}'\"" 2>/dev/null | grep -q 1 \
        || su - postgres -c "createdb -E UTF8 -T template0 '${SQL_DATABASE}'" \
        || warn "Datenbank konnte nicht angelegt werden"
    ok "PostgreSQL bereit"
fi

step "Auf die Datenbank warten"
wait_for_tcp "$SQL_HOST" "$SQL_PORT" 60 "PostgreSQL" || fail "Datenbank nicht erreichbar"

# -----------------------------------------------------------------------------
step "Mapbender-Konfiguration erzeugen"
/opt/geoportal/scripts/render-config.sh || fail "Konfiguration konnte nicht erzeugt werden"

step "PHP-Helfer verteilen"
/opt/geoportal/scripts/install-app-files.sh

if [ "$SKIP_BOOTSTRAP" != "1" ]; then
    step "Datenbank aufsetzen"
    /opt/geoportal/scripts/bootstrap-db.sh || fail "Datenbank-Bootstrap fehlgeschlagen"

    step "Startdienste fuer die Karten-Oberflaechen"
    /opt/geoportal/scripts/register-initial-services.sh || warn "Startdienste konnten nicht registriert werden"

    # Muss NACH der Registrierung laufen: der Startausschnitt wird am
    # Wurzel-Layer des ersten Dienstes der Oberflaeche gesetzt.
    step "Karten-Oberflaechen einrichten"
    /opt/geoportal/scripts/qualify-guis.sh || warn "Oberflaechen konnten nicht eingerichtet werden"
fi

# -----------------------------------------------------------------------------
step "Django vorbereiten"
cd "$GP_DIR"
"$VENV_DIR/bin/python" manage.py migrate --noinput || fail "Django-Migration fehlgeschlagen"
"$VENV_DIR/bin/python" manage.py collectstatic --noinput --clear >/dev/null \
    || fail "collectstatic fehlgeschlagen"
"$VENV_DIR/bin/python" manage.py compilemessages >/dev/null 2>&1 \
    || warn "compilemessages meldete Probleme"
[ -f "$MB_DIR/tools/i18n_update_mo.sh" ] && \
    (cd "$MB_DIR/tools" && sh ./i18n_update_mo.sh >/dev/null 2>&1) || true
chown -R "$WEB_USER:$WEB_GROUP" "$GP_DIR/static"
ok "Django bereit"

# -----------------------------------------------------------------------------
step "systemd-Unit fuer gunicorn"
sed -e "s#@GP_DIR@#${GP_DIR}#g" \
    -e "s#@VENV_DIR@#${VENV_DIR}#g" \
    -e "s#@ENV_FILE@#${ENV_FILE}#g" \
    -e "s#@WEB_USER@#${WEB_USER}#g" \
    "$SCRIPT_DIR/systemd/geoportal-gunicorn.service" > /etc/systemd/system/geoportal-gunicorn.service
systemctl daemon-reload
systemctl enable --now geoportal-gunicorn >/dev/null 2>&1
sleep 3
systemctl is-active --quiet geoportal-gunicorn \
    && ok "gunicorn laeuft" || warn "gunicorn startet nicht (systemctl status geoportal-gunicorn)"

step "Regelmaessige Aufgaben einrichten"
sed -e "s#/data/mapbender#${MB_DIR}#g" \
    "$SCRIPT_DIR/../cron/geoportal-cron" > /etc/cron.d/geoportal
chmod 644 /etc/cron.d/geoportal
# Die Aufgaben lesen ihre Verbindungsdaten aus dieser Datei -- cron erbt die
# Umgebung des Installationslaufs nicht.
[ -f /etc/geoportal/geoportal.env ] \
    || warn "/etc/geoportal/geoportal.env fehlt -- die Cronjobs finden die Datenbank nicht"
# Ohne laufenden Dienst passiert trotz crontab nichts.
systemctl enable --now cron >/dev/null 2>&1 \
    && ok "Cronjobs unter /etc/cron.d/geoportal, cron laeuft" \
    || warn "Cronjobs eingetragen, aber der cron-Dienst laeuft nicht" 

if [ -n "${SITE_HOOK:-}" ]; then
    step "Standortanpassungen: $SITE_HOOK"
    [ -x "$SITE_HOOK" ] || fail "Standort-Skript nicht ausfuehrbar: $SITE_HOOK"
    "$SITE_HOOK" || fail "Standort-Skript meldete einen Fehler"
    ok "Standortanpassungen angewendet"
fi

step "Apache neu starten"
systemctl restart apache2 && ok "Apache laeuft" || fail "Apache startet nicht"

# -----------------------------------------------------------------------------
step "Abschlusspruefung"
sleep 2
code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1/" || echo 000)
if [ "$code" = "200" ]; then
    ok "Portal antwortet (HTTP $code)"
else
    warn "Portal antwortet mit HTTP $code — Protokolle pruefen:"
    warn "  journalctl -u geoportal-gunicorn -n 50"
    warn "  tail -50 ${MB_DIR}/log/php_error.log"
fi

cat <<EOF

==============================================================================
 Installation abgeschlossen
==============================================================================
  Portal        http://${GEOPORTAL_HOSTNAME}/
  Mapbender     http://${GEOPORTAL_HOSTNAME}/mapbender/frames/login.php
  Anmeldung     root / root   (bitte sofort aendern)

  Konfiguration ${ENV_FILE}
  Protokolle    ${MB_DIR}/log/php_error.log
                journalctl -u geoportal-gunicorn

  Pruefen       python3 ${REPO_DIR}/tests/functional_test.py --base http://${GEOPORTAL_HOSTNAME}

  Nach Aenderungen an ${ENV_FILE}:
      MB_FORCE_MBCONF=1 /opt/geoportal/scripts/render-config.sh
      systemctl restart apache2 geoportal-gunicorn
  (MB_FORCE_CONFIG=1 erzeugt ALLE conf-Dateien neu und ueberschreibt eigene Werte)

  Testbetrieb unter der IP / Umschalten auf den Produktivnamen:
      /opt/geoportal/scripts/switch-hostname.sh --help
==============================================================================
EOF
