#!/bin/bash
# =============================================================================
#  Datenbank-Bootstrap — ersetzt install.bash Zeile 336-492.
#
#  Idempotent: erkennt an einer Markertabelle, ob das Schema bereits vorhanden
#  ist, und macht dann nichts. Erzwingen mit DB_FORCE_BOOTSTRAP=1.
#
#  Reihenfolge und SQL-Dateien entsprechen exakt der Altinstallation. Geaendert
#  wurden nur die Stellen, die unter PostgreSQL 17 / PostGIS 3.5 nicht mehr
#  funktionieren — jede davon ist unten kommentiert.
# =============================================================================
set -euo pipefail
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"

MB="$MB_DIR"
GP="$GP_DIR"
SCRIPT_DIR="$(dirname "$(readlink -f "$0")")"
WORK=$(mktemp -d /tmp/db-bootstrap.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

# -----------------------------------------------------------------------------
# Rollenmodell
#
# Wie in der Altinstallation gibt es zwei Datenbankrollen:
#   SQL_ADMIN_USER (postgres)  — Superuser, nur fuer Einrichtung und Migration
#   SQL_USER (mapbenderdbuser) — Anwendungsnutzer, damit laufen Django und PHP
#
# Das ist nicht bloss Kosmetik: die mitgelieferten Schema-Dateien enthalten
# rund 40 "ALTER TABLE ... OWNER TO postgres"-Anweisungen. Ohne die Rolle
# "postgres" laufen sie ins Leere, und die Tabelleneigentuemer stimmen nicht.
# Ausserdem lassen sich Dumps einer Altinstanz so ohne Umschreiben einspielen.
# -----------------------------------------------------------------------------
ADM="psql -v ON_ERROR_STOP=0 -q -h $SQL_HOST -p $SQL_PORT -U $SQL_ADMIN_USER -d $SQL_DATABASE"
ADM_STRICT="psql -v ON_ERROR_STOP=1 -q -h $SQL_HOST -p $SQL_PORT -U $SQL_ADMIN_USER -d $SQL_DATABASE"
export PGPASSWORD="$SQL_ADMIN_PASSWORD"

# -----------------------------------------------------------------------------
# Bereits initialisiert?
# -----------------------------------------------------------------------------
already=$($ADM -tAc "SELECT to_regclass('mapbender.gui') IS NOT NULL" 2>/dev/null || echo f)
if [ "$already" = "t" ] && [ "${DB_FORCE_BOOTSTRAP:-0}" != "1" ]; then
    guis=$($ADM -tAc "SELECT count(*) FROM mapbender.gui" 2>/dev/null || echo 0)
    ok "Mapbender-Schema vorhanden ($guis GUIs) — Bootstrap uebersprungen"
    exit 0
fi

step "Erstinitialisierung der Mapbender-Datenbank"

# -----------------------------------------------------------------------------
# 1. Anwendungsnutzer anlegen (install.bash Zeile 342-343)
# -----------------------------------------------------------------------------
step "Anwendungsnutzer $SQL_USER"
$ADM <<SQL > /dev/null 2>&1 || true
DO \$\$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '$SQL_USER') THEN
        CREATE ROLE "$SQL_USER" LOGIN PASSWORD '$SQL_PASSWORD';
    ELSE
        ALTER ROLE "$SQL_USER" LOGIN PASSWORD '$SQL_PASSWORD';
    END IF;
END
\$\$;
SQL

