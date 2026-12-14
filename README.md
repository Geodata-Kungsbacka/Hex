# PostgreSQL Automatisk Tabellstrukturering med PostGIS

## Översikt

Detta system automatiserar databasstrukturering i PostgreSQL med PostGIS-stöd. När du skapar en ny tabell läggs automatiskt standardkolumner till (som primärnyckel, tidsstämplar och användarspårning), geometrikolumner placeras alltid sist, och tabellnamn valideras enligt en strikt namngivningsstandard. Systemet skapar även automatiskt säkerhetsroller för varje schema och kan generera historiktabeller för ändringsloggning. Huvudsyftet är att säkerställa konsekvent databasstruktur utan manuellt arbete, vilket minskar fel och ökar produktiviteten i geodatabashantering.

> **Mer dokumentation:**
> - **[LOGIC_MAP.md](LOGIC_MAP.md)** — detaljerade funktionsflöden och Mermaid-diagram för alla DDL-händelser
> - **[src/geoserver/SETUP.md](src/geoserver/SETUP.md)** — installationsguide för GeoServer-lyssnaren (Windows-tjänst)

## Huvudfunktionalitet

### 1. **Automatisk tabellstrukturering**
När du skapar en tabell med `CREATE TABLE` omstruktureras den automatiskt med:
- Standardkolumner enligt konfigurationstabellen `hex_standardiserade_kolumner` — i standardkonfigurationen `gid` (primärnyckel), `skapad_tidpunkt`, `skapad_av`, `andrad_tidpunkt` och `andrad_av`
- Korrekt kolumnordning (standardkolumner först/sist, geometri alltid sist)
- Bevarande av alla ursprungliga hex_tabellregler och begränsningar

### 2. **Namngivningsvalidering**

#### Schemanamn
Schemanamn måste följa mönstret `<skyddsnivå>_<datakategori>_<namn>` där giltiga värden hämtas dynamiskt från konfigurationstabellerna `hex_standardiserade_skyddsnivaer` och `hex_standardiserade_datakategorier`.

Standardkonfiguration:
- `sk0`, `sk1`, `sk2`, `skx` = Säkerhetsnivå (0=öppen, 1=kommun, 2=begränsad, x=oklassificerad)
- `ext` = Externa datakällor
- `kba` = Interna kommunala datakällor
- `sys` = Systemdata

Lägg till rader i `hex_standardiserade_skyddsnivaer` eller `hex_standardiserade_datakategorier` för att utöka tillåtna kombinationer utan att ändra kod.

Exempel på giltiga schemanamn (standardkonfiguration):
- `sk0_ext_sgu`
- `sk1_kba_bygg`
- `sk2_sys_admin`
- `skx_kba_testprojekt`

**`ALTER TABLE ... SET SCHEMA` är blockerat** för tabeller i eller till ett Hex-schema. Historiktabellen och triggerfunktionerna följer inte med, så QA-triggern slutar fungera och en senare `DROP SCHEMA ... CASCADE` på det gamla schemat tar tyst med sig triggern. Skapa tabellen i målschemat och flytta datan med `INSERT ... SELECT`.

**`ALTER SCHEMA ... RENAME TO` är blockerat.** Schemanamnet är identitetsnyckeln för GeoServer-workspace, databasroller (`r_`/`w_`), `hex_rolluppgifter` och `hex_metadata`. Ett namnbyte river sönder alla dessa kopplingar. Rätt tillvägagångssätt är `DROP SCHEMA CASCADE` (Hex städar upp) följt av `CREATE SCHEMA` med det nya namnet.

#### Tabellnamn
Systemet kräver specifika suffix baserat på geometrityp:
- `_p` för punktgeometrier (POINT, MULTIPOINT)
- `_l` för linjegeometrier (LINESTRING, MULTILINESTRING)
- `_y` för ytgeometrier (POLYGON, MULTIPOLYGON)
- `_g` för generiska eller blandade geometrier
- Tabeller utan geometri får inte använda dessa suffix
- Namnet får vara högst 54 tecken och högst 61 byte, så att historiktabellens
  `_h` ryms inom PostgreSQL:s gräns på 63 byte (å, ä och ö tar 2 byte var)

Samma regler gäller vid `ALTER TABLE ... RENAME TO`. Ett namnbyte som bryter
mot dem avbryts och rullas tillbaka i sin helhet.

Suffixen ovan är standardvärden och ställs in i `hex_installningar`
(`suffix_punkt`, `suffix_linje`, `suffix_yta`, `suffix_ovrigt`). Samma suffix
gäller vyer. Ett suffix måste vara ett understreck följt av gemena bokstäver
eller siffror, de fyra måste skilja sig åt och `_h` är reserverat för
historiktabeller:

```sql
UPDATE public.hex_installningar
SET    suffix_punkt = '_pkt', suffix_linje = '_lin', suffix_yta = '_yta', suffix_ovrigt = '_geo';
```

Ändringen gäller tabeller och vyer som skapas därefter. Befintliga döps inte om,
men de godtas fortfarande av triggrarna så länge geometrikolumnen inte byts ut.
En vy som återskapas med `CREATE OR REPLACE VIEW` valideras dock mot de nya
suffixen. Inställningen bevaras över `--upgrade` och ominstallation.

### 3. **Automatisk rollhantering**
Vilka roller som skapas för ett nytt schema styrs av rollmallarna i `hex_standardiserade_roller`. I standardkonfigurationen finns fyra mallar, som alla matchar samtliga scheman (`schema_uttryck = 'IS NOT NULL'`):
- `r_schemanamn` — NOLOGIN behörighetsgrupp med läsrättigheter (tilldelas AD-användare och AD-grupper)
- `w_schemanamn` — NOLOGIN behörighetsgrupp med skrivrättigheter (tilldelas AD-användare och AD-grupper)
- `gs_r_schemanamn` — LOGIN GeoServer-läs-tjänstekonto, ärver rättigheter från `r_`
- `gs_w_schemanamn` — LOGIN GeoServer-skriv-tjänstekonto, ärver rättigheter från `w_`

Lägg till, ändra eller ta bort rader i `hex_standardiserade_roller` för att styra uppsättningen — se [docs/04_hantera-rollmallar.md](docs/04_hantera-rollmallar.md).

`gs_r_` och `gs_w_` får autogenererade lösenord sparade i `hex_rolluppgifter` och ingår i `hex_geoserver_roller` för pg_hba.conf-matchning. `r_` och `w_` är NOLOGIN och ingår aldrig i `hex_geoserver_roller`.

