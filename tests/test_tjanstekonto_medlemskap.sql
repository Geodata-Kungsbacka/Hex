/******************************************************************************
 * TESTSVIT: medlemskap i tjänstekontona och hex_geoserver_roller
 *
 * Bakgrund (incident): AD-användare i ägarrollen (gis_admin) blev utelåsta
 * med "fe_sendauth: no password supplied". pg_hba.conf hade en rad för
 * +hex_geoserver_roller (lösenord) före raden för sspi, och +grupp matchar
 * även INDIREKTA medlemmar. Kedjan var
 *
 *     gis_admin -> gs_r_<schema> -> hex_geoserver_roller
 *
 * där länken gis_admin -> gs_r_ var PostgreSQL 16:s automatiska medlemskap
 * (ADMIN OPTION, beviljat av bootstrap-superanvändaren) som en roll med
 * CREATEROLE får på varje roll den skapar. Kontot skapades alltså som
 * gis_admin, och underhållet (som superanvändare) lade det sedan i
 * hex_geoserver_roller.
 *
 * Testerna täcker:
 *   T1–T3  Incidenten: konto skapat som ägarrollen, underhåll som
 *          superanvändare tar bort ägarrollens medlemskap men låter
 *          GeoServer-kontot vara intakt.
 *   T4–T5  Underhåll som ägarrollen när ett tjänstekonto saknas: kontot
 *          skapas inte (det skulle ge medlemskapet), varning i stället för
 *          avbrott. Superanvändaren skapar det sedan utan medlemskap.
 *   T6–T7  Medlemskap i tjänstekonto som ägarrollen inte kan återkalla:
 *          varning med REVOKE-satsen, sedan borttaget av superanvändaren.
 *   T8–T9  Indirekta medlemmar via roller Hex inte hanterar: varning, men
 *          inget tas bort. Direkta egna tjänstekonton rapporteras inte.
 *   T10–T11 hex_tillampa_grupprattigheter() vägrar tjänstekonton men delar
 *          fortfarande ut r_/w_.
 *   T12    Redigeringsrätt för en AD-användare via w_ fungerar och ger inget
 *          medlemskap i hex_geoserver_roller – även efter underhållet.
 *
 * Konvention: NOTICE ... PASSED  respektive  WARNING ... FAILED
 *
 * FÖRUTSÄTTNINGAR: Hex installerat, körs som superanvändare.
 * Ägarrollens CREATEROLE-attribut sätts tillfälligt och återställs på slutet.
 ******************************************************************************/

\echo '============================================================'
\echo 'TEST: Medlemskap i tjänstekonton och hex_geoserver_roller'
\echo '============================================================'

SET client_min_messages = 'warning';