# -----------------------------------------------------------------------------
# 2. PostGIS und Schemata
#    install.bash spielte postgis.sql / spatial_ref_sys.sql / topology.sql als
#    Dateien ein. Diese Dateien liefert PostGIS 3.5 nicht mehr aus; der
#    unterstuetzte Weg ist CREATE EXTENSION. Ergebnis ist dasselbe.
# -----------------------------------------------------------------------------
step "PostGIS-Erweiterungen und Schemata"
$ADM_STRICT <<SQL
CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS postgis_topology;
CREATE SCHEMA IF NOT EXISTS django    AUTHORIZATION "$SQL_USER";
CREATE SCHEMA IF NOT EXISTS mapbender;
SQL
$ADM_STRICT -c "ALTER DATABASE \"$SQL_DATABASE\" SET search_path TO mapbender,public,pg_catalog,topology"
ok "PostGIS $($ADM -tAc 'SELECT postgis_lib_version()') · Schemata django, mapbender"

# Der dritte Teil von legacy.sql: die PostGIS-1.x-Funktionsnamen. Diese Datei
# spielte install.bash noch ein (Zeile 345); PostGIS 3.x liefert sie nicht mehr.
# Ohne sie bricht bereits das Schema-Update 2.7rc1 -> 2.7rc2 ab
# ("function ndims(geometry) does not exist") und die Metadatentabellen fehlen.
step "PostGIS-Kompatibilitaetsschicht (Altfunktionsnamen)"
PGOPTIONS='--client-min-messages=notice' $ADM -f "$SCRIPT_DIR/sql/postgis-legacy-compat.sql" 2>&1 \
    | grep -aE 'HINWEIS|NOTICE' | sed 's/^/     /' || true

# -----------------------------------------------------------------------------
# Ab hier: alle Schema-Dateien mit administrativen Rechten einspielen, so wie
# install.bash sie als "sudo -u postgres psql" ausgefuehrt hat.
# -----------------------------------------------------------------------------
#
# Die mitgelieferten Schemadateien sind nicht fuer eine Neuinstallation
# geschrieben, sondern fuer ein Update einer bestehenden Datenbank. Auf einer
# leeren Datenbank erzeugen sie daher zwangslaeufig Fehler, die folgenlos sind
# (DROP auf noch nicht existierende Views, doppelte Spalten, GUI-Elemente vor
# ihrer GUI). Genau dieses Verhalten hatte auch die Altinstallation.
#
# Statt das zu verschweigen werden alle Fehler gesammelt und am Ende in
# "erwartet" und "unerwartet" getrennt. Nur letztere sind ein Problem.
ERRLOG="$WORK/errors.log"
: > "$ERRLOG"

run_sql() {
    local f="$1"
    [ -f "$f" ] || { warn "fehlt: $(basename "$f")"; return 0; }
    PGOPTIONS='--client-min-messages=warning -c search_path=mapbender,public,topology' \
        psql -q -h "$SQL_HOST" -p "$SQL_PORT" -U "$SQL_ADMIN_USER" -d "$SQL_DATABASE" -f "$f" \
        2>&1 | grep -aE '(ERROR|FEHLER):' >> "$ERRLOG" || true
}
PSQL="$ADM"

# -----------------------------------------------------------------------------
# 3. Mapbender-Basisschema und Daten (install.bash Zeile 365-367)
# -----------------------------------------------------------------------------
step "Mapbender-Basisschema 2.5"
run_sql "$MB/resources/db/pgsql/pgsql_schema_2.5.sql"
run_sql "$MB/resources/db/pgsql/UTF-8/pgsql_data_2.5.sql"
run_sql "$MB/resources/db/pgsql/pgsql_serial_set_sequences_2.5.sql"

# -----------------------------------------------------------------------------
# 4. Schema-Updates 2.5 -> 2.8 (install.bash Zeile 368-380, exakte Reihenfolge)
# -----------------------------------------------------------------------------
step "Schema-Updates 2.5 -> 2.8"
U="$MB/resources/db/pgsql/UTF-8/update"
for u in \
    update_2.5_to_2.5.1rc1 \
    update_2.5.1rc1_to_2.5.1 \
    update_2.5.1_to_2.6rc1 \
    update_2.6rc1_to_2.6 \
    update_2.6_to_2.6.1 \
    update_2.6.1_to_2.6.2 \
    update_2.6.2_to_2.7rc1 \
    update_2.7rc1_to_2.7rc2 \
    update_2.7.1_to_2.7.2 \
    update_2.7.2_to_2.7.3 \
    update_2.7.3_to_2.7.4 \
    update_2.7.4_to_2.8 \
    update_2.8 ; do
    run_sql "$U/${u}_pgsql_UTF-8.sql"
