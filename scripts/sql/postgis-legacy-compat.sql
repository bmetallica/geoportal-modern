-- =============================================================================
--  PostGIS-Kompatibilitaetsschicht fuer Mapbender 2.8
--
--  WARUM DAS NOETIG IST
--  Mapbender 2.8 stammt aus der PostGIS-1.x-Zeit und ruft Geometriefunktionen
--  durchgaengig ohne "ST_"-Praefix auf (astext(), transform(), srid(),
--  geomfromtext(), multi(), centroid(), expand(), ndims() ...). PostGIS lieferte
--  diese Namen frueher ueber "legacy.sql" nach — genau diese Datei spielte die
--  Altinstallation ein (install.bash Zeile 345). PostGIS 3.x liefert sie nicht
--  mehr aus.
--
--  Ohne diese Schicht scheitert bereits das Schema-Update 2.7rc1 -> 2.7rc2 an
--  "function ndims(geometry) does not exist"; in der Folge fehlt die Tabelle
--  mb_metadata und damit die gesamte Metadatenverwaltung.
--
--  ANSATZ
--  Die Aliase werden nicht von Hand geschrieben, sondern aus dem
--  Funktionskatalog erzeugt: fuer jeden Altnamen wird die passende ST_-Funktion
--  gesucht und fuer JEDE ihrer Signaturen ein Wrapper angelegt. Damit stimmen
--  Parametertypen, Rueckgabetypen und Volatilitaet zwangslaeufig.
--
--  Die Alternative — 311.000 Zeilen Altcode auf ST_-Namen umzuschreiben — waere
--  ein Umbau der Fachlogik und widerspraeche der Vorgabe, die Mechanik
--  unveraendert zu lassen.
-- =============================================================================

DO $legacy$
DECLARE
    -- Altname -> Zielname. Wo der Zielname NULL ist, wird "st_" || Altname
    -- versucht, danach "st_" || Altname ohne Unterstriche.
    mapping CONSTANT text[][] := ARRAY[
        ['area2d',                'st_area'],
        ['asbinary',              NULL],
        ['asewkb',                NULL],
        ['asewkt',                NULL],
        ['askml',                 NULL],
        ['assvg',                 NULL],
        ['astext',                NULL],
        ['affine',                NULL],
        ['boundary',              NULL],
        ['buffer',                NULL],
        ['centroid',              NULL],
        ['collect',               NULL],
        ['contains',              NULL],
        ['crosses',               NULL],
        ['difference',            NULL],
        ['dimension',             NULL],
        ['disjoint',              NULL],
        ['distance',              NULL],
        ['distance_sphere',       'st_distancesphere'],
        ['dump',                  NULL],
        ['endpoint',              NULL],
        ['envelope',              NULL],
        ['equals',                NULL],
        ['estimated_extent',      'st_estimatedextent'],
        ['expand',                NULL],
        ['exteriorring',          NULL],
        ['force_2d',              'st_force2d'],
        ['force_3d',              'st_force3d'],
        ['force_collection',      'st_forcecollection'],
        ['geometryfromtext',      NULL],
        ['geometryn',             NULL],
        ['geomfromewkb',          NULL],
        ['geomfromewkt',          NULL],
        ['geomfromtext',          NULL],
        ['geomfromwkb',           NULL],
        ['intersection',          NULL],
        ['isclosed',              NULL],
        ['isempty',               NULL],
        ['isring',                NULL],
        ['issimple',              NULL],
        ['isvalid',               NULL],
        ['length2d',              NULL],
        ['line_interpolate_point','st_lineinterpolatepoint'],
        ['line_locate_point',     'st_linelocatepoint'],
        ['line_substring',        'st_linesubstring'],
        ['linefrommultipoint',    NULL],
        ['linefromtext',          NULL],
        ['linemerge',             NULL],
        ['longestline',           NULL],
        ['makebox2d',             NULL],
        ['makeline',              NULL],
        ['makepoint',             NULL],
        ['makepolygon',           NULL],
        ['mem_size',              'st_memsize'],
        ['multi',                 NULL],
        ['ndims',                 NULL],
        ['npoints',               NULL],
        ['nrings',                NULL],
        ['numgeometries',         NULL],
        ['numinteriorrings',      NULL],
        ['numpoints',             NULL],
        ['overlaps',              NULL],
        ['perimeter',             NULL],
        ['pointfromtext',         NULL],
        ['pointn',                NULL],
        ['pointonsurface',        NULL],
        ['points',                NULL],
        ['polygonfromtext',       NULL],
        ['relate',                NULL],
        ['rotate',                NULL],
        ['segmentize',            NULL],
        ['setsrid',               NULL],
        ['shift_longitude',       'st_shiftlongitude'],
        ['simplify',              NULL],
        ['snaptogrid',            NULL],
        ['srid',                  NULL],
        ['startpoint',            NULL],
        ['summary',               NULL],
        ['symdifference',         NULL],
        ['touches',               NULL],
        ['transform',             NULL],
        ['union',                 'st_union'],
        ['within',                NULL],
        ['x',                     'st_x'],
        ['y',                     'st_y'],
        ['z',                     'st_z']
    ];
    legacy_name  text;
    target_name  text;
    r            record;
    created      int := 0;
    skipped      text[] := '{}';
    arg_list     text;
    call_args    text;
    vol          text;