-- ============================================================
-- Förberedelse
-- ============================================================
DROP SCHEMA IF EXISTS sk1_kba_tjkonto CASCADE;
DO $$
DECLARE
    r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['tjk_ad_person', 'tjk_ad_grupp', 'tjk_egen_grupp', 'tjk_eget_konto'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('DROP OWNED BY %I', r);
            EXECUTE format('DROP ROLE %I', r);
        END IF;
    END LOOP;
END $$;

-- Ägarrollens attribut sparas och återställs på slutet. I produktion har den
-- CREATEROLE, vilket är förutsättningen för incidenten.
CREATE TEMP TABLE _tjk_agare AS
SELECT rolcreaterole FROM pg_roles WHERE rolname = hex_systemagare();
DO $$ BEGIN EXECUTE format('ALTER ROLE %I CREATEROLE', hex_systemagare()); END $$;

CREATE SCHEMA sk1_kba_tjkonto;
CREATE TABLE sk1_kba_tjkonto.ytor_y (beskrivning text, geom geometry(Polygon, 3007));

-- En AD-användare som är medlem i ägarrollen, och en AD-grupp.
CREATE ROLE tjk_ad_person LOGIN;
DO $$ BEGIN EXECUTE format('GRANT %I TO tjk_ad_person', hex_systemagare()); END $$;
CREATE ROLE tjk_ad_grupp NOLOGIN;

-- Är rollen medlem i hex_geoserver_roller, direkt eller indirekt? Räknar även
-- medlemskap med enbart ADMIN OPTION – pg_hba.conf gör det, pg_has_role(...,
-- 'MEMBER') gör det inte.
CREATE OR REPLACE FUNCTION pg_temp._tjk_i_gruppen(p_roll text) RETURNS boolean AS $$
    WITH RECURSIVE m AS (
        SELECT member FROM pg_auth_members WHERE roleid = 'hex_geoserver_roller'::regrole
        UNION
        SELECT am.member FROM pg_auth_members am JOIN m ON am.roleid = m.member
    )
    SELECT EXISTS (SELECT 1 FROM m WHERE member = p_roll::regrole);
$$ LANGUAGE sql;

CREATE OR REPLACE FUNCTION pg_temp._tjk_medlem_i(p_roll text, p_medlem text) RETURNS boolean AS $$
    SELECT EXISTS (SELECT 1 FROM pg_auth_members
                   WHERE roleid = p_roll::regrole AND member = p_medlem::regrole);
$$ LANGUAGE sql;

-- Tar bort ett tjänstekonto helt, som om det aldrig skapats.
CREATE OR REPLACE FUNCTION pg_temp._tjk_ta_bort_konto(p_roll text) RETURNS void AS $$
BEGIN
    EXECUTE format('DROP OWNED BY %I', p_roll);
    EXECUTE format('DROP ROLE %I', p_roll);
    DELETE FROM public.hex_rolluppgifter WHERE rollnamn = p_roll;
END $$ LANGUAGE plpgsql;

CREATE TEMP TABLE _tjk_utfall (steg text, schema_namn text, tabell_namn text, trigger_namn text, atgard text);
GRANT ALL ON _tjk_utfall TO PUBLIC;

RESET client_min_messages;

-- ============================================================
-- T1–T3: incidenten
-- ============================================================
\echo ''
\echo '--- T1–T3: konto skapat som ägarrollen, underhåll som superanvändare ---'

SET client_min_messages = 'warning';
SELECT pg_temp._tjk_ta_bort_konto('gs_r_sk1_kba_tjkonto');

-- Kontot skapas för hand som ägarrollen, som i incidenten.
DO $$ BEGIN EXECUTE format('SET LOCAL ROLE %I', hex_systemagare());
              CREATE ROLE gs_r_sk1_kba_tjkonto LOGIN; END $$;
RESET client_min_messages;

DO $$
BEGIN
    IF pg_temp._tjk_medlem_i('gs_r_sk1_kba_tjkonto', hex_systemagare()) THEN
        RAISE NOTICE 'Förutsättning: ägarrollen fick det automatiska medlemskapet i kontot';
    ELSE
        RAISE WARNING 'TEST T0 FAILED: förutsättningen uppstod inte – ägarrollen är inte medlem i kontot';
    END IF;
END $$;

SET client_min_messages = 'error';
INSERT INTO _tjk_utfall SELECT 'T1', * FROM hex_underhall();
RESET client_min_messages;

DO $$
BEGIN
    IF NOT pg_temp._tjk_i_gruppen('tjk_ad_person')
       AND NOT pg_temp._tjk_i_gruppen(hex_systemagare()) THEN
        RAISE NOTICE 'TEST T1 PASSED: varken ägarrollen eller dess AD-användare är medlem i hex_geoserver_roller';
    ELSE
        RAISE WARNING 'TEST T1 FAILED: ägarrollen eller AD-användaren matchas fortfarande av +hex_geoserver_roller';
    END IF;
END $$;

DO $$
DECLARE
    login boolean;
    i_gruppen boolean;
    losenord text;
    arver boolean;
BEGIN
    SELECT rolcanlogin INTO login FROM pg_roles WHERE rolname = 'gs_r_sk1_kba_tjkonto';
    i_gruppen := pg_temp._tjk_medlem_i('hex_geoserver_roller', 'gs_r_sk1_kba_tjkonto');
    SELECT h.losenord INTO losenord FROM public.hex_rolluppgifter h
    WHERE h.rollnamn = 'gs_r_sk1_kba_tjkonto' AND h.kan_logga_in;
    arver := pg_temp._tjk_medlem_i('r_sk1_kba_tjkonto', 'gs_r_sk1_kba_tjkonto');
    IF login AND i_gruppen AND losenord IS NOT NULL AND arver THEN
        RAISE NOTICE 'TEST T2 PASSED: GeoServer-kontot är intakt (LOGIN, lösenord, i gruppen, ärver r_)';
    ELSE
        RAISE WARNING 'TEST T2 FAILED: login=%, i_gruppen=%, lösenord=%, ärver=%',
            login, i_gruppen, losenord IS NOT NULL, arver;
    END IF;
END $$;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM _tjk_utfall
               WHERE steg = 'T1' AND tabell_namn = 'gs_r_sk1_kba_tjkonto'
                 AND atgard = 'medlem borttagen ur tjänstekontot: ' || hex_systemagare()) THEN
        RAISE NOTICE 'TEST T3 PASSED: underhållet rapporterar borttaget medlemskap';
    ELSE
        RAISE WARNING 'TEST T3 FAILED: ingen rad "medlem borttagen ur tjänstekontot" för gs_r_';
    END IF;
