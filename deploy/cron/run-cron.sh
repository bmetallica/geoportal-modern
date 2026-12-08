#!/bin/bash
# =============================================================================
#  Einstiegspunkt für alle regelmäßigen Aufgaben.
#
#  Bündelt die Aufrufe aus deploy/cron/geoportal-cron an einer Stelle. Vorteil
#  gegenüber der Altinstallation, die jeden Befehl direkt in die crontab
#  schrieb: die Verbindungsdaten stehen nur einmal (in der Umgebungsdatei), und
#  dieselben Aufgaben lassen sich im Container ohne cron-Dienst auslösen.
#
#  Aufruf:
#      run-cron.sh metadata          ISO-Metadaten erzeugen und qualifizieren
#      run-cron.sh scheduler         geplante Mapbender-Aufgaben
#      run-cron.sh matview <name>    materialisierte Sicht aktualisieren
#                                    (application|wms|wfs|dataset|wmc)
#      run-cron.sh monitor           Capabilities der Dienste prüfen
#      run-cron.sh cleanup-users     nicht aktivierte Konten entfernen
#      run-cron.sh clearsessions     abgelaufene Django-Sitzungen loeschen
#      run-cron.sh cleanup           temporäre Dateien aufräumen
#      run-cron.sh all-matviews      alle Sichten nacheinander
# =============================================================================
set -uo pipefail

# Umgebung laden — bei nativer Installation aus /etc/geoportal/geoportal.env,
# im Container sind die Variablen bereits gesetzt.
if [ -f /etc/geoportal/geoportal.env ]; then
    set -a; . /etc/geoportal/geoportal.env; set +a
fi
. "$(dirname "$(readlink -f "$0")")/../../scripts/lib/common.sh" 2>/dev/null \
    || . /opt/geoportal/scripts/lib/common.sh

: "${INTERNAL_BASE_URL:=http://127.0.0.1}"
TASK="${1:-}"; shift || true

run_sql_file() {
    local f="$1"
    [ -f "$f" ] || { warn "SQL-Datei fehlt: $f"; return 1; }
    PGPASSWORD="$SQL_PASSWORD" PGOPTIONS='--client-min-messages=warning' \
        psql -q -h "$SQL_HOST" -p "$SQL_PORT" -U "$SQL_USER" -d "$SQL_DATABASE" -f "$f"
}

case "$TASK" in

    metadata)
        # Die Altinstallation rief dafür zwei erzeugte Hilfsskripte auf
        # (cronjobs/generateMetadata.sh und qualifyMetadata.sh). Deren Inhalt
        # steht jetzt direkt hier.
        curl -sS --max-time 3600 "${INTERNAL_BASE_URL}/mapbender/php/mod_exportISOMetadata.php?Type=ALL" >/dev/null \
            && ok "Metadaten erzeugt" || warn "Metadatenerzeugung fehlgeschlagen"
        php -f "$MB_DIR/tools/mod_qualifyPersistedMetadataXml.php" >/dev/null 2>&1 \
            && ok "Metadaten qualifiziert" || warn "Qualifizierung fehlgeschlagen"
        ;;

    scheduler)
        php -f "$MB_DIR/tools/mod_runScheduler.php" \
            && ok "Aufgabenplaner ausgefuehrt" || warn "Aufgabenplaner fehlgeschlagen"
        ;;

    matview)
        name="${1:-}"
        case "$name" in
            application|wms|wfs|dataset|wmc)
                run_sql_file "$MB_DIR/resources/db/materialize_${name}_view.sql" \
                    && ok "Sicht '$name' aktualisiert" || warn "Sicht '$name' fehlgeschlagen"
                ;;
            *) fail "Unbekannte Sicht: '$name' (application|wms|wfs|dataset|wmc)" ;;
        esac
        ;;

    all-matviews)
        for v in application wms wfs dataset wmc; do
            "$0" matview "$v"
        done
        ;;

    monitor)
        # Prüft die Capabilities aller registrierten Dienste. Die
        # Altinstallation schrieb den Gruppenbezug in ein erzeugtes Shellskript;
        # er kommt jetzt aus der Umgebung.
        if [ -f /tmp/wmsmonitorlock ]; then
            warn "Ueberwachung laeuft bereits (/tmp/wmsmonitorlock) — uebersprungen"
            exit 0
        fi
        touch /tmp/wmsmonitorlock
        trap 'rm -f /tmp/wmsmonitorlock' EXIT
        php -f "$MB_DIR/tools/mod_monitorCapabilities_main.php" "group:${MB_SUBADMIN_GROUP_ID}" >/dev/null \
            && ok "Dienste geprueft" || warn "Dienstpruefung fehlgeschlagen"
        ;;

    cleanup-users)
        run_sql_file "$MB_DIR/resources/db/delete_inactive_users.sql" \
            && ok "nicht aktivierte Konten entfernt" || warn "Aufraeumen fehlgeschlagen"
        ;;

    clearsessions)
        # django_session waechst sonst unbegrenzt (Praxis: ~20 Mio. Zeilen,
        # mehrere GB nach einigen Jahren).
        gp="${GP_DIR:-/data/GeoPortal.rlp}"
        py="${VENV_DIR:-/opt/venv}/bin/python"
        (cd "$gp" && "$py" manage.py clearsessions) \
            && ok "abgelaufene Sitzungen geloescht" || warn "clearsessions fehlgeschlagen"
        ;;

    cleanup)
        find "$MB_DIR/tools/tmp" -type f -print0 2>/dev/null | xargs -0 -r rm -f
        find "$MB_DIR/http/tmp" -maxdepth 1 -name '*.*' -mmin +40 -type f -print0 2>/dev/null | xargs -0 -r rm -f
        find "$MB_DIR/http/tmp/wmc" -mmin +40 -type f -print0 2>/dev/null | xargs -0 -r rm -f
        find "$MB_DIR/log" -name '*.log' -mmin +40 -type f -print0 2>/dev/null | xargs -0 -r rm -f
        ok "temporaere Dateien aufgeraeumt"
        ;;

    ""|-h|--help)
        sed -n '2,25p' "$0" | sed 's/^# \?//'
        ;;

    *)
        fail "Unbekannte Aufgabe: '$TASK' (--help fuer die Uebersicht)"
        ;;
esac
