#!/bin/bash
# =============================================================================
#  Startsequenz des Portal-Containers.
#
#  Bewusst duenn: die eigentliche Arbeit (Konfiguration erzeugen, Datenbank
#  aufsetzen) liegt in /opt/geoportal/scripts/ und wird von der nativen
#  Debian-Installation (deploy/bare-metal/install.sh) genauso aufgerufen.
#  Hier stehen nur die Dinge, die es ausschliesslich im Container gibt.
# =============================================================================
set -euo pipefail
. /opt/geoportal/scripts/lib/common.sh

export APACHE_LOG_LEVEL="${APACHE_LOG_LEVEL:-warn}"
export GUNICORN_WORKERS="${GUNICORN_WORKERS:-4}"
export GUNICORN_LOGLEVEL="${GUNICORN_LOGLEVEL:-info}"
export GEOPORTAL_SERVERNAME GEOPORTAL_ADMIN_EMAIL="${WEBADMIN_EMAIL}"
# Ziel fuer den /mediawiki-Proxy im VHost (Dienstname im Compose-Netz oder
# externe Adresse bei getrenntem Wiki-Server).
export WIKI_UPSTREAM="${WIKI_UPSTREAM:-http://mediawiki}"

# -----------------------------------------------------------------------------
# 1. Datenbank abwarten (kann in einem anderen Container oder Host liegen)
# -----------------------------------------------------------------------------
step "Warte auf PostgreSQL (${SQL_HOST}:${SQL_PORT})"
wait_for_tcp "$SQL_HOST" "$SQL_PORT" 120 "PostgreSQL" || fail "PostgreSQL nicht erreichbar"
ok "PostgreSQL erreichbar"

# -----------------------------------------------------------------------------
# 2. Laufzeitverzeichnisse und Rechte
#    Volumes werden bei Erstanlage als root angelegt; Apache/PHP laeuft als
#    www-data und muss Sessions, tmp und Logs schreiben koennen.
# -----------------------------------------------------------------------------
step "Richte Laufzeitverzeichnisse ein"
mkdir -p "$SESSION_SAVE_PATH" "$ACCESS_DIR" \
         "$MB_DIR/http/tmp/wmc" "$MB_DIR/log" "$MB_DIR/metadata" "$MB_DIR/tools/tmp" \
         "$MB_DIR/http/geoportal/preview" "$MB_DIR/http/geoportal/news" \
         "$GP_DIR/static"
touch "$MB_DIR/log/php_error.log"
chown -R "$WEB_USER:$WEB_GROUP" \
         "$SESSION_SAVE_PATH" "$MB_DIR/http/tmp" "$MB_DIR/log" "$MB_DIR/metadata" \
         "$MB_DIR/tools/tmp" "$MB_DIR/http/geoportal/preview" \
         "$MB_DIR/http/geoportal/news" 2>/dev/null || true
chmod 1770 "$SESSION_SAVE_PATH"
ok "Verzeichnisse bereit"

# Digest-Auth fuer /tools (im Original per htdigest in install.bash)
if [ ! -f "$ACCESS_DIR/.mb_tools" ]; then
    step "Sichere /tools per Digest-Auth ab"
    ha1=$(printf '%s:mb_tools:%s' "$MB_TOOLS_USER" "$MB_TOOLS_PASSWORD" | md5sum | cut -d' ' -f1)
    printf '%s:mb_tools:%s\n' "$MB_TOOLS_USER" "$ha1" > "$ACCESS_DIR/.mb_tools"
    chmod 640 "$ACCESS_DIR/.mb_tools"
    chown "root:$WEB_GROUP" "$ACCESS_DIR/.mb_tools"
    ok "/tools abgesichert (Nutzer $MB_TOOLS_USER)"
fi

# -----------------------------------------------------------------------------
# 3. Mapbender-Konfiguration erzeugen
# -----------------------------------------------------------------------------
step "Erzeuge Mapbender-Konfiguration"
/opt/geoportal/scripts/render-config.sh

step "Verteile die von GeoPortal.rlp bereitgestellten PHP-Helfer"
/opt/geoportal/scripts/install-app-files.sh

# -----------------------------------------------------------------------------
# 4. Datenbank aufsetzen (idempotent)
# -----------------------------------------------------------------------------
if [ "${SKIP_DB_BOOTSTRAP:-0}" != "1" ]; then
    step "Pruefe/initialisiere Datenbank"
    /opt/geoportal/scripts/bootstrap-db.sh || fail "Datenbank-Bootstrap fehlgeschlagen"

    # Ohne einen zugeordneten Dienst bricht Mapbender beim Aufbau des
    # Kartenrahmens ab — es leitet den Kartenausschnitt aus dem ersten Dienst
    # der Oberflaeche ab.
    step "Startdienste fuer die Karten-Oberflaechen"
    /opt/geoportal/scripts/register-initial-services.sh || warn "Startdienste konnten nicht registriert werden"

    # Muss NACH der Registrierung laufen: der Startausschnitt wird am
    # Wurzel-Layer des ersten Dienstes der Oberflaeche gesetzt.
    step "Karten-Oberflaechen einrichten"
    /opt/geoportal/scripts/qualify-guis.sh || warn "Oberflaechen konnten nicht eingerichtet werden"
fi

# -----------------------------------------------------------------------------
# 5. Django vorbereiten
# -----------------------------------------------------------------------------
cd "$GP_DIR"

step "Django-Migrationen"
python manage.py migrate --noinput || fail "Django-Migration fehlgeschlagen"

step "Statische Dateien einsammeln"
python manage.py collectstatic --noinput --clear > /dev/null || fail "collectstatic fehlgeschlagen"
ok "$(find "$GP_DIR/static" -type f | wc -l) statische Dateien"

step "Uebersetzungskataloge kompilieren"
python manage.py compilemessages > /dev/null 2>&1 || warn "compilemessages meldete Probleme (nicht kritisch)"

# Mapbender-Gettext-Kataloge (install.bash Zeile 497)
if [ -f "$MB_DIR/tools/i18n_update_mo.sh" ]; then
    (cd "$MB_DIR/tools" && sh ./i18n_update_mo.sh > /dev/null 2>&1) || warn "i18n_update_mo.sh meldete Probleme"
fi

chown -R "$WEB_USER:$WEB_GROUP" "$GP_DIR/static"

printf "${_GREEN}=====================================================${_NC}\n"
printf "${_GREEN} GeoPortal ist bereit${_NC}\n"
printf "  PHP      : %s\n" "$(php -r 'echo PHP_VERSION;')"
printf "  Python   : %s\n" "$(python -V 2>&1 | cut -d' ' -f2)"
printf "  Django   : %s\n" "$(python -c 'import django;print(django.get_version())' 2>/dev/null || echo '?')"
printf "  Datenbank: %s@%s:%s\n" "$SQL_DATABASE" "$SQL_HOST" "$SQL_PORT"
printf "  Sessions : %s (%s)\n" "$SESSION_NAME" "$SESSION_BACKEND"
printf "${_GREEN}=====================================================${_NC}\n"

exec "$@"
