#!/bin/bash
# =============================================================================
#  Verteilt die Dateien, die GeoPortal.rlp im Mapbender-Baum ablegen muss.
#
#  Ersetzt install.bash Zeile 948-952 bzw. update.bash Zeile 195. Die beiden
#  Projekte sind an diesen Stellen verzahnt: GeoPortal.rlp bringt PHP-Helfer
#  mit, die unter der Mapbender-Adresse erreichbar sein muessen.
#
#  Wird sowohl vom Container-Start als auch von der nativen Installation
#  aufgerufen. Idempotent.
# =============================================================================
set -euo pipefail
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"

# -----------------------------------------------------------------------------
# 1. Interner PHP-Helfer fuer die GUI-Aufloesung
#
#    Geoportal/utils/php_session_data.py ruft "127.0.0.1/local/guiapi.php" auf,
#    um die in der PHP-Session hinterlegten GUI-Kennungen in Namen aufzuloesen.
#    Die Datei liegt in GeoPortal.rlp, muss aber unter dem Mapbender-Verzeichnis
#    ausgeliefert werden — der Webserver bildet sie auf /local ab und
#    beschraenkt den Zugriff auf 127.0.0.1.
#
#    Ohne diesen Schritt liefert /local/guiapi.php einen 404 und angemeldete
#    Nutzer sehen im Portal nur die Standardoberflaeche statt ihrer eigenen.
# -----------------------------------------------------------------------------
mkdir -p "$MB_DIR/http/local"
if [ -f "$GP_DIR/resources/scripts/guiapi.php" ]; then
    cp -a "$GP_DIR/resources/scripts/guiapi.php" "$MB_DIR/http/local/guiapi.php"
    ok "guiapi.php nach $MB_DIR/http/local/ kopiert"
else
    warn "guiapi.php nicht gefunden — GUI-Aufloesung fuer angemeldete Nutzer faellt aus"
fi

# -----------------------------------------------------------------------------
# 2. Wartungs-SQL (Cronjob loescht nicht aktivierte Konten)
# -----------------------------------------------------------------------------
if [ -f "$GP_DIR/resources/sql/delete_inactive_users.sql" ]; then
    mkdir -p "$MB_DIR/resources/db"
    cp -a "$GP_DIR/resources/sql/delete_inactive_users.sql" \
          "$MB_DIR/resources/db/delete_inactive_users.sql"
fi

# -----------------------------------------------------------------------------
# 3. Sicherungskopie der erzeugten Konfiguration
# -----------------------------------------------------------------------------
if [ -f "$MB_DIR/conf/mapbender.conf" ] && [ ! -f "$MB_DIR/conf/mapbender.conf.backup" ]; then
    cp -a "$MB_DIR/conf/mapbender.conf" "$MB_DIR/conf/mapbender.conf.backup"
fi

chown -R "$WEB_USER:$WEB_GROUP" "$MB_DIR/http/local" 2>/dev/null || true