`+hex_geoserver_roller` i `pg_hba.conf` matchar även **indirekta** medlemmar. Den som blir medlem i ett `gs_`-konto blir därför medlem i gruppen, och läses raden före raden som autentiserar personer (t.ex. `sspi`) kräver servern lösenord av dem. `gs_`-kontona ska därför aldrig ha medlemmar – `hex_underhall()` tar bort sådana medlemskap och varnar för andra indirekta medlemmar. Se [docs/02](docs/02_lagg-till-databasanvandare.md#tjänstekontona-får-aldrig-ha-medlemmar).

### 4. **Automatisk GeoServer-publicering och rensning**
Lyssnaren hanterar två livscykelhändelser automatiskt via `pg_notify`:

**Vid CREATE SCHEMA** (kanal `geoserver_schema`) — skapar **två** workspaces per schema:

| Workspace | Datastore-konto | Rättigheter | Ändamål |
|---|---|---|---|
| `{schema}` | `gs_r_{schema}` | SELECT | WMS/WFS-läsning |
| `{schema}_w` | `gs_w_{schema}` | ALL | WFS-T (redigering via GeoServer) |

För varje workspace hämtas tjänstekontots uppgifter ur `hex_rolluppgifter` och en
direkt PostGIS-datastore skapas med dem. Därefter skapas GeoServer-roller
(`r_{schema}`, `w_{schema}`) och ACL-regler för båda workspaces.

`gs_r_{schema}` och `gs_w_{schema}` skapas automatiskt av `hex_hantera_std_roller()`
vid CREATE SCHEMA med autogenererade lösenord sparade i `hex_rolluppgifter`. Ingen
JNDI-konfiguration i Tomcat krävs.

**Vid DROP SCHEMA** (kanal `geoserver_schema_drop`):
- Tar bort ACL-reglerna för båda workspaces
- Tar bort både `{schema}` och `{schema}_w` med `recurse=true`, vilket raderar datastores och publicerade lager automatiskt
- Tar bort GeoServer-rollerna `r_{schema}` och `w_{schema}`
- Förhindrar att GeoServer gör upprepade anrop mot ett schema som inte längre existerar

Vilka scheman som publiceras styrs av kolumnen `publiceras_geoserver` i
`hex_standardiserade_skyddsnivaer` — som standard `sk0` och `sk1`. `sk2` och `skx`
publiceras inte och kräver manuell konfiguration. Kolumnen `anonym_las` styr om
läs-workspacet får `ROLE_ANONYMOUS` i sin ACL-regel (standard `true` för `sk0`).
Se `docs/08_geoserver-lyssnaren.md`.

**Avstämning:** lyssnaren stämmer av GeoServer mot databasen vid uppstart och
därefter periodiskt – antingen med intervall (`HEX_RECONCILE_INTERVAL`, standard
43200 s = 12 h) eller vid ett klockslag per dygn (`HEX_RECONCILE_TIME`, t.ex.
`03:00`). Saknade workspaces och datastores återskapas och avvikande ACL-regler
korrigeras. En datastore skrivs bara om när den avviker från
`hex_rolluppgifter` eller standardparametrarna.

Avstämningen rapporterar också workspaces vars PostgreSQL-schema saknas i
samtliga övervakade databaser. Standard är att bara varna; `HEX_ORPHAN_CLEANUP`
(`off` | `dry-run` | `on`) kan låta lyssnaren städa bort dem — men bara när
workspacen bevisligen är skapad av Hex, aldrig en manuell rasterpublicering vars
namn råkar matcha schemamönstret. Se `docs/08_geoserver-lyssnaren.md`.

**Felhantering:**
- Automatisk retry med backoff vid timeout eller anslutningsfel mot GeoServer (upp till 4 försök)
- Valfria e-postnotifieringar vid misslyckad publicering, misslyckad workspace-borttagning, PostgreSQL-anslutningsavbrott och återhämtning
- Konfigureras via `HEX_SMTP_*`-miljövariabler (Office 365/Exchange som standard)

Lyssnaren körs som en Windows-tjänst (`HexGeoServerListener`) via `services.msc`.
Se `src/geoserver/SETUP.md` för fullständig installationsguide.

### 5. **Stöd för verktyg som skapar tabeller i två steg (t.ex. FME)**

Vissa ETL-verktyg (FME, GDAL m.fl.) skapar tabeller i två separata DDL-steg:

1. `CREATE TABLE ... (datakolumner)` — utan geometrikolumn
2. `ALTER TABLE ... ADD COLUMN geom geometry(...)` — geometrin läggs till efteråt

Systemet hanterar detta via tabellen `hex_systemanvandare`. När en session matchar en registrerad systemanvändare (`session_user`, `current_user` eller `application_name`):

- `hex_hantera_ny_tabell` tillåter att tabellen skapas utan geometrikolumn, trots att tabellnamnet har geometrisuffix
- Tabellen registreras i `hex_afvaktande_geometri` som "väntande"
- Geometrispecifik efterbehandling (GiST-index, geometrivalidering) skjuts upp
- När `ALTER TABLE ADD COLUMN geom` senare körs slutför `hex_hantera_ny_kolumn` den uppskjutna hanteringen: verifierar att suffixet stämmer med geometritypen, skapar GiST-index och tar bort raden från `hex_afvaktande_geometri`

**Konfiguration**: Lägg till verktygets databasanvändare i `hex_systemanvandare`. FME (`fme`) är förregistrerat som standard.

### 6. **Historik och kvalitetssäkring**
För scheman konfigurerade med QA-kolumner skapas:
- Historiktabeller (`tabellnamn_h`) som loggar alla ändringar
- Triggers som automatiskt uppdaterar de standardkolumner som har `historik_qa = true` i `hex_standardiserade_kolumner` (standardkonfiguration: `andrad_tidpunkt` och `andrad_av`)

#### `hex_validera_geometri(geom)`
Validerar geometrikvalitet för scheman vars datakategori har `hex_validera_geometri = true` i `hex_standardiserade_datakategorier` (standardkonfiguration: `_kba_`, manuellt redigerade data).

**Kontroller**:
- ST_IsValid - geometrin följer OGC-specifikationen
- NOT ST_IsEmpty - geometrin innehåller faktiska koordinater
- Inga exakta konsekutiva duplicerade punkter (ST_RemoveRepeatedPoints, nolltolerans)
- NOT ST_HasArc - geometrin innehåller inga kurvsegment

**Användning**: Används som CHECK constraint, appliceras automatiskt av `hex_hantera_ny_tabell` på scheman vars datakategori har `hex_validera_geometri = true` (standardkonfiguration: `_kba_`).

### 7. **Dummy-geometrirad i nya geometritabeller**

När Hex skapar en geometritabell lägger `hex_lagg_till_dummy_geometri()` in **en
rad med en påhittad geometri** och registrerar den i `hex_dummy_geometrier`.

**Varför:** QGIS med *Använd uppskattad tabellmetadata* avstängt kör
`SELECT DISTINCT geometrytype(geom) FROM tabell LIMIT 1`. En tom tabell svarar
`NULL`, och QGIS öppnar då en dialogruta där användaren måste ange
geometrikolumn och SRID för hand. Dummy-raden gör att typen går att läsa direkt.

**Geometrin:** 100 × 100 m från (160000, 6395000) i EPSG 3007 som standard.
Position, storlek och koordinatsystem läses från `hex_installningar`
(`dummy_x`, `dummy_y`, `dummy_storlek`, `srid`); har tabellen ett annat SRID
transformeras geometrin dit. Geometrin är vald så att den klarar `hex_validera_geometri()` — giltig, icke-tom, utan dubblerade punkter och
utan kurvsegment.

**Livscykel:** en `AFTER INSERT`-trigger (`hex_ta_bort_dummy`) på tabellen tar
bort dummy-raden när den **första riktiga raden** infogas, och rensar samtidigt
raden ur `hex_dummy_geometrier`. Har tabellen historik ger den borttagningen en
`D`-post i historiktabellen — avsiktligt systembrus, identifierbart på `gid` och
tidpunkt.

**Konsekvenser att känna till:**
- En nyskapad tabell är inte tom: `SELECT count(*)` ger 1 tills första riktiga
  raden infogas.
- Misslyckas dummy-insättningen (t.ex. en `NOT NULL`-kolumn utan
  standardvärde) loggas det som `NOTICE` och tabellskapandet fortsätter ändå.
- `hex_underhall()` återkopplar `hex_ta_bort_dummy`-triggern, men bara för
  tabeller som fortfarande står i `hex_dummy_geometrier`. Töms den tabellen
  för hand blir dummy-raden kvar för alltid.

### 8. **Ett koordinatsystem per databas – inställningsbart**

`hex_hantera_ny_tabell()` och `hex_hantera_ny_kolumn()` jämför geometrikolumnens
SRID mot `hex_srid()`, som läser `hex_installningar.srid` (standard **3007**,
SWEREF99 12 00). En tabell med avvikande SRID **blockeras inte** — den skapas,
med en `WARNING`, och registreras i granskningstabellen `hex_avvikande_srid`:

```sql
SELECT schema_namn, tabell_namn, srid, registrerad, registrerad_av
FROM hex_avvikande_srid
ORDER BY registrerad;
```

En kvarliggande rad betyder att tabellen fortfarande finns i databasen med fel
koordinatsystem. Data i fel koordinatsystem ska transformeras och skrivas om
innan det används i produktion. Raden tas bort automatiskt av
`hex_hantera_borttagen_tabell()` när tabellen droppas.

**Byta koordinatsystem.** Ändra inställningen och flytta dummy-geometrins
referenspunkt till samma koordinatsystem, och kör sedan `hex_underhall()`, som
bygger om `hex_avvikande_srid` mot det nya värdet — befintliga tabeller i det
gamla koordinatsystemet registreras, tabeller i det nya avregistreras:

```sql
UPDATE public.hex_installningar
SET    srid = 3006, dummy_x = 330000, dummy_y = 6380000;  -- SWEREF99 TM
SELECT * FROM public.hex_underhall() WHERE trigger_namn = 'avvikande_srid';
```

`srid` måste finnas i `spatial_ref_sys`. Dummy-geometrin (se 7) byggs i
`hex_installningar.srid` och transformeras till tabellens SRID om de skiljer
sig. För ett geografiskt koordinatsystem, sätt också `dummy_storlek` till ett
litet värde i grader. Inställningen bevaras över `--upgrade` och ominstallation.

## Installation

### Systemkrav

- **Målplattform: Windows Server.** Hex körs i produktion på Windows Server 2022,
  och kommandona i dokumentationen är skrivna för Windows (`python`, `py`).
- **PostgreSQL 16 eller senare.** Installern kontrollerar serverversionen och
  avbryter mot äldre versioner.
- **PostGIS installerat på servern** — paketet `postgresql-<version>-postgis-3`
  eller motsvarande för plattformen. Installern kör `CREATE EXTENSION IF NOT
  EXISTS postgis`, vilket bara fungerar om PostGIS redan finns på maskinen där
  PostgreSQL körs. Saknas paketet avbryter installationen med
  `ERROR: extension "postgis" is not available`.
- **pgcrypto** — ingår i `postgresql-contrib` och skapas automatiskt av
  installern.
- **Python 3** och `psycopg2` (`pip install psycopg2-binary`) för den
  automatiska installationen.
- **Ägarrollen** (`owner_role`) — skapas automatiskt av installern om den
  saknas, se [Automatisk installation](#automatisk-installation-rekommenderat).

> **Linux?** Databasdelen är plattformsoberoende — `install_hex.py`, all SQL och
> hela testsviten körs lika bra på Linux. Enda skillnaden är kommandonamnet: byt
> `python` mot `python3`, eftersom Debian/Ubuntu inte installerar något
> `python`-kommando som standard.
>
> Undantaget är `src/geoserver/geoserver_service.py` — en Windows-tjänst byggd på
> pywin32 som inte går att köra på Linux. Lyssnaren i sig
> (`geoserver_listener.py`) har inga Windows-beroenden och har en egen `main()`,
> men att köra den under en Linux-processövervakare är inte en testad uppsättning.

Installern kontrollerar också att `PUBLIC` saknar `CREATE` på schemat `public`
och varnar annars. Det har varit standard sedan PostgreSQL 15, men en databas
som uppgraderats från version 14 eller äldre behåller sin gamla ACL oavsett
vilken version den körs på i dag — versionsgolvet skyddar alltså inte mot det,
utan installerns kontroll gör det. Hex:s `SECURITY DEFINER`-funktioner slår upp
objekt i `public`, så rättigheten bör återkallas:

```sql
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
```

### Automatisk installation (rekommenderat)

Redigera listan `DATABASES` i `install_hex.py`. Varje post är ett dict med
psycopg2-anslutningsparametrar plus `owner_role` — rollen som ska äga
Hex-objekt och hantera roller. Sätt `owner_role` till `None` för att låta den
anslutande användaren äga objekten. Anslutningen måste köras som `postgres`
(eller annan superuser) eftersom event-triggers kräver det.

```python
DATABASES = [
    {
        "host": "localhost",       # Använd "127.0.0.1" på Windows Server
        "port": 5432,
        "dbname": "geodata",       # Databas att installera Hex i
        "user": "postgres",
        "password": "losenord_har",
        "owner_role": "gis_admin", # Ägarroll för Hex-objekt, skapas om den saknas
    },
]
```

Finns inte ägarrollen i klustret skapar installern den som `NOLOGIN` utan
lösenord och rapporterar det som en varning på slutet. Rollen behöver aldrig
logga in — den äger Hex:s objekt och får `ADMIN OPTION` på schemats `r_`- och
`w_`-roller, vilket fungerar för en `NOLOGIN`-roll. Ska rollen kunna logga in
lägger du själv till det:

```sql
ALTER ROLE gis_admin LOGIN PASSWORD '...';
```

> **OBS:** Ett felstavat `owner_role` skapar en ny roll i stället för att
> återanvända den avsedda. Kontrollera varningen på slutet av installationen.

Lägg till fler poster i listan för att installera i flera databaser i samma
körning — installern loopar över alla och skriver ut en sammanfattning.

```bash
python install_hex.py              # Installera
python install_hex.py --upgrade    # Uppgradera (bevarar inställningar)
python install_hex.py --uninstall  # Avinstallera
```

`--upgrade` och `--uninstall` utesluter varandra — anges båda avbryter
installern med ett argumentfel i stället för att välja åt dig. Utan flagga
installeras Hex.

> **Vid `--upgrade`** bevaras konfigurationstabellerna, drifttillståndet och
> lösenorden i `hex_rolluppgifter`. GeoServers datastores fortsätter fungera
> utan omstart av lyssnaren, se
> [docs/09](docs/09_installera-uppdatera-hex.md#hex_rolluppgifter-bevaras--lösenorden-roteras-inte).

### Manuell installation

Skapa först tilläggen som Hex kräver (installern gör detta automatiskt):

```sql
CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS pgcrypto;  -- gen_random_bytes() för lösenordsgenerering
```

Kör sedan filerna i ordningen nedan. Ordningen är en beroendeordning — hoppa
inte över filer och byt inte plats på dem.

> **OBS:** `hex_systemagare.sql` måste köras först och måste redigeras innan
> den körs (ändra `'gis_admin'` till din ägarroll). Detta är den enda filen
> installern inte kör — den genererar funktionen dynamiskt från `owner_role`.
>
> Det är också den enda filen du behöver redigera. Övriga filer hårdkodar
> aldrig ett rollnamn, utan sätter ägarskapet mot `hex_systemagare()`:
>
> ```sql
> DO $$
> BEGIN
>     EXECUTE format(
>         'ALTER TABLE public.hex_metadata OWNER TO %I',
>         public.hex_systemagare()
>     );
> END;
> $$;
> ```
>
> Manuell installation ger därför exakt samma ägarskap som `install_hex.py`.
>
> Undantagen ägs av `postgres` och sätts statiskt i SQL:en:
> - **Alla event-triggers** — de skapas av en superuser och behåller
>   `postgres`-ägande även när `owner_role` är satt.
> - **`hex_systemagare()`** samt de tre `SECURITY DEFINER`-triggerfunktionerna
>   `hex_hantera_ny_tabell()`, `hex_hantera_std_roller()` och
>   `hex_ta_bort_schemaroller()`.
>
> Övriga sju triggerfunktioner (`hex_hantera_ny_kolumn`, `hex_hantera_ny_vy`,
> `hex_hantera_borttagen_tabell`, `hex_validera_schemanamn`,
> `hex_blockera_schema_namnbyte`, `hex_notifiera_gs`,
> `hex_notifiera_gs_borttagning`) ägs av ägarrollen som allt annat. De är inte
> `SECURITY DEFINER` och behöver därför inget `postgres`-ägande — en
> event-triggerfunktion körs ändå med den anropande användarens rättigheter.

### Detaljerad installationsordning

```sql
-- 0. Konfiguration (MÅSTE köras först, redigera filen innan!)
src/sql/00_config/hex_systemagare.sql
src/sql/00_config/hex_geoserver_roller.sql
src/sql/00_config/hex_objektnamn.sql

-- 1. Skapa anpassade datatyper
src/sql/01_types/hex_geom_info.sql
src/sql/01_types/hex_kolumnkonfig.sql
src/sql/01_types/hex_kolumnegenskaper.sql
src/sql/01_types/hex_tabellregler.sql

-- 2. Skapa konfigurationstabeller
src/sql/02_tables/hex_standardiserade_skyddsnivaer.sql
-- hex_schema_regex() läser hex_standardiserade_skyddsnivaer – måste köras efter tabellen
src/sql/00_config/hex_schema_regex.sql
src/sql/02_tables/hex_standardiserade_datakategorier.sql
src/sql/02_tables/hex_installningar.sql
-- hex_srid() läser hex_installningar – måste köras efter tabellen
src/sql/00_config/hex_srid.sql
src/sql/00_config/hex_srid_namn.sql
src/sql/00_config/hex_geometrisuffix.sql
src/sql/00_config/hex_tabellsuffix.sql
src/sql/02_tables/hex_standardiserade_kolumner.sql
src/sql/02_tables/hex_standardiserade_roller.sql
-- hex_geoserver_rollnamn() läser hex_standardiserade_roller – måste köras efter tabellen
src/sql/00_config/hex_geoserver_rollnamn.sql
src/sql/02_tables/hex_metadata.sql
src/sql/02_tables/hex_systemanvandare.sql
src/sql/02_tables/hex_grupprattigheter.sql
src/sql/02_tables/hex_afvaktande_geometri.sql
src/sql/02_tables/hex_dummy_geometrier.sql
src/sql/02_tables/hex_avvikande_srid.sql
src/sql/02_tables/hex_rolluppgifter.sql

-- 3. Skapa funktioner (i beroendeordning)
-- 3.1 Strukturhantering
src/sql/03_functions/01_structure/hex_hamta_geometri_definition.sql
src/sql/03_functions/01_structure/hex_kolumntyp.sql
src/sql/03_functions/01_structure/hex_hamta_kolumnstandard.sql

-- 3.2 Validering
src/sql/03_functions/02_validation/hex_validera_tabell.sql
src/sql/03_functions/02_validation/hex_validera_vynamn.sql
src/sql/03_functions/02_validation/hex_validera_schemanamn.sql
src/sql/03_functions/02_validation/hex_blockera_schema_namnbyte.sql
src/sql/03_functions/02_validation/hex_validera_geometri.sql
src/sql/03_functions/02_validation/hex_forklara_geometrifel.sql

-- 3.3 Regelhantering
src/sql/03_functions/03_rules/hex_spara_tabellregler.sql
src/sql/03_functions/03_rules/hex_spara_kolumnegenskaper.sql
src/sql/03_functions/03_rules/hex_aterskapa_tabellregler.sql
src/sql/03_functions/03_rules/hex_aterskapa_kolumnegenskaper.sql

-- 3.4 Hjälpfunktioner
src/sql/03_functions/04_utility/hex_byt_ut_tabell.sql
src/sql/03_functions/04_utility/hex_uppdatera_sekvensnamn.sql
src/sql/03_functions/04_utility/hex_registrera_metadata.sql
src/sql/03_functions/04_utility/hex_komplettera_metadata.sql
src/sql/03_functions/04_utility/hex_uppdatera_metadata_namn.sql
src/sql/03_functions/04_utility/hex_rensa_metadata.sql
src/sql/03_functions/04_utility/hex_synka_objektnamn.sql
src/sql/03_functions/04_utility/hex_sakerstall_geomindex.sql
src/sql/03_functions/04_utility/hex_skapa_historik_qa.sql
src/sql/03_functions/04_utility/hex_aterskapa_qa_trigger.sql
src/sql/03_functions/04_utility/hex_synka_historik.sql
src/sql/03_functions/04_utility/hex_flytta_registerposter.sql
src/sql/03_functions/04_utility/hex_tilldela_rollrattigheter.sql
src/sql/03_functions/04_utility/hex_tillampa_grupprattigheter.sql
src/sql/03_functions/04_utility/hex_tvinga_gid_fran_sekvens.sql
src/sql/03_functions/04_utility/hex_sakerstall_gid_primarnyckel.sql
src/sql/03_functions/04_utility/hex_reparera_gid_dubbletter.sql
src/sql/03_functions/04_utility/hex_underhall.sql

-- 3.5 Triggerfunktioner
src/sql/03_functions/05_trigger_functions/hex_ta_bort_dummy_rad.sql
src/sql/03_functions/04_utility/hex_lagg_till_dummy_geometri.sql
src/sql/03_functions/05_trigger_functions/hex_kontrollera_geometri.sql
src/sql/03_functions/05_trigger_functions/hex_hantera_ny_tabell.sql
src/sql/03_functions/05_trigger_functions/hex_hantera_ny_kolumn.sql
src/sql/03_functions/05_trigger_functions/hex_hantera_ny_vy.sql
src/sql/03_functions/05_trigger_functions/hex_ta_bort_schemaroller.sql
src/sql/03_functions/05_trigger_functions/hex_hantera_std_roller.sql
src/sql/03_functions/05_trigger_functions/hex_hantera_borttagen_tabell.sql
src/sql/03_functions/05_trigger_functions/hex_notifiera_gs.sql
src/sql/03_functions/05_trigger_functions/hex_notifiera_gs_borttagning.sql

-- 4. Skapa databastriggers
src/sql/04_triggers/hex_hantera_ny_tabell_trigger.sql
src/sql/04_triggers/hex_hantera_ny_kolumn_trigger.sql
src/sql/04_triggers/hex_hantera_ny_vy_trigger.sql
src/sql/04_triggers/hex_ta_bort_schemaroller_trigger.sql
src/sql/04_triggers/hex_hantera_std_roller_trigger.sql
src/sql/04_triggers/hex_hantera_borttagen_tabell_trigger.sql
src/sql/04_triggers/hex_validera_schemanamn_trigger.sql
src/sql/04_triggers/hex_blockera_schema_namnbyte_trigger.sql
src/sql/04_triggers/hex_notifiera_gs_trigger.sql
src/sql/04_triggers/hex_notifiera_gs_borttagning_trigger.sql
```

> Ordningen ovan speglar `INSTALL_ORDER` i `install_hex.py` (plus
> `hex_systemagare.sql`, som installern genererar själv). Ändras den ena
> måste den andra ändras likadant.

### Vanliga fel vid manuell installation

Installern gör flera saker automatiskt som du måste göra själv vid manuell
installation: skapa tilläggen, skapa ägarrollen och köra filerna i rätt
ordning. Nedan är felen det ger, med den faktiska texten PostgreSQL skriver.

**`ERROR: function public.hex_systemagare() does not exist`**
Kommer på `hex_geom_info.sql`, den andra filen i ordningen — den första
(`hex_geoserver_roller.sql`) skapar bara en roll och rör inget ägarskap.
`hex_systemagare.sql` kördes inte först, och alla filer därefter sätter sitt
ägarskap mot den funktionen.
*Åtgärd:* kör `src/sql/00_config/hex_systemagare.sql` (redigerad) före allt annat.

**`ERROR: role "<ägarroll>" does not exist`**
Med `CONTEXT: SQL statement "ALTER TYPE public.hex_geom_info OWNER TO ..."` —
alltså samma fil som ovan, den första som sätter ägarskap. Rollen som
`hex_systemagare()` returnerar finns inte i klustret. Installern skapar den
automatiskt, manuell installation gör det inte.
*Åtgärd:* `CREATE ROLE <ägarroll> NOLOGIN;` — rollen behöver aldrig logga in.

**`ERROR: type geometry does not exist`**
PostGIS saknas. Felet dyker upp först vid `hex_validera_geometri.sql`, långt
in i ordningen — tidigare filer går igenom utan tillägget.
*Åtgärd:* `CREATE EXTENSION postgis;` och kör om från den filen.

**`ERROR: permission denied to create event trigger "..."`**
Anslutningen är inte superuser. Event-triggers kräver det.
*Åtgärd:* anslut som `postgres`.

**Inga `gs_r_`/`gs_w_`-roller skapas — men installationen såg ut att lyckas**
`pgcrypto` saknas. `hex_hantera_std_roller()` behöver `gen_random_bytes()` för
att generera lösenorden. Det här är det enda felet som inte avbryter något:
installationen går igenom, `CREATE SCHEMA` fungerar och `r_`/`w_` skapas som
vanligt — bara GeoServer-tjänstekontona uteblir, med en `WARNING` som är lätt
att missa.
*Åtgärd:* `CREATE EXTENSION pgcrypto;` innan installationen. Är skadan redan
skedd: installera `pgcrypto` och kör `hex_underhall()` som superanvändare
(eller `install_hex.py --upgrade`). Underhållet skapar saknade tjänstekonton.
Körs det av ägarrollen hoppas de över med en varning – se `hex_underhall()`.

## Detaljerad funktionsbeskrivning

### Datatyper (Custom Types)

#### `hex_geom_info`
**Syfte**: Lagrar strukturerad information om en geometrikolumn.

**Användning**: Används internt av valideringsfunktioner för att analysera och validera geometrikolumner. Innehåller fält som geometrityp, SRID, dimensioner och en komplett geometridefinition.

**Exempel**: När systemet hittar en geometrikolumn analyseras den och informationen sparas i denna typ för vidare bearbetning.

#### `hex_kolumnegenskaper`
**Syfte**: Bevarar kolumnspecifika egenskaper vid tabellomstrukturering.

**Användning**: När en tabell ska omstruktureras sparas först alla DEFAULT-värden, NOT NULL-begränsningar, CHECK-begränsningar och IDENTITY-definitioner i denna typ så de kan återskapas efteråt.

**Praktisk nytta**: Säkerställer att inga hex_kolumnegenskaper förloras när tabeller omstruktureras automatiskt.

#### `hex_metadata`
**Syfte**: Register över alla Hex-tabeller, nycklat på OID. För tabeller med historik kopplar raden också ihop tabellen med historiktabellen och QA-triggerfunktionen; för tabeller utan historik är `history_schema`, `history_table` och `trigger_funktion` NULL. En rad betyder alltså "Hex-tabell", inte "har historik".

**Varför OID?** OID:er är stabila vid `ALTER TABLE RENAME TO`, till skillnad från namnkonventionsuppslag (`tabell_h`) som slutar fungera direkt vid omdöpning. `hex_metadata` är därför den auktoritativa källan för rensning och namnpropagering — och det enda stället där en omdöpt tabells gamla namn finns kvar, vilket behövs för att flytta raderna i de namnnycklade registertabellerna.

**Livscykel**:
- *Registreras* av `hex_hantera_ny_tabell()` för varje ny tabell, via `hex_registrera_metadata()`. `hex_skapa_historik_qa()` fyller i historikkolumnerna när historiken skapas — direkt, eller när FME-tvåsteget slutförs
- *Efterregistreras* av `hex_underhall()` för tabeller som saknar rad (skapade förbi event-triggrarna, eller utan historik från före den här versionen), via `hex_komplettera_metadata()`. `created_by` blir då NULL
- *Uppdateras* av `hex_hantera_ny_kolumn()` vid `ALTER TABLE RENAME TO` (parent_table, och history_table om tabellen har historik), via `hex_uppdatera_metadata_namn()` och `hex_synka_objektnamn()`; sekvens, historikindex, GiST-index, primärnyckel, triggerfunktioner och QA-trigger följer med
- *Raderas* av `hex_hantera_borttagen_tabell()` vid `DROP TABLE` och `DROP SCHEMA ... CASCADE`, via `hex_rensa_metadata()`

**Rättigheter**: Alla kan läsa, men bara ägaren kan skriva direkt. Event-triggrarna
körs som den användare som gör DDL:en och skriver därför via de fyra `SECURITY
DEFINER`-funktionerna ovan. De tar inte emot några värden som hamnar i tabellen.
OID, namn och historiktabell läses ur systemkatalogen, `created_by` är alltid
`session_user`, och rensningen tar bara rader vars tabell inte längre finns.
EXECUTE är därför öppet för alla.

`created_by` är inloggningsrollen (`session_user`) som skapade tabellen. Den
ändras inte om historiken skapas om, och är `NULL` för poster registrerade
innan kolumnen fanns.

**Praktisk nytta**: En kvarliggande rad vars föräldertabell inte längre finns indikerar ett ofullständigt DROP — granska och rensa manuellt vid behov.

#### `hex_systemanvandare`
**Syfte**: Register över kända systemanvändare och verktyg som skapar tabeller i två steg (t.ex. FME).

**Användning**: När `session_user`, `current_user` eller `application_name` matchar en post här tillåter `hex_hantera_ny_tabell` att en tabell med geometrisuffix skapas utan geometrikolumn. Tabellen registreras istället i `hex_afvaktande_geometri` och geometrispecifik efterbehandling (GiST-index, valideringsbegränsning) slutförs av `hex_hantera_ny_kolumn` när geometrikolumnen läggs till via `ALTER TABLE`.

**Underhålls av**: DBA/systemadministratör. Innehåller som standard en rad för `fme`.

#### `hex_afvaktande_geometri`
**Syfte**: Tillfällig registreringstabell för tabeller skapade av en systemanvändare med geometrisuffix men utan geometrikolumn.

**Livscykel**:
- *Registreras* av `hex_hantera_ny_tabell()` när en systemanvändare skapar en tabell med geometrisuffix men utan `geom`-kolumn
- *Raderas* av `hex_hantera_ny_kolumn()` när geometrikolumnen väl har lagts till och GiST-index skapats
- *Raderas* av `hex_hantera_borttagen_tabell()` om tabellen droppas innan geometrin hinner läggas till

**Praktisk nytta**: En kvarliggande rad längre tid indikerar att verktyget (t.ex. FME) aldrig slutförde sitt andra steg — tabellen bör då granskas och eventuellt droppas manuellt.

#### `hex_kolumnkonfig`
**Syfte**: Definierar en kolumns struktur med namn, position och datatyp.

**Användning**: Används för att bygga upp den slutliga tabellstrukturen genom att kombinera standardkolumner med användardefinierade kolumner.

**Exempel**: `(gid, 1, 'integer GENERATED ALWAYS AS IDENTITY')` definierar primärnyckeln. Namnet `gid` är hårdkodat i Hex – raden får inte döpas om (se [docs/05](docs/05_anpassa-standardkolumner.md)). Själva `PRIMARY KEY`-constrainten läggs på av `hex_sakerstall_gid_primarnyckel()` efter att tabellen omstrukturerats, eftersom `hex_aterskapa_tabellregler()` medvetet hoppar över inkommande primärnycklar.

#### `hex_tabellregler`
**Syfte**: Bevarar tabellövergripande regler vid omstrukturering.

**Användning**: Sparar index, främmande nycklar och constraints innan en tabell omstruktureras, så de kan återskapas exakt som de var.

**Praktisk nytta**: Förhindrar att viktiga databaskopplingar och prestandaindex förloras.

### Konfigurationstabell

#### `hex_standardiserade_kolumner`
**Syfte**: Central konfiguration för vilka standardkolumner som ska läggas till tabeller.

**Användning**: Administratörer kan här definiera vilka kolumner som automatiskt ska läggas till nya tabeller, deras position (först/sist), datatyp och standardvärden.

**Kraftfull funktion - schema_uttryck**: Genom att ange SQL-uttryck kan du styra vilka scheman som får specifika kolumner. Exempel:
- `LIKE '%_kba_%'` - endast interna datakällor får dessa kolumner
- `= 'sk0_ext_sgu'` - endast detta specifika schema
- `IS NOT NULL` - alla scheman (standard)

**Historik_qa-flaggan**: Styr om kolumnen ska uppdateras via trigger (true) eller DEFAULT-värde (false).

**`anvandare_kan_redigera`-flaggan**: `false` betyder att en klient inte får
skriva ett eget värde i kolumnen. `hex_underhall()` sätter då en
`BEFORE INSERT`-trigger (`hex_tvinga_anvandarvarden`) som tyst kastar
klientvärdet och använder `default_varde` i stället — så att t.ex. FME inte kan
skriva ett påhittat `skapad_av`. Flaggan kräver att `default_varde` är satt.
Samtliga fem standardkolumner har `false`.

Se [docs/05_anpassa-standardkolumner.md](docs/05_anpassa-standardkolumner.md)
för samtliga kolumner i tabellen och för standarduppsättningen.

#### Övriga konfigurationstabeller

| Tabell | Styr |
|---|---|
| `hex_standardiserade_skyddsnivaer` | Giltiga skyddsnivåprefix, och per prefix `publiceras_geoserver` och `anonym_las` |
| `hex_standardiserade_datakategorier` | Giltiga datakategoriprefix, och per prefix `hex_validera_geometri` |
| `hex_installningar` | Databasövergripande inställningar (en rad): förväntat `srid`, dummy-geometrins position (`dummy_x`, `dummy_y`, `dummy_storlek`) och geometrisuffixen i tabell- och vynamn (`suffix_punkt`, `suffix_linje`, `suffix_yta`, `suffix_ovrigt`) |
| `hex_standardiserade_roller` | Rollmallar per schema — se [docs/04_hantera-rollmallar.md](docs/04_hantera-rollmallar.md) |
| `hex_systemanvandare` | Tvåstegsverktyg som FME — se [docs/01_lagg-till-systemanvandare.md](docs/01_lagg-till-systemanvandare.md) |
| `hex_grupprattigheter` | AD-grupproll → Hex-roll, tillämpas av `hex_tillampa_grupprattigheter()` — se [docs/02_lagg-till-databasanvandare.md](docs/02_lagg-till-databasanvandare.md) |

### Drifttillståndstabeller

De här tabellerna är varken standardvärden eller DBA-konfiguration — de
beskriver vad Hex redan gjort med databasens tabeller. Innehållet går inte att
härleda i efterhand, och därför bevaras de över `--upgrade`.

| Tabell | Innehåll | Skrivs av | Rensas av |
|---|---|---|---|
| `hex_metadata` | Tabell-OID → namn, och historiktabell och QA-triggerfunktion för tabeller med historik | `hex_registrera_metadata()`, `hex_komplettera_metadata()`, `hex_uppdatera_metadata_namn()` | `hex_rensa_metadata()` |
| `hex_afvaktande_geometri` | Tabeller mitt i tvåstegsmönstret | `hex_hantera_ny_tabell()` | `hex_hantera_ny_kolumn()` (även via `hex_underhall()`), `hex_hantera_borttagen_tabell()` |
| `hex_dummy_geometrier` | Tabeller som fortfarande bär en dummy-rad | `hex_lagg_till_dummy_geometri()` | `hex_ta_bort_dummy_rad()`, `hex_hantera_borttagen_tabell()` |
| `hex_avvikande_srid` | Tabeller med SRID ≠ `hex_srid()` | `hex_hantera_ny_tabell()`, `hex_hantera_ny_kolumn()`, `hex_underhall()` | `hex_hantera_borttagen_tabell()`, `hex_underhall()` |
| `hex_rolluppgifter` | Rollnamn och autogenererat lösenord för LOGIN-tjänstekonton | `hex_hantera_std_roller()`, `hex_underhall()` | `DROP SCHEMA` via `hex_ta_bort_schemaroller()` |

> `hex_rolluppgifter` bevaras också över `--upgrade`, så lösenorden roteras
> inte. Se
> [docs/09](docs/09_installera-uppdatera-hex.md#hex_rolluppgifter-bevaras--lösenorden-roteras-inte).

### Strukturhanteringsfunktioner

#### `hex_hamta_geometri_definition(schema, tabell)`
**Syfte**: Analyserar en tabells geometrikolumn och returnerar fullständig information.

**Användning**: Anropas automatiskt när systemet behöver förstå vilken typ av geometri en tabell innehåller. Validerar att det finns exakt en geometrikolumn som heter 'geom'.

**Returvärde**: En `hex_geom_info`-struktur med komplett geometriinformation inklusive typ, SRID och dimensioner.

**Felhantering**: Ger tydliga felmeddelanden om tabellen har flera geometrikolumner eller om kolumnen har fel namn.

#### `hex_kolumntyp(schema, tabell, kolumn)`
**Syfte**: Returnerar en kolumns datatyp så som den ska skrivas i `CREATE TABLE` eller `ALTER TABLE ... ADD COLUMN`.

**Användning**: Anropas av `hex_skapa_historik_qa` (historiktabellen) och `hex_hantera_ny_kolumn` (flytt av standardkolumner i historiktabellen). `hex_hamta_kolumnstandard` tillämpar samma regel inline, och `hex_synka_historik` läser typerna direkt med `format_type()`. Tidigare rekonstruerade varje ställe typen med en egen `CASE` över `information_schema.columns`, med olika luckor.

**Bevarar**: Typmodifierare (`numeric(10,2)`, `character varying(50)`, `geometry(PolygonZ,3007)`) och arrayers skrivbara form (`text[]`, inte `_text`). Bygger på `format_type()`.

**Omfattning**: Endast datatypen. `DEFAULT`, `NOT NULL`, `IDENTITY` hanteras av `hex_spara_kolumnegenskaper`/`hex_aterskapa_kolumnegenskaper`, och `GENERATED` av `hex_hamta_kolumnstandard` — historiktabeller ska spegla en beräknad kolumn som vanlig kolumn.

**Returvärde**: Typdeklarationen som text, eller `NULL` om kolumnen inte finns.

#### `hex_hamta_kolumnstandard(schema, tabell, geometriinfo)`
**Syfte**: Bestämmer exakt vilka kolumner en tabell ska ha efter omstrukturering.

**Användning**: Kombinerar tre källor:
1. Standardkolumner från `hex_standardiserade_kolumner` (filtrerade per schema)
2. Användarens ursprungliga kolumner från CREATE TABLE
3. Geometrikolumn (om sådan finns)

**Intelligent schemafiltrering**: Använder `schema_uttryck` för att avgöra vilka standardkolumner som passar för schemat.

**Datatyper**: Kolumntypen läses med `format_type()`, så typmodifierare följer med till den omstrukturerade tabellen — `numeric(10,2)`, `character varying(50)` och `text[]` behåller sin exakta deklaration.

**Beräknade kolumner**: `GENERATED ALWAYS AS (...) STORED` bevaras, inklusive uttryck som bygger på funktionsanrop (`upper(namn)`, `ST_Area(geom)`). Eftersom geometrikolumnen alltid sorteras sist får uttrycket referera en kolumn som deklareras längre ned i den nya tabellen — PostgreSQL löser upp kolumnreferenserna först när hela `CREATE TABLE` är tolkad. Beräknade kolumner förblir skrivskyddade, och i historiktabellen speglas de som vanliga kolumner så att QA-triggern kan skriva värdet.

**Returvärde**: Array med `hex_kolumnkonfig`-objekt i rätt ordning för den nya tabellstrukturen.

### Valideringsfunktioner

#### `hex_validera_schemanamn()`
**Syfte**: Säkerställer att schemanamn följer Hex namngivningskonvention.

**Mönster**: byggs dynamiskt från `hex_standardiserade_skyddsnivaer` och `hex_standardiserade_datakategorier` (standardkonfiguration: `^(sk0|sk1|sk2|skx)_(ext|kba|sys)_.+$`)

**Validering omfattar**:
- Kontroll av säkerhetsnivå (sk0, sk1, sk2, skx i standardkonfiguration)
- Kontroll av kategori (ext, kba, sys i standardkonfiguration)
- Krav på beskrivande suffix efter kategori

**Undantag**: Systemscheman (`public`, `information_schema`, `pg_*`) valideras inte.

**Trigger**: Körs vid CREATE SCHEMA - blockerar skapande av scheman med ogiltiga namn.

#### `hex_validera_tabell(schema, tabell)`
**Syfte**: Säkerställer att tabeller följer namngivningsstandarden.

**Validering omfattar**:
- Namnlängd: högst 54 tecken och högst 61 byte
- Kontroll av geometrisuffix enligt `hex_installningar` (standard _p, _l, _y, _g)
- Verifiering att endast en geometrikolumn finns
- Kontroll att geometrikolumnen heter 'geom'

**Returvärde**: Geometriinformation om tabellen har geometri, annars NULL.

**Anropas av**: `hex_hantera_ny_tabell()` vid `CREATE TABLE` och
`hex_hantera_ny_kolumn()` vid `RENAME TO`. En FME-tabell som byter namn innan
geometrikolumnen lagts till kontrolleras bara mot namnlängden; suffixet
kontrolleras när `geom` läggs till.

**Praktisk nytta**: Förhindrar förvirrande tabellnamn och säkerställer konsekvent namngivning i hela databasen.

#### `hex_validera_vynamn(schema, vy)`
**Syfte**: Validerar att vyer följer namngivningsstandarden.

**Krav på vynamn**:
- Måste börja med `v_`
- Suffix baserat på geometriinnehåll (samma som tabeller)
- Vid geometritransformationer krävs explicit typkonvertering

**Exempel på korrekt vy**: `v_ledningar_p` för en vy med punktgeometrier.

### Regelhanteringsfunktioner

#### `hex_spara_tabellregler(schema, tabell)`
**Syfte**: Bevarar alla tabellövergripande regler innan omstrukturering.

**Sparar**:
- Index (förutom PRIMARY KEY och UNIQUE constraints)
- Främmande nycklar
- Constraints (PRIMARY KEY, UNIQUE, multi-kolumn CHECK)

**Returvärde**: `hex_tabellregler`-objekt med alla regler.

**Användning**: Anropas automatiskt innan en tabell omstruktureras för att inte förlora viktiga databaskopplingar.

#### `hex_spara_kolumnegenskaper(schema, tabell)`
**Syfte**: Bevarar kolumnspecifika egenskaper innan omstrukturering.

**Sparar**:
- DEFAULT-värden
- NOT NULL-begränsningar
- Kolumnspecifika CHECK-begränsningar
- IDENTITY-definitioner

**Returvärde**: `hex_kolumnegenskaper`-objekt med alla egenskaper.

**Separation från hex_tabellregler**: Håller tydlig skillnad mellan tabellövergripande regler och kolumnspecifika egenskaper.

#### `hex_aterskapa_tabellregler(schema, tabell, regler)`
**Syfte**: Återställer alla hex_tabellregler efter omstrukturering.

**Återskapar i ordning**:
1. Index (behövs ofta av constraints)
2. Constraints (PRIMARY KEY, UNIQUE, CHECK)
3. Främmande nycklar (sist för att undvika cirkelreferenser)

**Felhantering**: Detaljerad loggning av varje SQL-sats för enkel felsökning.

#### `hex_aterskapa_kolumnegenskaper(schema, tabell, egenskaper)`
**Syfte**: Återställer hex_kolumnegenskaper efter omstrukturering.

**Återskapar**:
1. NOT NULL-begränsningar
2. CHECK-begränsningar
3. DEFAULT-värden (hoppar över standardkolumner)
4. IDENTITY-definitioner

**Intelligent hantering**: Hoppar över standardkolumner som redan har rätt DEFAULT-värden.

### Hjälpfunktioner

#### `hex_byt_ut_tabell(schema, tabell, temp_tabell)`
**Syfte**: Atomisk tabellersättning utan dataförlust.

**Process**:
1. Tar bort ursprungstabellen (CASCADE för beroenden)
2. Döper om temporär tabell till originalnamnet

**Användning**: Kritisk del av omstruktureringsprocessen för att byta ut gamla tabeller mot nya.

#### `hex_uppdatera_sekvensnamn(schema, tabell, temp_suffix)`
**Syfte**: Korrigerar IDENTITY-sekvensnamn efter tabellbyte.

**Problem som löses**: När IDENTITY-kolumner skapas i temporära tabeller får sekvenserna temporära namn som måste korrigeras.

**Parameter**: `temp_suffix` – Suffixet att söka efter i sekvensnamnen (default `_temp_0001`).

**Returvärde**: Antal omdöpta sekvenser.

#### `hex_skapa_historik_qa(schema, tabell)`
**Syfte**: Skapar komplett historikhantering för kvalitetssäkring.

**Skapar**:
1. Historiktabell med suffix `_h` och alla originalkolumner
2. Triggerfunktion som loggar UPDATE och DELETE
3. Trigger som automatiskt uppdaterar QA-kolumner
4. Index för snabb sökning på gid och tidpunkt
5. INSERT-triggerfunktion (`hex_tvinga_anvandarvarden`) för kolumner som
   användaren inte får sätta själv
6. Historikkolumnerna på tabellens rad i `hex_metadata`, via `hex_registrera_metadata()`

Namnen på triggerfunktionerna, triggern och indexet kommer från
`hex_objektnamn()`, så att långa tabellnamn ger samma namn vid skapande,
namnbyte, underhåll och borttagning.

Historiktabellen och triggerfunktionen ägs av rollen som körde `CREATE TABLE`
tills nästa `hex_underhall()` för över dem till `hex_systemagare()`.

**Returvärde**: true om historik skapades, false om inte behövs.

**Praktisk användning**: Möjliggör fullständig spårbarhet av alla dataändringar.

#### `hex_underhall()`
**Syfte**: Verifierar och reparerar Hex-strukturen på **befintliga** scheman,
tabeller och roller. Kör alltid av installern efter installation och efter
uppgradering, och går att köra manuellt när som helst.

```sql
SELECT * FROM public.hex_underhall();
```

**Returvärde**: en rad per undersökt objekt med `schema_namn`, `tabell_namn`,
`trigger_namn` (åtgärdstypen) och `atgard` (utfallet), t.ex. `skapad`,
`redan finns`, `redan synkad`, `synkad: N ändringar`, `slutförd`,
`dubbletter: N` eller `fel: <meddelande>`.

**Nitton åtgärdstyper**, i körordning:

| Åtgärd | Vad som repareras |
|---|---|
| ägarskapsöverföring | Scheman, tabeller, sekvenser, funktioner och vyer i Hex-scheman ägs av `hex_systemagare()` |
| `hex_metadata` | Rad i `hex_metadata` för varje Hex-tabell, via `hex_komplettera_metadata()` (`created_by` NULL). Utan raden flyttas inte registerraderna vid `RENAME TO` |
| `objektnamn` | Döper om triggerfunktioner, QA-trigger, gid-sekvens, historikindex, GiST-index och primärnyckel till namnen från `hex_objektnamn()`, via `hex_synka_objektnamn()` i två varv. Rättar namn som kapats eller blivit kvar efter namnbyten i äldre versioner. Rapporterar `synkade: N`. Märkt `HEX-MIGRERING` |
| `hex_tvinga_gid` | BEFORE INSERT som hindrar klienter från att välja eget `gid` med `OVERRIDING SYSTEM VALUE` |
| `hex_tvinga_anvandarvarden` | BEFORE INSERT för kolumner med `anvandare_kan_redigera = false` |
| `gid_primarnyckel` | `PRIMARY KEY (gid)` på tabeller som saknar unikt index på `gid`, plus framflyttning av sekvensen till `max(gid)` |
| `geom_index` | GiST-index på `geom` för varje Hex-tabell med geometrikolumn. Saknade skapas via `hex_sakerstall_geomindex()` (`skapad: <indexnamn>`) |
| `hex_kontrollera_geom` | BEFORE INSERT/UPDATE med OGC-validering på tabeller i datakategorier med `hex_validera_geometri = true` |
| `hex_ta_bort_dummy` | AFTER INSERT som tar bort dummy-raden — återkopplas bara om raden står i `hex_dummy_geometrier` |
| `trg_<tabell>_qa` | BEFORE UPDATE/DELETE på tabeller med historik |
| `afvaktande_geometri` | Slutför FME-tvåsteget för tabeller som har `geom` men står kvar i `hex_afvaktande_geometri` (GiST-index, geometrivalidering, historik) |
| `historiksynk` | `hex_synka_historik()` på varje tabell med historik — saknade kolumner, typkonflikter och QA-triggern |
| rollstruktur | De fyra rollerna per schema, och invarianten att `r_`/`w_` är NOLOGIN |
| `hex_geoserver_roller` | Gruppmedlemskap för LOGIN-tjänstekonton (pg_hba.conf-matchning). Tar bort medlemskap *i* tjänstekontona (`medlem borttagen ur tjänstekontot: <roll>`) och varnar för övriga inloggningsroller som är indirekta medlemmar i gruppen |
| schemabehörigheter | GRANT om per roll och schema, samt `arvs_fran` |
| `ägarskap_schema` | Hex-scheman som ägs av fel roll |
| `ägarskap_objekt` | Tabeller, vyer, sekvenser, främmande tabeller och funktioner som ägs av fel roll |
| geoserver-notifiering | `pg_notify` för scheman vars skyddsnivå har `publiceras_geoserver = true` och som har uppgifter för läskontot (`hex_geoserver_rollnamn()`) |
| `avvikande_srid` | Bygger om `hex_avvikande_srid` mot `hex_srid()`: registrerar tabeller med annat SRID, avregistrerar de som nu stämmer eller inte finns kvar |

**Idempotent**: en andra körning ändrar ingenting och installern skriver då
`Inga åtgärder behövdes`. Utfall som betyder "oförändrat" (`redan finns`,
`redan synkad`, `redan korrekt`, `redan NOLOGIN`, `arvs_fran redan beviljad`)
står i `UNDERHALL_OFORANDRAD` i `install_hex.py` och skrivs inte ut.
Schemabehörigheterna jämför ACL:erna före och efter och rapporterar
`behörigheter uppdaterade` bara när något faktiskt ändrades.
GeoServer-notifieringen skickas vid varje körning och sammanfattas på en egen
rad (`GeoServer-notifiering skickad för N schema(n).`).

> **Körs av ägarrollen eller av superanvändare.** Underhållet skapar saknade
> roller för befintliga scheman, men tjänstekonton (`gs_r_`/`gs_w_`) skapas
> bara när det körs av en superanvändare. Skapar ägarrollen ett konto med
> `CREATEROLE` får den på PostgreSQL 16+ ett automatiskt medlemskap i kontot
> som den inte själv kan återkalla – och blir därmed indirekt medlem i
> `hex_geoserver_roller`. Körs underhållet av ägarrollen rapporteras saknade
> konton och åtgärder som kräver superanvändare som rader vars `atgard`
> börjar med `VARNING:`; resten av underhållet körs som vanligt. Installern
> kör alltid som superanvändare.

#### `hex_tillampa_grupprattigheter()`
**Syfte**: Tillämpar mappningarna i `hex_grupprattigheter` — ger varje
AD-grupproll medlemskap i den Hex-roll den är mappad mot.

**`SECURITY DEFINER`** med låst `search_path`, så att en DBA utan
superuser-rättigheter kan köra den.

**Avvisar tjänstekonton**: en rad vars `hex_roll` är en LOGIN-roll, har
`kan_logga_in = true` i `hex_rolluppgifter` eller är medlem i
`hex_geoserver_roller` beviljas inte. Den ger en `WARNING` och räknas i
`fel`. AD-gruppen skulle annars bli indirekt medlem i `hex_geoserver_roller`.
Mappa mot `r_`/`w_` i stället – det är dem tjänstekontona ärver från.

**Användning**: körs manuellt efter ändringar i `hex_grupprattigheter`. Se
[docs/02_lagg-till-databasanvandare.md](docs/02_lagg-till-databasanvandare.md).

#### `hex_tvinga_gid_fran_sekvens()`
**Syfte**: BEFORE INSERT-trigger som gör sekvensen till den enda källan till `gid`. Kopplas på av `hex_underhall()` och vid tabellskapande.

**Problem som löses**: QGIS och andra klienter kan använda `OVERRIDING SYSTEM VALUE` för att skicka med ett eget `gid` trots `GENERATED ALWAYS`. Triggern kastar klientens värde och sätter `NEW.gid = nextval(sekvens)`.

**Hur klientvärden känns igen**: För en vanlig `INSERT` anropar identity-mekanismen `nextval()` strax före triggern, så `currval() = NEW.gid`. Vid `OVERRIDING SYSTEM VALUE` gör den inte det. `currval()` ensamt räcker dock inte – upprepar klienten samma `gid` över flera rader sammanfaller värdet med `currval` från och med rad två. Triggern jämför därför även med sekvenspositionen vid sin förra avfyrning, sparad per tabell i en sessionsvariabel (`hex.gid_<oid>`). Har sekvensen inte rört sig kan identity-mekanismen inte ha kört för raden.

**Vad som inte får hända**: En vanlig `INSERT` måste behålla sitt identity-värde. En trigger som alltid anropar `nextval()` skulle hoppa över vartannat värde. Testerna 43–47 i `tests/test_stress.sql` täcker båda riktningarna.

#### `hex_sakerstall_gid_primarnyckel(schema, tabell)`
**Syfte**: Säkerställer att `gid` har ett unikt index och att sekvensen ligger före `max(gid)`.

**Problem som löses**: QGIS slår bara upp `nextval()` för en IDENTITY-kolumn som är NOT NULL, har ett unikt index och saknar egen DEFAULT. Utan nyckel får `gid` inget defaultvärde i QGIS och visas som ett tomt obligatoriskt fält – användaren tvingas skriva in ett värde som `hex_tvinga_gid` sedan kastar. Utan unikt index kan dessutom dubbletter skrivas tyst, och QGIS gör sekventiell scanning vid varje redigering eftersom `gid` används som objekt-id.

**Process**:
1. Flyttar fram sekvensen till `max(gid)` om den ligger efter
2. Lägger till `PRIMARY KEY (gid)`, eller `UNIQUE (gid)` om tabellen redan har en primärnyckel på andra kolumner
3. Hoppar över tabeller med dubbletter i `gid` utan att röra data

**Returvärde**: `'skapad'`, `'unik skapad'`, `'redan finns'`, `'saknar gid'`, `'dubbletter: N'` eller `'fel: <meddelande>'`.

**Låsning**: `ADD PRIMARY KEY` tar ACCESS EXCLUSIVE-lås och bygger index. Kostnaden tas en gång per tabell; planera första körningen till ett servicefönster om databasen har stora tabeller.

**Användning**: Anropas av `hex_hantera_ny_tabell()` (steg 7.4) och av `hex_underhall()` för befintliga tabeller.

#### `hex_reparera_gid_dubbletter(schema, tabell, utfor)`
**Syfte**: Hittar – och på begäran åtgärdar – dubbletter i `gid` på tabeller från äldre Hex-versioner. Märkt `HEX-MIGRERING`: dubbletter kan bara ha uppstått innan det unika indexet fanns, så funktionen tas bort när alla databaser är städade.

**Torrkörning som standard**: Utan `utfor => true` rapporteras bara vad som skulle göras. Omnumrering ändrar data och kan inte ångras.

**Omnumrering**: Raden med lägst `ctid` i varje dubblettgrupp behåller sitt `gid`; övriga får nästa sekvensvärde via `SET gid = DEFAULT`. QA-triggern lämnas påslagen så att ändringen hamnar i historiktabellen.

**Returvärde**: En rad per dubblettgrupp med `gid_varde`, `antal_rader` och `atgard`.

**Användning**:
```sql
SELECT * FROM public.hex_reparera_gid_dubbletter('sk1_kba_geo', 'vagar_l');
SELECT * FROM public.hex_reparera_gid_dubbletter('sk1_kba_geo', 'vagar_l', true);
SELECT public.hex_sakerstall_gid_primarnyckel('sk1_kba_geo', 'vagar_l');
```

#### `hex_lagg_till_dummy_geometri(schema, tabell, geometriinfo)` och `hex_ta_bort_dummy_rad()`
**Syfte**: Lägger in respektive tar bort dummy-geometriraden. Se
[Dummy-geometrirad i nya geometritabeller](#7-dummy-geometrirad-i-nya-geometritabeller).

#### `hex_aterskapa_qa_trigger(schema, tabell, historik_tabell)`
**Syfte**: Bygger om QA-triggerfunktionen med modertabellens aktuella
kolumnlista. Bygger om den funktion triggern faktiskt anropar, så att den
fortfarande träffar rätt efter `ALTER TABLE ... RENAME TO`. Anropas via
`hex_synka_historik()`.

#### `hex_flytta_registerposter(schema, gammalt_namn, nytt_namn)`
**Syfte**: Flyttar en omdöpt tabells rader i `hex_dummy_geometrier`,
`hex_afvaktande_geometri` och `hex_avvikande_srid`, som nycklas på namn och inte
på OID. Anropas av `hex_hantera_ny_kolumn()` vid `ALTER TABLE ... RENAME TO`.

Det gamla namnet tas ur `hex_metadata` via tabellens OID, oavsett om tabellen
har historik och oavsett hur satsen är skriven. Saknar tabellen rad (skapad förbi
event-triggrarna och ännu inte efterregistrerad av `hex_underhall()`) flyttas
inget och en WARNING skrivs; `hex_underhall()` steg 11 bygger om
`hex_avvikande_srid` oavsett.

#### `hex_objektnamn(tabell, typ)`
**Syfte**: Ger namnet på ett objekt som hör till en Hex-tabell. Skapar inget
själv; alla som skapar, döper om, reparerar eller tar bort objekten frågar
funktionen och får samma svar.

| `typ` | Namn för `vag_l` |
|---|---|
| `qa` | `trg_fn_vag_l_qa` |
| `insert_audit` | `trg_fn_vag_l_insert_audit` |
| `qa_trigger` | `trg_vag_l_qa` |
| `history_index` | `vag_l_h_idx` |
| `gid_sequence` | `vag_l_gid_seq` |
| `geom_index` | `vag_l_geom_gidx` |
| `pkey` | `vag_l_pkey` |

**Långa namn**: Ryms namnet inom 63 byte returneras det oförändrat. Annars
kortas tabelldelen och de första 12 tecknen av tabellnamnets MD5-hash läggs in
före suffixet, t.ex. `trg_fn_llll…llll_9f1a7c9a5e0d_insert_audit`. Samma
tabellnamn ger alltid samma objektnamn (`IMMUTABLE`), två långa namn med samma
början får olika namn, och suffixet bevaras.

**Problem som löses**: Tidigare byggde varje funktion namnet själv. PostgreSQL
kapar identifierare över 63 byte tyst, så objekt skapades under ett kapat namn
men söktes under det fullständiga, och långa namn med samma början krockade.

En okänd `typ` ger ett fel.

#### `hex_synka_objektnamn(schema, tabell, gammalt_namn, varna)`
**Syfte**: Döper om en tabells härledda objekt till namnen från
`hex_objektnamn()`: båda triggerfunktionerna, QA-triggern, gid-sekvensen,
historikindexet, GiST-indexet på `geom` och primärnyckeln på `gid`.

**Hur objekten hittas**: Via katalogkopplingar, inte via namn – triggern som
anropar funktionen, sekvensen som ägs av `gid`, indexet på `_h`-tabellen,
GiST-indexet på `geom` (bara om det är ensamt) och primärnyckeln på `gid`.
Därför hittas även objekt med kapade eller gamla namn. Saknar tabellen trigger
söks funktionen på namn; en funktion som en annan tabells trigger anropar räknas
då aldrig som tabellens egen.

**Upptagna namn**:
- Triggerfunktion: används målnamnet av en funktion som ingen trigger anropar
  (äldre versioner lämnade `insert_audit`-funktionen kvar vid `DROP TABLE`) tas
  den bort, utan CASCADE. Används den av en annan tabell, eller är den ingen
  triggerfunktion, avbryts med ett Hex-fel.
- Delar två tabeller samma triggerfunktion avbryts med ett fel som kräver att
  kopplingen rättas för hand.
- Sekvens, index och primärnyckel: lämnas med sitt gamla namn. `varna = true`
  ger WARNING, `false` ger NOTICE.

**Metadata**: `hex_registrera_metadata()` anropas bara när något döptes om eller
`hex_metadata.trigger_funktion` pekar fel.

**Returvärde**: antal omdöpta (och borttagna) objekt.

**Anropas av**: `hex_hantera_ny_kolumn()` vid `RENAME TO` och `hex_underhall()`
(åtgärden `objektnamn`).

#### `hex_sakerstall_geomindex(schema, tabell, kolumn)`
**Syfte**: Säkerställer ett GiST-index på geometrikolumnen, med namn från
`hex_objektnamn(tabell, 'geom_index')`. Andra GiST-index på tabellen (t.ex.
FME:s egna) tas bort.

**Problem som löses**: Tidigare användes `CREATE INDEX IF NOT EXISTS` med ett
härlett namn. Ägdes namnet av en annan tabells index – typiskt en tabell som
döpts om, vars index behöll det gamla namnet – hoppades skapandet över tyst och
tabellen saknade spatialt index. Är namnet upptaget skapas nu indexet med ett
namn från PostgreSQL och en WARNING skrivs; `hex_underhall()` döper om det när
namnet blivit ledigt.

**Returvärde**: namnet på indexet tabellen fick.

**Anropas av**: `hex_hantera_ny_tabell()` (steg 8), `hex_hantera_ny_kolumn()`
(geometri som anländer i efterhand) och `hex_underhall()` (åtgärden `geom_index`).

#### Härledda objektnamn vid uppgradering

Databaser från äldre versioner kan ha kapade objektnamn och objekt som behöll
det gamla namnet när tabellen döptes om. `--upgrade` rättar dem utan manuella
steg: `hex_underhall()` kör `hex_synka_objektnamn()` på varje tabell i två varv,
så att en omdöpt tabell först frigör namn som en ny tabell med det gamla namnet
behöver, och skapar sedan saknade GiST-index. Befintliga historikrader bevaras.

Delar två tabeller redan samma triggerfunktion avbryts underhållstransaktionen
med ett tydligt fel och installern rapporterar en varning. Kopplingen måste då
rättas för hand innan underhållet körs igen. Se
[docs/09_installera-uppdatera-hex.md](docs/09_installera-uppdatera-hex.md#migrering-objektnamn-efter-namnbyte).

#### `hex_synka_historik(schema, tabell)`
**Syfte**: Håller historiktabellen i takt med modertabellen. Invarianten är att
historiken innehåller allt modertabellen innehåller och allt den har innehållit:

- Kolumner som saknas i `_h` läggs till.
- Kolumner som tagits bort ur modertabellen ligger kvar i `_h` med sina värden.
  Läggs kolumnen tillbaka återanvänds den.
- Vid typkonflikt (`ALTER COLUMN TYPE`, eller en kolumn som läggs tillbaka med
  annan typ) konverteras historikkolumnen bara om varje värde överlever
  konverteringen oförändrat. Annars döps den gamla kolumnen om till
  `<kolumn>_arkiv_<ÅÅÅÅMMDD>` och en ny läggs till.
- QA-triggern byggs om.

Körs av `hex_hantera_ny_kolumn()` efter varje `ALTER TABLE` – även `RENAME TO`
och ändringar direkt i `_h` – och av `hex_underhall()` för alla tabeller med
historik. Kan QA-triggern inte byggas om avbryts hela `ALTER TABLE`, eftersom
en trigger som inte speglar tabellen tappar historik tyst. Returnerar antal ändringar,
`NULL` om tabellen saknar historik.

```sql
SELECT public.hex_synka_historik('sk1_kba_geo', 'vagar_l');
```

#### `hex_forklara_geometrifel(geom)`
**Syfte**: Returnerar en läsbar förklaring till varför en geometri underkändes
av `hex_validera_geometri()`. Används i felmeddelanden från
`hex_kontrollera_geometri_trigger()`.

#### `hex_schema_regex()` och `hex_systemagare()`
**Syfte**: `hex_schema_regex()` returnerar prefixmönstret
`^(sk0|sk1|sk2|skx)_`, byggt dynamiskt ur `hex_standardiserade_skyddsnivaer`, så
att funktionslogik slipper hårdkoda skyddsnivåprefix. Det är **inte** mönstret
som namnvalideringen använder — `hex_validera_schemanamn()` bygger sitt eget
`^(sk0|sk1|sk2|skx)_(ext|kba|sys)_.+$` ur båda konfigurationstabellerna.

`hex_systemagare()` returnerar ägarrollen och genereras av installern ur
`owner_role` — det är den enda funktionen som inte har en egen fil i
`INSTALL_ORDER`.

#### `hex_geometrisuffix(typ)` och `hex_tabellsuffix(namn)`
**Syfte**: `hex_geometrisuffix()` returnerar det suffix en geometrityp ska ha
enligt `hex_installningar` (t.ex. `_p` för `POINT` och `MULTIPOINTZ`).
`hex_tabellsuffix()` returnerar det geometrisuffix ett namn slutar med, eller
`NULL`. Jämförelsen är exakt – tidigare användes `LIKE '%_p'`, där `_` är ett
jokertecken, så att t.ex. `kartap` godtogs som punkttabell.

#### `hex_srid()` och `hex_srid_namn(srid)`
**Syfte**: `hex_srid()` returnerar förväntat koordinatsystem ur
`hex_installningar.srid` (standard 3007). `hex_srid_namn()` slår upp
koordinatsystemets namn i `spatial_ref_sys`, t.ex. `SWEREF99 12 00`, så att
meddelandena följer med när inställningen ändras.

### Triggerfunktioner

#### `hex_hantera_ny_tabell()`
**Syfte**: Huvudfunktion som omstrukturerar nyskapade tabeller.

**Process (11 steg)**:
1. Validerar tabellnamn och geometri
2. Sparar befintliga regler och egenskaper
3. Bestämmer ny kolumnstruktur
4. Skapar temporär tabell med ny struktur
5. Byter ut tabellerna
5.5. Överför ägarskap på tabell och sekvenser till hex_systemagare()
6. Återskapar alla regler
7. Återskapar alla egenskaper
7.4. Skapar `PRIMARY KEY (gid)` (`hex_sakerstall_gid_primarnyckel`)
7.5. Skapar triggern `hex_tvinga_gid`
8. Skapar GiST-index för geometrikolumn via `hex_sakerstall_geomindex()`
9. Lägger till geometrivalidering för scheman vars datakategori har `hex_validera_geometri = true` i `hex_standardiserade_datakategorier` (standardkonfiguration: `_kba_`)
10. Skapar historik/QA om konfigurerat

**Trigger**: Körs automatiskt vid CREATE TABLE.

**Undantag**: Hoppar över public-schema och historiktabeller.

#### `hex_hantera_ny_kolumn()`
**Syfte**: Tar emot varje `ALTER TABLE` — omorganiserar kolumner när nya läggs till och håller historiken i synk vid alla andra ändringar.

**Problem som löses**: När ALTER TABLE ADD COLUMN körs hamnar nya kolumner sist, vilket bryter standardstrukturen. Andra ändringar (`DROP COLUMN`, `ALTER COLUMN TYPE`, namnbyten) gör QA-triggerns kolumnlista inaktuell.

**Process**, beroende på vad satsen gör:
1. `SET SCHEMA` till ett Hex-schema, eller på en Hex-hanterad tabell → blockeras med `EXCEPTION`
2. `RENAME TO` → det nya namnet valideras med `hex_validera_tabell()`, historiktabellen döps om, `hex_metadata` uppdateras, `hex_synka_objektnamn()` döper om tabellens härledda objekt, QA-triggern byggs om, och raderna i `hex_dummy_geometrier`, `hex_afvaktande_geometri` och `hex_avvikande_srid` flyttas till det nya namnet. Namnbytet känns igen genom att tabellens namn i `pg_class` skiljer sig från det i `hex_metadata` (via OID), inte genom att söka efter `RENAME TO` i satsen – så det fungerar i DO-block, via `EXECUTE` och i flera satser i samma anrop
3. `RENAME COLUMN` → kolumnen döps om i historiktabellen, QA-triggern byggs om
4. Övriga ändringar utom kolumntillägg → `hex_synka_historik()`
5. `ADD COLUMN`, även via `AddGeometryColumn()` (via `EXECUTE` i en funktion känns tillägget bara igen när en afvaktande tabell får `geom`):
   - flyttar standardkolumner med negativ position till slutet och geometrikolumnen allra sist
   - slutför geometrihanteringen om `geom` anlänt i efterhand (suffix, SRID, GiST-index, geometrivalidering, dummy-rad) och tar bort tabellen ur `hex_afvaktande_geometri`
   - kör `hex_synka_historik()` och flyttar standardkolumner och `geom` sist även i historiktabellen

**Trigger**: Körs vid ALTER TABLE.

**Rekursionsskydd**: Använder flagga för att undvika oändliga loopar. Se [LOGIC_MAP.md avsnitt 4](LOGIC_MAP.md#4-alter-table--add-column-och-övriga-ändringar).

#### `hex_hantera_ny_vy()`
**Syfte**: Validerar att nyskapade vyer följer namnstandarden.

**Validering**: Kontrollerar prefix (v_) och suffix baserat på geometriinnehåll.

**Trigger**: Körs vid CREATE VIEW.

**Felmeddelanden**: Ger tydliga instruktioner om korrekt namngivning.

#### `hex_validera_schemanamn()`
**Syfte**: Validerar att nya scheman följer namngivningskonventionen.

**Validering**: Kontrollerar att schemanamn matchar ett mönster byggt dynamiskt från `hex_standardiserade_skyddsnivaer` och `hex_standardiserade_datakategorier`.

**Trigger**: Körs vid CREATE SCHEMA - blockerar ogiltiga schemanamn.

**Undantag**: Systemscheman (public, information_schema, pg_*) valideras inte.

#### `hex_hantera_std_roller()`
**Syfte**: Skapar roller automatiskt när nya scheman skapas, baserat på konfiguration i tabellen `hex_standardiserade_roller`.

**Funktionalitet**:
- Läser rollkonfiguration från `hex_standardiserade_roller`-tabellen
- Evaluerar `schema_uttryck` för att avgöra vilka roller som ska skapas
- Skapar NOLOGIN-grupproller (`r_`/`w_`) och LOGIN-tjänstekonton för GeoServer (`gs_r_`/`gs_w_`), per schema
- Ingen roll är längre global över flera scheman; åtkomst till flera scheman på en gång hanteras via `hex_grupprattigheter`

**Trigger**: Körs vid CREATE SCHEMA via `hex_hantera_std_roller_trigger`.

#### `hex_ta_bort_schemaroller()`
**Syfte**: Städar upp oanvända roller när scheman tas bort.

**Process**: Identifierar borttagna scheman och tar bort roller konfigurerade i `hex_standardiserade_roller` där `ta_bort_med_schema = true`. Hanterar både grupproller och LOGIN-roller.

**Trigger**: Körs vid DROP SCHEMA.

**Nytta**: Håller databasen ren från oanvända säkerhetsobjekt.

#### `hex_hantera_borttagen_tabell()`
**Syfte**: Städar upp när bastabeller tas bort.

**Process**: Identifierar borttagna tabeller och tar bort:
- Motsvarande historiktabell (`_h`) och båda triggerfunktionerna (QA och `insert_audit`). Bara funktioner utan argument som returnerar `trigger` tas bort, och utan CASCADE: ett oväntat beroende avbryter `DROP TABLE` i stället för att raderas tyst. Ett schema vars tabeller tagits bort kan därför tas bort utan CASCADE
- Raderna i `hex_afvaktande_geometri`, `hex_avvikande_srid` och `hex_dummy_geometrier`
- Raden i `hex_metadata`, via `hex_rensa_metadata()` (som tar bort varje rad vars tabell inte längre finns)

**Trigger**: Körs vid DROP TABLE och DROP SCHEMA (SQL_DROP-event). Vid `DROP SCHEMA ... CASCADE` rensas dessutom alla rader för schemat i `hex_metadata`, `hex_afvaktande_geometri`, `hex_avvikande_srid` och `hex_dummy_geometrier`.

**Nytta**: Förhindrar att övergivna historiktabeller, funktioner och afvaktande-rader ackumuleras i databasen.

#### `hex_notifiera_gs()`
**Syfte**: Skickar `pg_notify` till GeoServer-lyssnaren när nya scheman med `publiceras_geoserver = true` skapas (standardkonfiguration: sk0 och sk1).

**Funktionalitet**:
- Filtrerar scheman vars skyddsnivå har `publiceras_geoserver = true` i `hex_standardiserade_skyddsnivaer`
- Skickar schemanamnet som payload på kanalen `geoserver_schema`
- Fel i notifieringen blockerar **inte** schemaskapandet

**Trigger**: Körs vid CREATE SCHEMA via `hex_notifiera_gs_trigger`.

**Mottagare**: Python-lyssnaren (`geoserver_listener.py`) som skapar workspace och PostGIS-datastore i GeoServer.

#### `hex_notifiera_gs_borttagning()`
**Syfte**: Skickar `pg_notify` till GeoServer-lyssnaren när scheman med `publiceras_geoserver = true` tas bort, så att motsvarande workspace rensas ut från GeoServer.

**Funktionalitet**:
- Identifierar borttagna scheman via `pg_event_trigger_dropped_objects()`
- Filtrerar mot `hex_standardiserade_skyddsnivaer` via namnprefixet (schemat är redan borttaget och kan inte frågas direkt)
- Skickar schemanamnet som payload på kanalen `geoserver_schema_drop`
- Fel i notifieringen blockerar **inte** borttagningen av schemat

**Trigger**: Körs vid DROP SCHEMA via `hex_notifiera_gs_borttagning_trigger`.

**Mottagare**: Python-lyssnaren (`geoserver_listener.py`) som tar bort workspace och tillhörande datastores och lager i GeoServer via `DELETE /rest/workspaces/{namn}?recurse=true`.

## Exempel på användning

### Skapa schema med korrekt namngivning

```sql
-- Korrekt namngivning - fungerar
CREATE SCHEMA sk0_ext_sgu;      -- Öppen data från SGU
CREATE SCHEMA sk1_kba_bygg;     -- Kommunal byggdata
CREATE SCHEMA sk2_sys_admin;    -- Begränsad systemdata

-- Felaktig namngivning - blockeras av validering
CREATE SCHEMA min_data;         -- FEL: Följer inte mönstret
CREATE SCHEMA sk3_ext_test;     -- FEL: sk3 finns inte i hex_standardiserade_skyddsnivaer
CREATE SCHEMA sk0_foo_bar;      -- FEL: "foo" finns inte i hex_standardiserade_datakategorier
```

### Grundläggande tabellskapande

```sql
-- Skapa en tabell - systemet lägger automatiskt till standardkolumner
CREATE TABLE sk1_kba_bygg.vattenledningar_l (
    diameter integer,
    material text,
    geom geometry(LineString, 3007)
);

-- Resultatet blir automatiskt (med standardkonfigurationen i
-- hex_standardiserade_kolumner, och eftersom schemat är ett _kba_-schema):
-- gid (primärnyckel)
-- diameter
-- material  
-- skapad_tidpunkt
-- skapad_av
-- andrad_tidpunkt
-- andrad_av
-- geom (flyttad sist)
```

Vilka standardkolumner som läggs till styrs av `schema_uttryck` per rad i
`hex_standardiserade_kolumner`. I standardkonfigurationen får alla scheman `gid`
och `skapad_tidpunkt`, medan `skapad_av`, `andrad_tidpunkt` och `andrad_av` bara
läggs till i `_kba_`-scheman. Samma tabell i t.ex. `sk0_ext_sgu` hade alltså
bara fått `gid` och `skapad_tidpunkt`.

### Lägga till kolumner

```sql
-- Lägg till en kolumn - strukturen bevaras automatiskt
ALTER TABLE sk1_kba_bygg.vattenledningar_l ADD COLUMN tryck numeric;

-- Kolumnen läggs till före standardkolumnerna och geometrin
```

### Skapa vyer med korrekt namngivning

```sql
-- Korrekt namngivning för vy med punktgeometrier
CREATE VIEW sk1_kba_bygg.v_brunnar_p AS
SELECT * FROM sk1_kba_bygg.brunnar_p
WHERE status = 'aktiv';

-- Vid geometritransformationer, använd explicit typkonvertering
CREATE VIEW sk1_kba_bygg.v_buffrade_ledningar_y AS
SELECT 
    gid,
    ST_Buffer(geom, 10)::geometry(Polygon, 3007) as geom
FROM sk1_kba_bygg.vattenledningar_l;
```

## Konfiguration

### Anpassa standardkolumner

```sql
-- Lägg till en ny standardkolumn för externa datakällor
INSERT INTO hex_standardiserade_kolumner(
    kolumnnamn, 
    ordinal_position, 
    datatyp, 
    schema_uttryck, 
    beskrivning,
    historik_qa
) VALUES (
    'extern_id',           -- Kolumnnamn
    2,                     -- Position (efter gid)
    'text',                -- Datatyp
    'LIKE ''%_ext_%''',    -- Endast för externa scheman
    'ID från extern datakälla',
    false                  -- Använd DEFAULT, inte trigger
);

-- Lägg till kolumn som uppdateras via trigger
INSERT INTO hex_standardiserade_kolumner(
    kolumnnamn, 
    ordinal_position, 
    datatyp,
    default_varde,
    schema_uttryck, 
    beskrivning,
    historik_qa
) VALUES (
    'senaste_kontroll',
    -5,                    -- Placeras sist
    'timestamptz',
    'NOW()',              -- Standardvärde
    'LIKE ''%_kba_%''',   -- Endast för interna scheman
    'Tidpunkt för senaste kvalitetskontroll',
    true                  -- Uppdateras via trigger
);
```

### Schemauttryck - exempel

```sql
-- Olika sätt att filtrera vilka scheman som får kolumner:

-- Alla scheman
schema_uttryck = 'IS NOT NULL'

-- Specifikt schema
schema_uttryck = '= ''sk0_ext_sgu'''

-- Scheman som innehåller viss text
schema_uttryck = 'LIKE ''%_ext_%'''    -- Externa datakällor
schema_uttryck = 'LIKE ''%_kba_%'''    -- Interna datakällor

-- Scheman som INTE innehåller viss text
schema_uttryck = 'NOT LIKE ''%_sys_%''' -- Inte systemscheman

-- Flera specifika scheman
schema_uttryck = 'IN (''sk0_ext_sgu'', ''sk1_ext_lantmateriet'')'

-- Kombinerade villkor
schema_uttryck = 'LIKE ''sk%'' AND NOT LIKE ''%_sys_%'''
```

### Anpassa roller per schema

Vilka roller som skapas när ett schema skapas styrs av tabellen `hex_standardiserade_roller`:

```sql
-- Visa aktuell rollkonfiguration
SELECT rollnamn, rolltyp, schema_uttryck, kan_logga_in, arvs_fran, ta_bort_med_schema
FROM hex_standardiserade_roller
ORDER BY gid;

-- Lägg till ett dedikerat läs-tjänstekonto för ett internt verktyg,
-- men bara för sk2-scheman (som inte publiceras till GeoServer).
INSERT INTO hex_standardiserade_roller (
    rollnamn,
    rolltyp,
    schema_uttryck,
    kan_logga_in,
    arvs_fran,
    ta_bort_med_schema
) VALUES (
    'app_r_{schema}',       -- {schema} ersätts med det faktiska schemanamnet
    'read',
    'LIKE ''sk2_%''',       -- Matchar alla sk2-scheman
    true,                   -- LOGIN-tjänstekonto med autogenererat lösenord
    'r_{schema}',           -- Ärver behörigheter från NOLOGIN-gruppen r_{schema}
    true                    -- Tas bort när schemat droppas
);
```

Fördefinierade roller (installeras med Hex):

| Roll | Typ | Matchar | kan_logga_in | Ärver från | Raderas med schema |
|---|---|---|---|---|---|
| `r_{schema}` | read | IS NOT NULL (alla) | Nej (NOLOGIN) | — | Ja |
| `w_{schema}` | write | IS NOT NULL (alla) | Nej (NOLOGIN) | — | Ja |
| `gs_r_{schema}` | read | IS NOT NULL (alla) | Ja (LOGIN) | `r_{schema}` | Ja |
| `gs_w_{schema}` | write | IS NOT NULL (alla) | Ja (LOGIN) | `w_{schema}` | Ja |

> Se LOGIC_MAP.md avsnitt 2 (CREATE SCHEMA) för detaljerat flöde.

## Felsökning

### Aktivera detaljerad loggning

```sql
-- Visa alla NOTICE-meddelanden för detaljerad information
SET client_min_messages = 'notice';

-- Testa systemet med en enkel tabell
CREATE TABLE sk0_ext_test.test_tabell_p (
    namn text,
    geom geometry(Point, 3007)
);

-- Kontrollera resultatet
\d sk0_ext_test.test_tabell_p
```

### Vanliga problem och lösningar

**Problem**: Schema kan inte skapas  
**Lösning**: Kontrollera att schemanamnet följer namnkonventionen — se giltiga prefix och kategorier i `hex_standardiserade_skyddsnivaer` och `hex_standardiserade_datakategorier` (t.ex. `sk0_kba_bygg`, `skx_ext_test`)

**Problem**: Tabell skapas inte med standardkolumner  
**Lösning**: Kontrollera att alla triggers är aktiverade och att schemat inte är 'public'

**Problem**: Geometrikolumn hamnar inte sist  
**Lösning**: Verifiera att geometrikolumnen heter exakt 'geom'

**Problem**: Fel vid omstrukturering  
**Lösning**: Kontrollera loggmeddelanden för detaljerad felinformation

**Problem**: Historiktabell skapas inte  
**Lösning**: Verifiera att minst en kolumn har `historik_qa = true` i `hex_standardiserade_kolumner`

### Kontrollera systemstatus

```sql
-- Lista alla event triggers
SELECT evtname, evtevent, evtenabled 
FROM pg_event_trigger 
ORDER BY evtname;

-- Lista alla konfigurerade standardkolumner
SELECT kolumnnamn, ordinal_position, datatyp, schema_uttryck, historik_qa
FROM hex_standardiserade_kolumner
ORDER BY ordinal_position;

-- Kontrollera vilka av dem ett visst schema faktiskt får.
-- OBS: schema_uttryck är ett SQL-predikat ('IS NOT NULL', 'LIKE ''%_kba_%''')
-- och inte ett LIKE-mönster – det måste evalueras dynamiskt.
DO $$
DECLARE
    mal_schema text := 'sk1_kba_bygg';
    r record;
    traffar boolean;
BEGIN
    FOR r IN SELECT kolumnnamn, ordinal_position, datatyp, schema_uttryck
             FROM hex_standardiserade_kolumner ORDER BY ordinal_position
    LOOP
        EXECUTE format('SELECT %L %s', mal_schema, r.schema_uttryck) INTO traffar;
        IF traffar THEN
            RAISE NOTICE '% (pos %, %)', r.kolumnnamn, r.ordinal_position, r.datatyp;
        END IF;
    END LOOP;
END;
$$;

-- Verifiera att funktionerna finns (samtliga har hex_-prefix)
SELECT p.proname
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname LIKE 'hex\_%'
ORDER BY p.proname;
```

## Avinstallation

### Rekommenderad metod — installationsskriptet

Det enklaste sättet att ta bort systemet är via installationsskriptet:

```bash
python install_hex.py --uninstall
```

Skriptet kör alla DROP-satser i rätt ordning och rullar tillbaka om något misslyckas.

### Manuell avinstallation

Vill du köra SQL direkt finns hela `DROP`-blocket i
[docs/10_avinstallera-hex.md](docs/10_avinstallera-hex.md#metod-2--manuell-sql).
Det är avsiktligt bara dokumenterat på ett ställe: blocket måste hållas i takt
med `UNINSTALL_SQL` i `install_hex.py`, och en andra kopia här driver isär.
`tests/test_installer.py` kontrollerar att docs/10 och `UNINSTALL_SQL` stämmer
överens.

Ordningen i blocket är viktig — event-triggers måste tas bort innan
funktionerna de anropar, och typerna sist av allt, efter funktionerna som tar
dem som argument.

> **Rollen `hex_geoserver_roller` tas inte bort.** Den är en klusterroll som
> delas av alla databaser i klustret som kör Hex, och den är målet för
> `pg_hba.conf`-posten `+hex_geoserver_roller`. Varken `--uninstall` eller det
> manuella blocket rör den. Se
> [docs/10](docs/10_avinstallera-hex.md#rollen-hex_geoserver_roller--ta-inte-bort-den-rutinmässigt).

> **Schemats roller överlever också avinstallationen.** `r_`, `w_`, `gs_r_` och
> `gs_w_` per schema tas bara bort av `DROP SCHEMA`, via event-triggern
> `hex_ta_bort_schemaroller_trigger`. Avinstallerar du Hex medan schemana finns
> kvar blir rollerna kvar i klustret, och event-triggern som skulle ha städat
> dem är borta. Droppa schemana först, eller ta bort rollerna för hand efteråt.

## Licens

MIT License - Se LICENSE-filen för detaljer

## Bidrag

Bidrag välkomnas! Skapa en issue eller pull request på GitHub.

## Support

För frågor och support, kontakta databasadministratören eller skapa en issue i projektets GitHub-repository.