END $$;

-- ============================================================
-- T4–T5: underhåll som ägarrollen när ett tjänstekonto saknas
-- ============================================================
\echo ''
\echo '--- T4–T5: saknat tjänstekonto, underhåll som ägarrollen ---'

SET client_min_messages = 'warning';
SELECT pg_temp._tjk_ta_bort_konto('gs_w_sk1_kba_tjkonto');
RESET client_min_messages;

DO $$
DECLARE
    fel text;
BEGIN
    BEGIN
        EXECUTE format('SET LOCAL ROLE %I', hex_systemagare());
        SET LOCAL client_min_messages = 'error';
        INSERT INTO _tjk_utfall SELECT 'T4', * FROM hex_underhall();
    EXCEPTION WHEN OTHERS THEN
        fel := SQLERRM;
    END;
    RESET ROLE;
    -- SET LOCAL ovan gäller resten av transaktionen – utan RESET syns inte
    -- testets eget resultat.
    RESET client_min_messages;
    IF fel IS NOT NULL THEN
        RAISE WARNING 'TEST T4 FAILED: underhållet avbröts som ägarrollen: %', fel;
    ELSIF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'gs_w_sk1_kba_tjkonto') THEN
        RAISE WARNING 'TEST T4 FAILED: ägarrollen skapade tjänstekontot';
    ELSIF NOT EXISTS (SELECT 1 FROM _tjk_utfall
                      WHERE steg = 'T4' AND tabell_namn = 'gs_w_sk1_kba_tjkonto'
                        AND atgard LIKE 'VARNING:%') THEN
        RAISE WARNING 'TEST T4 FAILED: ingen VARNING-rad för det saknade kontot';
    ELSE
        RAISE NOTICE 'TEST T4 PASSED: ägarrollen skapar inte kontot, varnar och slutför underhållet';
    END IF;
END $$;

SET client_min_messages = 'error';
INSERT INTO _tjk_utfall SELECT 'T5', * FROM hex_underhall();
RESET client_min_messages;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'gs_w_sk1_kba_tjkonto' AND rolcanlogin)
       AND pg_temp._tjk_medlem_i('hex_geoserver_roller', 'gs_w_sk1_kba_tjkonto')
       AND pg_temp._tjk_medlem_i('w_sk1_kba_tjkonto', 'gs_w_sk1_kba_tjkonto')
       AND NOT EXISTS (SELECT 1 FROM pg_auth_members WHERE roleid = 'gs_w_sk1_kba_tjkonto'::regrole) THEN
        RAISE NOTICE 'TEST T5 PASSED: superanvändaren skapar kontot, utan medlemmar';
    ELSE
        RAISE WARNING 'TEST T5 FAILED: kontot saknas, är fel uppsatt eller har medlemmar';
    END IF;
END $$;

-- ============================================================
-- T6–T7: medlemskap som ägarrollen inte kan återkalla
-- ============================================================
\echo ''
\echo '--- T6–T7: medlemskap i tjänstekonto beviljat av superanvändare ---'

GRANT gs_w_sk1_kba_tjkonto TO tjk_ad_grupp;

DO $$
DECLARE
    fel text;
