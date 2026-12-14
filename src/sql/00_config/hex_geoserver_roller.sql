/******************************************************************************
 * Skapar grupprollen hex_geoserver_roller.
 *
 * Syftet med denna roll är att samla alla Hex-skapade tjänstekonton
 * (gs_r_* och gs_w_*) i en gemensam grupp, utan några egna rättigheter.
 * Behörighetsgrupperna r_* och w_* är NOLOGIN och ska aldrig ligga här.
 * Detta gör det möjligt att konfigurera din PostgreSQL-server att tillåta
 * uppkopplingar med dessa användare genom att referera till gruppen
 * (+hex_geoserver_roller) i pg_hba.conf, istället för att lista varje
 * enskild roll manuellt.
 *
 * Rollen har inga egna rättigheter – den fungerar enbart som
 * autentiseringsmarkör i pg_hba.conf.
 *
 * OBS: +hex_geoserver_roller i pg_hba.conf matchar även INDIREKTA medlemmar.
 * Den som är medlem i ett tjänstekonto, eller i en roll som ligger i gruppen,
 * matchas också. hex_underhall() tar bort medlemskap i tjänstekontona och
 * varnar för övriga indirekta medlemmar.
 ******************************************************************************/
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'hex_geoserver_roller') THEN
        CREATE ROLE hex_geoserver_roller WITH NOLOGIN;
    END IF;
END$$;

COMMENT ON ROLE hex_geoserver_roller IS
    'Grupproll för alla Hex-skapade tjänstekonton (gs_r_* och gs_w_*). '
    'Har inga egna rättigheter. Används som autentiseringsmål i '
    'pg_hba.conf (+hex_geoserver_roller) för att tillåta uppkopplingar '
    'utan att lista varje roll individuellt.';