done
ok "Schemastand 2.8"

# -----------------------------------------------------------------------------
# 5. Geoportal-Anpassung Teil 1 (install.bash Zeile 383-397)
#    Variablensubstitution wie im Original.
# -----------------------------------------------------------------------------
step "Geoportal-Anpassung (Teil 1)"
sub_vars() {
    sed -e "s/\${mapbender_guest_user_id}/${MB_GUEST_USER_ID}/g" \
        -e "s/\${mapbender_guest_group_id}/${MB_GUEST_GROUP_ID}/g" \
        -e "s/\${mapbender_subadmin_group_id}/${MB_SUBADMIN_GROUP_ID}/g" \
        -e "s/\${mapbender_subadmin_default_user_id}/${MB_SUBADMIN_USER_ID}/g" \
        -e "s/\${mapbender_subadmin_default_group_id}/${MB_SUBADMIN_DEFAULT_GROUP_ID}/g" \
        -e "s/\${default_gui_name}/${DEFAULT_GUI}/g" \
        -e "s/\${extended_search_default_gui_name}/${EXTENDED_SEARCH_GUI}/g" \
        -e "s/\${mapbender_database_user}/${SQL_USER}/g" \
        -e "s/\$mapbender_database_user/${SQL_USER}/g" \
        "$1" > "$2"
}
sub_vars "$GP/resources/sql/geoportal_database_adoption_1.sql" "$WORK/adoption_1.sql"
run_sql "$WORK/adoption_1.sql"

# -----------------------------------------------------------------------------
# 6. GUIs anlegen (install.bash Zeile 400-441)
# -----------------------------------------------------------------------------
step "GUI-Definitionen"
# Standard-GUI und 2019er-Variante — Name aus der Umgebung
sed "s/Geoportal-RLP/${DEFAULT_GUI}/g"           "$MB/resources/db/gui_Geoportal-RLP.sql"      > "$WORK/gui_default.sql"
sed "s/Geoportal-RLP_2019/${DEFAULT_GUI}_2019/g" "$MB/resources/db/gui_Geoportal-RLP_2019.sql" > "$WORK/gui_2019.sql"
sed "s/Geoportal-RLP_erwSuche2/${EXTENDED_SEARCH_GUI}/g" \
    "$MB/resources/db/gui_Geoportal-RLP_erwSuche2.sql" > "$WORK/gui_erwsuche.sql"
run_sql "$WORK/gui_default.sql"
run_sql "$WORK/gui_2019.sql"
run_sql "$WORK/gui_erwsuche.sql"

# Digitalisier-Modul: Positionskorrektur (install.bash Zeile 432)
$PSQL -c "UPDATE mapbender.gui_element SET e_pos = '3' WHERE e_id = 'kml' AND fkey_gui_id = '${DEFAULT_GUI}'" > /dev/null 2>&1 || true

# Administrative GUIs (install.bash Zeile 434-441)
for g in gui_Owsproxy_csv gui_admin_wms_metadata gui_admin_wfs_metadata \
         gui_admin_wmc_metadata gui_admin_metadata gui_admin_ows_scheduler \
         gui_admin_application_metadata gui_PortalAdmin_DE gui_Administration_DE ; do
    run_sql "$MB/resources/db/${g}.sql"
done