BEGIN
    BEGIN
        EXECUTE format('SET LOCAL ROLE %I', hex_systemagare());
        SET LOCAL client_min_messages = 'error';
        INSERT INTO _tjk_utfall SELECT 'T6', * FROM hex_underhall();
    EXCEPTION WHEN OTHERS THEN
        fel := SQLERRM;
    END;
    RESET ROLE;
    -- SET LOCAL ovan gäller resten av transaktionen – utan RESET syns inte
    -- testets eget resultat.
    RESET client_min_messages;
    IF fel IS NOT NULL THEN
        RAISE WARNING 'TEST T6 FAILED: underhållet avbröts som ägarrollen: %', fel;
    ELSIF NOT EXISTS (SELECT 1 FROM _tjk_utfall
                      WHERE steg = 'T6' AND tabell_namn = 'gs_w_sk1_kba_tjkonto'
                        AND atgard LIKE 'VARNING:%tjk_ad_grupp%REVOKE gs_w_sk1_kba_tjkonto FROM tjk_ad_grupp GRANTED BY%') THEN
        RAISE WARNING 'TEST T6 FAILED: ingen VARNING-rad med REVOKE-satsen';
    ELSE
        RAISE NOTICE 'TEST T6 PASSED: ägarrollen varnar med REVOKE-satsen i stället för att avbryta';
    END IF;
END $$;

SET client_min_messages = 'error';
INSERT INTO _tjk_utfall SELECT 'T7', * FROM hex_underhall();
RESET client_min_messages;

DO $$
BEGIN
    IF NOT pg_temp._tjk_medlem_i('gs_w_sk1_kba_tjkonto', 'tjk_ad_grupp') THEN
        RAISE NOTICE 'TEST T7 PASSED: superanvändaren tar bort AD-gruppen ur tjänstekontot';
    ELSE
        RAISE WARNING 'TEST T7 FAILED: AD-gruppen är fortfarande medlem i tjänstekontot';
    END IF;
END $$;

-- ============================================================
-- T8–T9: indirekta medlemmar via roller Hex inte hanterar
-- ============================================================
\echo ''
\echo '--- T8–T9: egna roller i hex_geoserver_roller ---'

CREATE ROLE tjk_egen_grupp NOLOGIN;
CREATE ROLE tjk_eget_konto LOGIN;
GRANT hex_geoserver_roller TO tjk_egen_grupp;
GRANT hex_geoserver_roller TO tjk_eget_konto;
GRANT tjk_egen_grupp TO tjk_ad_person;

SET client_min_messages = 'error';
INSERT INTO _tjk_utfall SELECT 'T8', * FROM hex_underhall();
RESET client_min_messages;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM _tjk_utfall
               WHERE steg = 'T8' AND tabell_namn = 'tjk_ad_person'
                 AND atgard LIKE 'VARNING:%via tjk_egen_grupp -> hex_geoserver_roller%')
       AND pg_temp._tjk_medlem_i('tjk_egen_grupp', 'tjk_ad_person')
       AND pg_temp._tjk_medlem_i('hex_geoserver_roller', 'tjk_egen_grupp') THEN
        RAISE NOTICE 'TEST T8 PASSED: indirekt medlem rapporteras med kedjan, medlemskapen lämnas orörda';
    ELSE
        RAISE WARNING 'TEST T8 FAILED: indirekt medlem rapporterades inte, eller medlemskap togs bort';
    END IF;
END $$;

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM _tjk_utfall
                   WHERE steg = 'T8' AND tabell_namn IN ('tjk_eget_konto', 'tjk_egen_grupp'))
       AND pg_temp._tjk_medlem_i('hex_geoserver_roller', 'tjk_eget_konto') THEN
        RAISE NOTICE 'TEST T9 PASSED: direkt eget tjänstekonto rapporteras inte och lämnas kvar';
    ELSE
        RAISE WARNING 'TEST T9 FAILED: direkta medlemmar rapporterades eller togs bort';
    END IF;
END $$;

SET client_min_messages = 'warning';
REVOKE tjk_egen_grupp FROM tjk_ad_person;
RESET client_min_messages;

-- ============================================================
-- T10–T11: hex_tillampa_grupprattigheter()
-- ============================================================
\echo ''
\echo '--- T10–T11: hex_tillampa_grupprattigheter() vägrar tjänstekonton ---'

-- Isolering: funktionen bearbetar alla rader i tabellen.
CREATE TEMP TABLE _tjk_sparad AS
SELECT ad_grupproll, hex_roll, beskrivning FROM public.hex_grupprattigheter;
DELETE FROM public.hex_grupprattigheter;

INSERT INTO public.hex_grupprattigheter (ad_grupproll, hex_roll) VALUES
    ('tjk_ad_grupp', 'gs_r_sk1_kba_tjkonto'),
    ('tjk_ad_grupp', 'tjk_eget_konto'),
    ('tjk_ad_grupp', 'tjk_egen_grupp'),
    ('tjk_ad_grupp', 'r_sk1_kba_tjkonto');

