CREATE OR REPLACE FUNCTION public.hex_tillampa_grupprattigheter()
    RETURNS TABLE (
        behandlade    integer,
        beviljade     integer,
        hoppade_over  integer,
        fel           integer
    )
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
    SECURITY DEFINER
    SET search_path = public, pg_temp
AS $BODY$

/******************************************************************************
 * Applicerar alla mappningar i hex_grupprattigheter:
 * beviljar Hex-schemaroller till AD-synkade grupproller.
 *
 * Kontrollerar att båda roller existerar i pg_roles innan GRANT genomförs.
 * Rader som pekar på ett tjänstekonto (LOGIN-roll, kan_logga_in=true i
 * hex_rolluppgifter eller medlem i hex_geoserver_roller) avvisas med WARNING
 * och räknas som fel: AD-gruppen skulle annars bli indirekt medlem i
 * hex_geoserver_roller och matchas av pg_hba.conf-raden för gruppen.
 * Loggar (via RAISE NOTICE) varje beviljad och hoppats-över rad med orsak.
 * Idempotent – kan köras upprepade gånger utan biverkningar.
 *
 * SECURITY DEFINER: Körs med ägarrollens (hex_systemagare) rättigheter.
 * hex_systemagare har ADMIN OPTION på alla Hex-schemaroller (beviljas i
 * hex_hantera_std_roller vid skapandet), vilket krävs för att
 * kunna GRANT:a dessa roller vidare till AD-grupproller.
 *
 * Anropas manuellt av DBA efter att rader lagts till i hex_grupprattigheter:
 *   SELECT * FROM hex_tillampa_grupprattigheter();
 *
 * RETURNERAR: en rad med sammanfattning (behandlade, beviljade,
 *             hoppade_over, fel)
 ******************************************************************************/
DECLARE
    v_behandlade    integer := 0;
    v_beviljade     integer := 0;
    v_hoppade_over  integer := 0;
    v_fel           integer := 0;

    r               record;
    v_ad_finns      boolean;
    v_hex_finns     boolean;
BEGIN
    RAISE NOTICE '[hex_tillampa_grupprattigheter] === START ===';

    FOR r IN
        SELECT id, ad_grupproll, hex_roll
          FROM public.hex_grupprattigheter
         ORDER BY id
    LOOP
        v_behandlade := v_behandlade + 1;

        -- Kontrollera att AD-grupproll finns i pg_roles
        SELECT EXISTS (
            SELECT 1 FROM pg_roles WHERE rolname = r.ad_grupproll
        ) INTO v_ad_finns;

        IF NOT v_ad_finns THEN
            RAISE NOTICE '[hex_tillampa_grupprattigheter] Hoppar över rad %: AD-roll "%" finns inte i pg_roles',
                r.id, r.ad_grupproll;
            v_hoppade_over := v_hoppade_over + 1;
            CONTINUE;
        END IF;

        -- Kontrollera att Hex-schemaroll finns i pg_roles
        SELECT EXISTS (
            SELECT 1 FROM pg_roles WHERE rolname = r.hex_roll
        ) INTO v_hex_finns;

        IF NOT v_hex_finns THEN
            RAISE NOTICE '[hex_tillampa_grupprattigheter] Hoppar över rad %: Hex-roll "%" finns inte i pg_roles',
                r.id, r.hex_roll;
            v_hoppade_over := v_hoppade_over + 1;
            CONTINUE;
        END IF;

        -- Vägra tjänstekonton. Funktionen delar ut behörighetsgrupper (r_/w_)
        -- till AD-grupper. Ett tjänstekonto (gs_*) ligger i hex_geoserver_roller,
        -- så hela AD-gruppen skulle bli indirekt medlem där, och pg_hba.conf-
        -- raden för +hex_geoserver_roller börjar matcha – och kräva lösenord av –
        -- gruppens användare. Samma rättigheter fås via rollen kontot ärver från.
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r.hex_roll AND rolcanlogin)
           OR EXISTS (SELECT 1 FROM public.hex_rolluppgifter
                      WHERE rollnamn = r.hex_roll AND kan_logga_in)
           OR r.hex_roll = 'hex_geoserver_roller'
           OR pg_has_role(r.hex_roll, 'hex_geoserver_roller', 'MEMBER')
        THEN
            RAISE WARNING '[hex_tillampa_grupprattigheter] Rad % avvisad: "%" är ett tjänstekonto '
                          'eller medlem i hex_geoserver_roller och får inte delas ut till "%". '
                          'Mappa mot behörighetsgruppen (r_/w_) i stället.',
                r.id, r.hex_roll, r.ad_grupproll;
            v_fel := v_fel + 1;
            CONTINUE;
        END IF;

        -- Bevilja Hex-schemarollen till AD-grupproll
        BEGIN
            EXECUTE format('GRANT %I TO %I', r.hex_roll, r.ad_grupproll);
            RAISE NOTICE '[hex_tillampa_grupprattigheter] GRANT % TO % – beviljad (rad %)',
                r.hex_roll, r.ad_grupproll, r.id;
            v_beviljade := v_beviljade + 1;
        EXCEPTION
            WHEN OTHERS THEN
                RAISE NOTICE '[hex_tillampa_grupprattigheter] FEL vid GRANT % TO % (rad %): %',
                    r.hex_roll, r.ad_grupproll, r.id, SQLERRM;
                v_fel := v_fel + 1;
        END;

    END LOOP;

    RAISE NOTICE '[hex_tillampa_grupprattigheter] === SLUT === behandlade: %, beviljade: %, hoppade_over: %, fel: %',
        v_behandlade, v_beviljade, v_hoppade_over, v_fel;

    RETURN QUERY
        SELECT v_behandlade, v_beviljade, v_hoppade_over, v_fel;
END;
$BODY$;

-- Ägaren sätts via hex_systemagare() i stället för ett hårdkodat rollnamn,
-- så att manuell installation ger samma ägarskap som install_hex.py.
DO $$
BEGIN
    EXECUTE format(
        'ALTER FUNCTION public.hex_tillampa_grupprattigheter() OWNER TO %I',
        public.hex_systemagare()
    );
END;
$$;

COMMENT ON FUNCTION public.hex_tillampa_grupprattigheter()
    IS 'Applicerar mappningar i hex_grupprattigheter: beviljar Hex-schemaroller till
     AD-synkade grupproller. Kontrollerar att båda roller existerar i pg_roles.
     Avvisar tjänstekonton (gs_*, LOGIN-roller och medlemmar i hex_geoserver_roller)
     med WARNING och räknar dem som fel.
     Idempotent – kan köras upprepade gånger. Returnerar sammanfattningsrad.
     Anropas manuellt av DBA: SELECT * FROM hex_tillampa_grupprattigheter();';