# admin_application_metadata: Diese Oberflaeche laedt install.bash gar nicht,
# entsprechend fehlt sie auch in geoportal_database_adoption_2.sql, das allen
# uebrigen Verwaltungs-Oberflaechen den Eigentuemer zuweist. Sie wird hier
# mitgeladen (sie gehoert zum Mapbender-Bestand und dient der Pflege von
# Anwendungs-Metadaten) — dann muss auch die Zuordnung ergaenzt werden, sonst
# ist sie fuer niemanden zugaenglich und leitet immer zur Anmeldung.
$PSQL > /dev/null 2>&1 <<SQL || true
INSERT INTO mapbender.gui_mb_user (fkey_gui_id, fkey_mb_user_id, mb_user_type)
     VALUES ('admin_application_metadata', 1, 'owner');
INSERT INTO mapbender.gui_mb_group (fkey_gui_id, fkey_mb_group_id)
     VALUES ('admin_application_metadata', ${MB_SUBADMIN_GROUP_ID});
SQL

# Zuordnung der 2019er-GUI (install.bash Zeile 444-446)
$PSQL > /dev/null 2>&1 <<SQL || true
INSERT INTO mapbender.gui_mb_user (fkey_gui_id, fkey_mb_user_id, mb_user_type)
     VALUES ('${DEFAULT_GUI}_2019', 1, 'owner');
INSERT INTO mapbender.gui_mb_group (fkey_gui_id, fkey_mb_group_id)
     VALUES ('${DEFAULT_GUI}_2019', ${MB_GUEST_GROUP_ID});
INSERT INTO mapbender.gui_gui_category (fkey_gui_id, fkey_gui_category_id)
     VALUES ('${DEFAULT_GUI}_2019', 2);
SQL
ok "$($PSQL -tAc 'SELECT count(*) FROM mapbender.gui') GUIs angelegt"

# -----------------------------------------------------------------------------
# 7. Geoportal-Anpassung Teil 2 (install.bash Zeile 449)
# -----------------------------------------------------------------------------
step "Geoportal-Anpassung (Teil 2)"
sub_vars "$GP/resources/sql/geoportal_database_adoption_2.sql" "$WORK/adoption_2.sql"
run_sql "$WORK/adoption_2.sql"

# -----------------------------------------------------------------------------
# 7b. Zwei Update-Skripte erneut einspielen (install.bash Zeile 670-673)
#
#     Der Kommentar dort lautet: "run these two update scripts again to fix
#     Administration_GUI, 2.7.4 to 2.8 destroys search_wms_view".
#
#     Die Skripte legen unter anderem search_wms_view neu an und setzen
#     Berechtigungen der Verwaltungs-Oberflaeche. Beim ersten Durchlauf
#     existieren die GUIs noch nicht, deshalb der zweite Lauf nach Schritt 6.
#     Die Gruppenkennung wird vorher wie im Original ersetzt.
# -----------------------------------------------------------------------------
step "Schema-Updates nachziehen (nach Anlage der Oberflaechen)"
for u in update_2.7.4_to_2.8 update_2.8; do
    src="$U/${u}_pgsql_UTF-8.sql"
    [ -f "$src" ] || continue
    sed "s/s.fkey_mb_group_id = 36/s.fkey_mb_group_id = ${MB_SUBADMIN_GROUP_ID}/g" \
        "$src" > "$WORK/${u}_rerun.sql"
    run_sql "$WORK/${u}_rerun.sql"
done
ok "Schema-Updates nachgezogen"

# -----------------------------------------------------------------------------
# 8. Sequenzen und Eigentuemer (install.bash Zeile 486-490)
# -----------------------------------------------------------------------------
step "Sequenzen und Tabelleneigentuemer"
run_sql "$MB/resources/db/pgsql/pgsql_serial_set_sequences_2.7.sql"
sed "s/mapbenderdbuser/${SQL_USER}/g" "$GP/resources/sql/change_owner.psql" > "$WORK/change_owner.sql"
run_sql "$WORK/change_owner.sql"

