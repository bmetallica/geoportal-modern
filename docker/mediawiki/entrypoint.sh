#!/bin/bash
# =============================================================================
#  MediaWiki-Erstinstallation und Konfiguration.
#
#  Ersetzt install.bash Zeile 1017-1050 (dort: Debian-Paket + mysql-Import eines
#  vorbereiteten Dumps + LocalSettings.php aus resources/systemconfigs).
#  Hier wird stattdessen der offizielle Installer benutzt und anschliessend der
#  geoportal-spezifische Teil angehaengt — das ist versionsfest, waehrend ein
#  fertiger SQL-Dump an ein bestimmtes MediaWiki-Schema gebunden waere.
# =============================================================================
set -euo pipefail

MW=/var/lib/mediawiki
LS="$MW/LocalSettings.php"

echo "==> Warte auf MariaDB (${MEDIAWIKI_DB_HOST})"
for i in $(seq 1 60); do
    mariadb -h "$MEDIAWIKI_DB_HOST" -u "$MEDIAWIKI_DB_USER" -p"$MEDIAWIKI_DB_PASSWORD" \
            -e "SELECT 1" "$MEDIAWIKI_DB_NAME" >/dev/null 2>&1 && break
    [ "$i" = 60 ] && { echo "FEHLER: MariaDB nicht erreichbar" >&2; exit 1; }
    sleep 2
done
echo " ok MariaDB erreichbar"

if [ ! -f "$LS" ]; then
    echo "==> MediaWiki-Erstinstallation"
    php "$MW/maintenance/run.php" install \
        --dbtype=mysql \
        --dbserver="$MEDIAWIKI_DB_HOST" \
        --dbname="$MEDIAWIKI_DB_NAME" \
        --dbuser="$MEDIAWIKI_DB_USER" \
        --dbpass="$MEDIAWIKI_DB_PASSWORD" \
        --server="$MEDIAWIKI_SERVER" \
        --scriptpath="$MEDIAWIKI_SCRIPTPATH" \
        --lang=de \
        --pass="$MEDIAWIKI_ADMIN_PASSWORD" \
        --confpath="$MW" \
        "$MEDIAWIKI_SITENAME" "$MEDIAWIKI_ADMIN_USER"

    # -------------------------------------------------------------------------
    # Geoportal-spezifische Ergaenzungen.
    # Uebernommen aus resources/systemconfigs/LocalSettings.php der
    # Altinstallation — nur die Einstellungen, die das Portal wirklich braucht.
    # -------------------------------------------------------------------------
    cat >> "$LS" <<'PHPEOF'

# ===== GeoPortal-Anpassungen ================================================

# Das Portal holt Artikel serverseitig ab und bettet nur den Inhaltsbereich ein
# (useroperations_helper.get_wiki_body_content sucht ".mw-parser-output").
# Vector 2022 liefert diese Klasse ebenso wie die alten Skins.
$wgDefaultSkin = "vector-2022";

# Leserechte oeffentlich, Schreiben nur fuer angemeldete Redakteure —
# entspricht den Vorgaben der Altinstallation.
$wgGroupPermissions['*']['read']          = true;
$wgGroupPermissions['*']['edit']          = false;
$wgGroupPermissions['*']['createaccount'] = false;

# Das Portal ruft die API an (mwclient) und liest Kategorien aus, um interne
# von externen Artikeln zu unterscheiden (settings.INTERNAL_PAGES_CATEGORY).
$wgEnableAPI      = true;
$wgEnableWriteAPI = true;

# Artikel werden im Portal per iframe/Serverabruf eingebunden.
$wgBreakFrames = false;

# Uploads fuer Bilder in Hilfeartikeln
$wgEnableUploads = true;
$wgUseImageMagick = true;
$wgImageMagickConvertCommand = "/usr/bin/convert";

# Kurze URLs wie /mediawiki/index.php/Seitenname (so ruft das Portal ab)
$wgArticlePath = "$wgScriptPath/index.php/$1";
$wgUsePathInfo = true;

# Hinter dem Portal-Proxy: echte Client-IP und korrekte URL-Erzeugung
$wgUsePrivateIPs = false;
PHPEOF

    echo "==> Lege Startseiten fuer das Portal an"
    # Die Navigation der Altinstallation verweist auf diese Artikel; ohne sie
    # laufen die entsprechenden Portalseiten in einen 404.
    for page in Hilfe Meldungen Impressum Datenschutz Barrierefreiheit; do
        printf "'''%s'''\n\nPlatzhalterseite der Erstinstallation. Inhalt im Wiki pflegen.\n\n[[Kategorie:%s]]\n" \
            "$page" "${MEDIAWIKI_INTERNAL_CATEGORY:-Portalseite}" \
        | php "$MW/maintenance/run.php" edit \
              --user="$MEDIAWIKI_ADMIN_USER" \
              --summary="Erstanlage durch Installationsroutine" \
              "$page" >/dev/null 2>&1 || echo "  !! Seite $page konnte nicht angelegt werden"
    done
    echo " ok MediaWiki eingerichtet"
else
    echo "==> MediaWiki bereits eingerichtet — fuehre Schema-Update aus"
    php "$MW/maintenance/run.php" update --quick >/dev/null 2>&1 || echo "  !! update.php meldete Probleme"
fi

# -----------------------------------------------------------------------------
# Server-Adresse bei jedem Start nachziehen
#
# $wgServer wird bei der Erstinstallation in LocalSettings.php geschrieben und
# bleibt danach stehen. MediaWiki baut daraus alle absoluten Links. Aendert sich
# die Adresse des Portals — etwa weil es nicht mehr nur unter localhost, sondern
# unter seiner LAN-Adresse erreichbar sein soll — zeigen saemtliche Links im
# eingebetteten Wiki weiterhin auf die alte Adresse und laufen ins Leere.
#
# Der Wert wird deshalb bei jedem Start aus MEDIAWIKI_SERVER neu gesetzt.
# -----------------------------------------------------------------------------
if [ -f "$LS" ] && [ -n "${MEDIAWIKI_SERVER:-}" ]; then
    current=$(grep -oP '(?<=^\$wgServer = ")[^"]*' "$LS" 2>/dev/null | head -1)
    if [ "$current" != "$MEDIAWIKI_SERVER" ]; then
        sed -i "s#^\$wgServer = \".*\";#\$wgServer = \"${MEDIAWIKI_SERVER}\";#" "$LS"
        # $wgCanonicalServer wird fuer Benachrichtigungen und Feeds benutzt und
        # faellt sonst auf den alten Wert zurueck.
        if grep -q '^\$wgCanonicalServer' "$LS"; then
            sed -i "s#^\$wgCanonicalServer = \".*\";#\$wgCanonicalServer = \"${MEDIAWIKI_SERVER}\";#" "$LS"
        else
            echo "\$wgCanonicalServer = \"${MEDIAWIKI_SERVER}\";" >> "$LS"
        fi
        echo "==> Server-Adresse angepasst: ${current:-–} -> ${MEDIAWIKI_SERVER}"
    fi
fi

chown -R www-data:www-data "$MW/images" 2>/dev/null || true

exec "$@"
