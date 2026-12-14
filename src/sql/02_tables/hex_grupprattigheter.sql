-- TABELL: public.hex_grupprattigheter
--
-- DBA-hanterad mappningstabell: vilka AD-synkade grupproller ska beviljas
-- vilka Hex-schemaroller.
-- Applicera mappningarna med: SELECT hex_tillampa_grupprattigheter();
--
-- Underhålls av:  DBA / systemadministratör
-- Appliceras av:  hex_tillampa_grupprattigheter()

CREATE TABLE IF NOT EXISTS public.hex_grupprattigheter (
    id              serial          PRIMARY KEY,
    ad_grupproll    text            NOT NULL,   -- AD-synkad NOLOGIN-grupproll (t.ex. 'karttjanst_gis')
    hex_roll        text            NOT NULL,   -- Hex-schemaroll att bevilja (t.ex. 'r_sk1_global')
    beskrivning     text,                       -- Valfri DBA-anteckning
    skapad          timestamptz     NOT NULL DEFAULT now(),
    skapad_av       text            NOT NULL DEFAULT session_user,
    UNIQUE (ad_grupproll, hex_roll)
);

-- Ägaren sätts via hex_systemagare() i stället för ett hårdkodat rollnamn,
-- så att manuell installation ger samma ägarskap som install_hex.py.
DO $$
BEGIN
    EXECUTE format(
        'ALTER TABLE public.hex_grupprattigheter OWNER TO %I',
        public.hex_systemagare()
    );
END;
$$;

COMMENT ON TABLE public.hex_grupprattigheter IS
    'DBA-hanterad mappning: vilka AD-synkade grupproller ska beviljas vilka Hex-schemaroller.
     Applicera med: SELECT hex_tillampa_grupprattigheter();';

COMMENT ON COLUMN public.hex_grupprattigheter.ad_grupproll IS
    'AD-synkad NOLOGIN-grupproll i PostgreSQL (t.ex. karttjanst_gis).';
COMMENT ON COLUMN public.hex_grupprattigheter.hex_roll IS
    'Hex-schemaroll som ska beviljas till ad_grupproll (t.ex. r_sk1_global). '
    'Ska vara en behörighetsgrupp (r_/w_), aldrig ett tjänstekonto (gs_*) – '
    'hex_tillampa_grupprattigheter() avvisar sådana rader.';
COMMENT ON COLUMN public.hex_grupprattigheter.beskrivning IS
    'Valfri DBA-anteckning om varför mappningen finns.';

-- Återkalla alla rättigheter från PUBLIC.
-- Ge skrivrättigheter enbart till ägarrollen (hex_systemagare).
-- Triggerfunktioner behöver inte läsa tabellen direkt.
REVOKE ALL ON public.hex_grupprattigheter FROM PUBLIC;

DO $$
BEGIN
    EXECUTE format(
        'GRANT SELECT, INSERT, UPDATE, DELETE ON public.hex_grupprattigheter TO %I',
        public.hex_systemagare()
    );
END;
$$;