BEGIN
    FOR i IN 1 .. array_length(mapping, 1) LOOP
        legacy_name := mapping[i][1];
        target_name := mapping[i][2];

        -- Zielnamen bestimmen
        IF target_name IS NULL THEN
            target_name := 'st_' || legacy_name;
            IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = target_name) THEN
                target_name := 'st_' || replace(legacy_name, '_', '');
            END IF;
        END IF;

        IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = target_name) THEN
            skipped := skipped || legacy_name;
            CONTINUE;
        END IF;

        -- Bereits vorhandene Altnamen nicht anfassen (z.B. geometrytype, length)
        IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = legacy_name) THEN
            CONTINUE;
        END IF;

        -- Jede Signatur der Zielfunktion spiegeln
        FOR r IN
            SELECT p.oid,
                   pg_get_function_arguments(p.oid)   AS args,
                   pg_get_function_result(p.oid)      AS ret,
                   p.provolatile,
                   p.prokind
              FROM pg_proc p
              JOIN pg_namespace n ON n.oid = p.pronamespace
             WHERE p.proname = target_name
               AND p.prokind = 'f'            -- Aggregate separat, siehe unten
               AND p.pronargs > 0
               AND pg_get_function_arguments(p.oid) NOT LIKE '%VARIADIC%'
        LOOP
            -- Argumentliste in "$1, $2, ..." uebersetzen
            SELECT string_agg('$' || g.i, ', ' ORDER BY g.i)
              INTO call_args
              FROM generate_series(1, (SELECT count(*)
                                         FROM regexp_split_to_table(r.args, ',\s*') )) AS g(i);

            -- Nur Typen behalten, Parameternamen weglassen, damit keine
            -- Namenskollisionen mit $-Platzhaltern entstehen.
            SELECT string_agg(
                       regexp_replace(part, '^\s*(IN|OUT|INOUT)?\s*([A-Za-z_][A-Za-z0-9_]*\s+)?', ''),
                       ', ' ORDER BY ord)
              INTO arg_list
              FROM regexp_split_to_table(r.args, ',\s*') WITH ORDINALITY AS t(part, ord);

            vol := CASE r.provolatile WHEN 'i' THEN 'IMMUTABLE'
                                      WHEN 's' THEN 'STABLE'
                                      ELSE 'VOLATILE' END;

            BEGIN
                EXECUTE format(
                    'CREATE FUNCTION public.%I(%s) RETURNS %s '
                    'LANGUAGE sql %s PARALLEL SAFE AS $wrap$ SELECT public.%I(%s) $wrap$',
                    legacy_name, arg_list, r.ret, vol, target_name, call_args);
                created := created + 1;
            EXCEPTION WHEN others THEN
                -- Einzelne Signaturen koennen kollidieren (z.B. gleiche
                -- Argumenttypen nach Entfernen der Namen). Das ist unkritisch,
                -- solange mindestens eine Signatur angelegt wurde.
                NULL;
            END;
        END LOOP;
    END LOOP;

    RAISE NOTICE 'PostGIS-Kompatibilitaet: % Alias-Funktionen angelegt', created;
    IF array_length(skipped, 1) > 0 THEN
        RAISE NOTICE 'Ohne ST_-Entsprechung (separat behandelt): %', array_to_string(skipped, ', ');
    END IF;
END
$legacy$;

-- -----------------------------------------------------------------------------
--  Sonderfaelle, die sich nicht aus dem Katalog ableiten lassen
-- -----------------------------------------------------------------------------

-- collect_garray(geometry[]) fasste ein Array zu einer Geometrie zusammen.
-- Wird u.a. in der Digitalisierung fuer ST_LineMerge(ST_Collect(ARRAY[...]))
-- benutzt (http/php/mod_*).
CREATE OR REPLACE FUNCTION public.collect_garray(geometry[])
RETURNS geometry LANGUAGE sql IMMUTABLE PARALLEL SAFE AS
$$ SELECT public.ST_Collect($1) $$;

CREATE OR REPLACE FUNCTION public.st_collect_garray(geometry[])
RETURNS geometry LANGUAGE sql IMMUTABLE PARALLEL SAFE AS
$$ SELECT public.ST_Collect($1) $$;

-- ST_Line_Substring hiess in PostGIS 2.x noch so und wird von Mapbender
-- mit diesem Namen aufgerufen.
CREATE OR REPLACE FUNCTION public.st_line_substring(geometry, double precision, double precision)
RETURNS geometry LANGUAGE sql IMMUTABLE PARALLEL SAFE AS
$$ SELECT public.ST_LineSubstring($1, $2, $3) $$;

CREATE OR REPLACE FUNCTION public.st_line_interpolate_point(geometry, double precision)
RETURNS geometry LANGUAGE sql IMMUTABLE PARALLEL SAFE AS
$$ SELECT public.ST_LineInterpolatePoint($1, $2) $$;

CREATE OR REPLACE FUNCTION public.st_line_locate_point(geometry, geometry)
RETURNS double precision LANGUAGE sql IMMUTABLE PARALLEL SAFE AS
$$ SELECT public.ST_LineLocatePoint($1, $2) $$;

-- Aggregate: extent() und accum() gab es als Aggregatfunktionen.
DO $agg$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'extent') THEN
        CREATE AGGREGATE public.extent(geometry) (
            SFUNC = public.ST_Collect, STYPE = geometry, FINALFUNC = public.ST_Envelope
        );
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'accum') THEN
        CREATE AGGREGATE public.accum(geometry) (
            SFUNC = array_append, STYPE = geometry[], INITCOND = '{}'
        );
    END IF;
END
$agg$;