# -----------------------------------------------------------------------------
# 9. Rechte (install.bash Zeile 452-464)
#    Die Schema-Dateien laufen als Superuser; erst hier bekommt der
#    Anwendungsnutzer Zugriff. change_owner.psql (Schritt 8) hat die
#    Tabelleneigentuemer bereits uebergeben, die GRANTs decken Sequenzen,
#    Views und kuenftig angelegte Objekte ab.
# -----------------------------------------------------------------------------
step "Rechte setzen"
$ADM > /dev/null 2>&1 <<SQL || true
ALTER DATABASE "$SQL_DATABASE" OWNER TO "$SQL_USER";
GRANT ALL PRIVILEGES ON DATABASE "$SQL_DATABASE" TO "$SQL_USER";
GRANT USAGE, CREATE ON SCHEMA mapbender, public, django TO "$SQL_USER";
GRANT CREATE ON SCHEMA mapbender TO "$SQL_USER";
GRANT ALL PRIVILEGES ON ALL TABLES    IN SCHEMA mapbender, public TO "$SQL_USER";
GRANT USAGE, SELECT ON ALL SEQUENCES  IN SCHEMA mapbender, public TO "$SQL_USER";
GRANT ALL PRIVILEGES ON ALL FUNCTIONS  IN SCHEMA mapbender, public TO "$SQL_USER";
ALTER DEFAULT PRIVILEGES IN SCHEMA mapbender GRANT ALL ON TABLES    TO "$SQL_USER";
ALTER DEFAULT PRIVILEGES IN SCHEMA mapbender GRANT ALL ON SEQUENCES TO "$SQL_USER";
ALTER DEFAULT PRIVILEGES IN SCHEMA public    GRANT ALL ON TABLES    TO "$SQL_USER";
ALTER DEFAULT PRIVILEGES IN SCHEMA public    GRANT ALL ON SEQUENCES TO "$SQL_USER";
SQL

# -----------------------------------------------------------------------------
# 10. Praezise Datumstransformation fuer die deutschen Gauss-Krueger-Systeme
#    (install.bash Zeile 468-484). Das BETA2007.gsb-Gitter lag frueher unter
#    crs.bkg.bund.de; der Download wird nur versucht, wenn das Gitter nicht
#    ohnehin von proj-data mitgeliefert wird. Ohne Gitter bleibt die
#    Standard-Datumstransformation aktiv (etwas ungenauer, aber funktionsfaehig).
# -----------------------------------------------------------------------------
if [ "${ENABLE_BETA2007:-0}" = "1" ]; then
    step "BETA2007-Datumsgitter"
    grid_dir=$(proj 2>&1 | grep -oP '(?<=searchpath: ).*' | head -1 || echo /usr/share/proj)
    if [ -f "$grid_dir/BETA2007.gsb" ] || \
       wget -q -T 20 -O "$grid_dir/BETA2007.gsb" http://crs.bkg.bund.de/crseu/crs/descrtrans/BeTA/BETA2007.gsb; then
        $PSQL > /dev/null 2>&1 <<'SQL' || true
UPDATE spatial_ref_sys SET proj4text='+proj=tmerc +lat_0=0 +lon_0=6  +k=1 +x_0=2500000 +y_0=0 +datum=potsdam +ellps=bessel +nadgrids=@BETA2007.gsb,null +units=m +no_defs' WHERE srid = 31466;
UPDATE spatial_ref_sys SET proj4text='+proj=tmerc +lat_0=0 +lon_0=9  +k=1 +x_0=3500000 +y_0=0 +datum=potsdam +ellps=bessel +nadgrids=@BETA2007.gsb,null +units=m +no_defs' WHERE srid = 31467;
UPDATE spatial_ref_sys SET proj4text='+proj=tmerc +lat_0=0 +lon_0=12 +k=1 +x_0=4500000 +y_0=0 +datum=potsdam +ellps=bessel +nadgrids=@BETA2007.gsb,null +units=m +no_defs' WHERE srid = 31468;
UPDATE spatial_ref_sys SET proj4text='+proj=tmerc +lat_0=0 +lon_0=15 +k=1 +x_0=5500000 +y_0=0 +datum=potsdam +ellps=bessel +nadgrids=@BETA2007.gsb,null +units=m +no_defs' WHERE srid = 31469;
SQL
        ok "BETA2007 aktiv"
    else
        warn "BETA2007.gsb nicht verfuegbar — Standardtransformation bleibt aktiv"
    fi