CREATE TEMP TABLE _tjk_gr AS
SELECT * FROM hex_tillampa_grupprattigheter();

DO $$
DECLARE
    r record;
BEGIN
    SELECT * INTO r FROM _tjk_gr;
    IF r.fel = 3
       AND NOT pg_temp._tjk_medlem_i('gs_r_sk1_kba_tjkonto', 'tjk_ad_grupp')
       AND NOT pg_temp._tjk_medlem_i('tjk_eget_konto', 'tjk_ad_grupp')
       AND NOT pg_temp._tjk_medlem_i('tjk_egen_grupp', 'tjk_ad_grupp')
       AND NOT pg_temp._tjk_i_gruppen('tjk_ad_grupp') THEN
        RAISE NOTICE 'TEST T10 PASSED: tjänstekonton och medlemmar i hex_geoserver_roller avvisas';
    ELSE
        RAISE WARNING 'TEST T10 FAILED: fel=% (förväntade 3), eller AD-gruppen fick ett tjänstekonto', r.fel;
    END IF;
END $$;

DO $$
DECLARE
    r record;
BEGIN
    SELECT * INTO r FROM _tjk_gr;
    IF r.beviljade = 1 AND pg_temp._tjk_medlem_i('r_sk1_kba_tjkonto', 'tjk_ad_grupp') THEN
        RAISE NOTICE 'TEST T11 PASSED: behörighetsgruppen r_ delas fortfarande ut';
    ELSE
        RAISE WARNING 'TEST T11 FAILED: beviljade=% (förväntade 1)', r.beviljade;
    END IF;
END $$;

DELETE FROM public.hex_grupprattigheter;
INSERT INTO public.hex_grupprattigheter (ad_grupproll, hex_roll, beskrivning)
SELECT ad_grupproll, hex_roll, beskrivning FROM _tjk_sparad;

-- ============================================================
-- T12: redigeringsrätt för AD-användare via w_
-- ============================================================
\echo ''
\echo '--- T12: redigeringsrätt via w_ ---'

-- Ägarrollen tilldelar w_ (den har ADMIN OPTION på behörighetsgrupperna).
DO $$ BEGIN EXECUTE format('SET LOCAL ROLE %I', hex_systemagare());
              GRANT w_sk1_kba_tjkonto TO tjk_ad_person; END $$;

SET client_min_messages = 'error';
INSERT INTO _tjk_utfall SELECT 'T12', * FROM hex_underhall();
RESET client_min_messages;

DO $$
BEGIN
    IF pg_temp._tjk_medlem_i('w_sk1_kba_tjkonto', 'tjk_ad_person')
       AND has_table_privilege('tjk_ad_person', 'sk1_kba_tjkonto.ytor_y', 'INSERT')
       AND has_table_privilege('tjk_ad_person', 'sk1_kba_tjkonto.ytor_y', 'UPDATE')
       AND NOT pg_temp._tjk_i_gruppen('tjk_ad_person') THEN
        RAISE NOTICE 'TEST T12 PASSED: AD-användare kan redigera via w_ utan att hamna i hex_geoserver_roller';
    ELSE
        RAISE WARNING 'TEST T12 FAILED: w_-tilldelningen gav inte redigeringsrätt, försvann eller gav gruppmedlemskap';
    END IF;
END $$;

-- ============================================================
-- Städning
-- ============================================================
\echo ''
\echo '--- Städning ---'

SET client_min_messages = 'warning';
DROP SCHEMA sk1_kba_tjkonto CASCADE;
DO $$
DECLARE
    r text;
BEGIN
    FOREACH r IN ARRAY ARRAY['tjk_ad_person', 'tjk_ad_grupp', 'tjk_egen_grupp', 'tjk_eget_konto'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('DROP OWNED BY %I', r);
            EXECUTE format('DROP ROLE %I', r);
        END IF;
    END LOOP;
END $$;
DO $$
BEGIN
    IF NOT (SELECT rolcreaterole FROM _tjk_agare) THEN
        EXECUTE format('ALTER ROLE %I NOCREATEROLE', hex_systemagare());
    END IF;
END $$;
RESET client_min_messages;

\echo ''
\echo '============================================================'
\echo 'Tester för medlemskap i tjänstekonton klara.'
\echo '============================================================'