fi

# -----------------------------------------------------------------------------
# 11. Ergebnis
# -----------------------------------------------------------------------------
# Fehler einordnen. Die Muster beschreiben Situationen, die auf einer leeren
# Datenbank unvermeidlich sind, weil die Dateien Update-Skripte sind.
BENIGN='multiple primary keys|mehrere Prim.rschl|does not exist|existiert nicht|already exists|existiert bereits|duplicate key|doppelter Schl|violates foreign key constraint|Fremdschl'
# grep liefert bei "kein Treffer" Exit-Code 1; ohne das "|| true" wuerde
# set -e das Skript beenden. Die Zaehlung selbst darf dabei nicht doppelt
# ausgegeben werden, daher wc -l statt grep -c.
expected=$(grep -aE "$BENIGN" "$ERRLOG" 2>/dev/null | wc -l | tr -d ' ')
unexpected=$(grep -avE "$BENIGN" "$ERRLOG" 2>/dev/null | grep -aE '(ERROR|FEHLER):' | wc -l | tr -d ' ')

tables=$($PSQL -tAc "SELECT count(*) FROM information_schema.tables WHERE table_schema='mapbender'")
users=$($PSQL  -tAc "SELECT count(*) FROM mapbender.mb_user" 2>/dev/null || echo '?')
guis=$($PSQL   -tAc "SELECT count(*) FROM mapbender.gui" 2>/dev/null || echo '?')

ok "Datenbank bereit: $tables Tabellen, $guis GUIs, $users Nutzer"
if [ "$expected" -gt 0 ]; then
    printf "    %s erwartete Meldungen (Update-Skripte auf leerer Datenbank) — unkritisch\n" "$expected"
fi
if [ "$unexpected" -gt 0 ]; then
    warn "$unexpected UNERWARTETE Datenbankfehler:"
    grep -avE "$BENIGN" "$ERRLOG" | grep -aE '(ERROR|FEHLER):' | head -15 | sed 's/^/     /'
fi

# Pflichtpruefung: ohne diese Objekte ist die Installation nicht brauchbar.
step "Abschlusspruefung"
missing=0
for gui in "$DEFAULT_GUI" "${DEFAULT_GUI}_2019" "$EXTENDED_SEARCH_GUI" \
           Administration_DE PortalAdmin_DE admin_metadata admin_wms_metadata \
           admin_wfs_metadata admin_wmc_metadata admin_application_metadata \
           admin_ows_scheduler ; do
    n=$($PSQL -tAc "SELECT count(*) FROM mapbender.gui_element WHERE fkey_gui_id='$gui'")
    if [ "${n:-0}" -lt 5 ]; then
        warn "GUI '$gui' fehlt oder ist leer ($n Elemente)"
        missing=$((missing+1))
    fi
done
for uid in 1 "$MB_GUEST_USER_ID" "$MB_SUBADMIN_USER_ID"; do
    n=$($PSQL -tAc "SELECT count(*) FROM mapbender.mb_user WHERE mb_user_id=$uid")
    [ "${n:-0}" -eq 1 ] || { warn "Nutzer mit ID $uid fehlt"; missing=$((missing+1)); }
done
[ "$missing" -eq 0 ] && ok "alle GUIs und Standardnutzer vorhanden" \
                     || fail "$missing Pflichtobjekte fehlen — Installation unvollstaendig"
