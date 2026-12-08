-- =====================================================================
-- AeroFlow · 10_countries_airports.sql
-- raw.ourairports_*  ->  staging  ->  core.countries, core.airports
--
-- Network rule (1,150 airports in ~216 countries):
--   type = 'large_airport' AND scheduled_service = 'yes'
--   AND valid IATA (3) AND valid ICAO (4) AND a valid IANA time zone
--   The 30 hubs (raw.hub_airports) are always part of the network.
-- Loads use UPSERT (INSERT ... ON CONFLICT) so tables that other parts of the
-- project create later (gates, simulated flights ...) are never wiped.
-- =====================================================================
DELETE FROM ops.rejected_rows WHERE dataset IN ('countries', 'airports');

-- ---------------------------------------------------------------- countries
DROP TABLE IF EXISTS staging.countries;
CREATE TABLE staging.countries AS
SELECT NULLIF(upper(trim(code)), '')      AS country_code,
       NULLIF(trim(name), '')             AS country_name,
       NULLIF(upper(trim(continent)), '') AS continent,
       to_jsonb(c)                        AS raw_row
FROM raw.ourairports_countries c;
-- Note: 'NA' (Namibia / North America) is plain text here - no missing-value trap in SQL.

INSERT INTO ops.rejected_rows (dataset, reason, row_data)
SELECT 'countries', 'invalid country code, name or continent', raw_row
FROM staging.countries
WHERE country_code !~ '^[A-Z]{2}$' OR country_code IS NULL OR country_name IS NULL
   OR continent NOT IN ('AF','AN','AS','EU','NA','OC','SA') OR continent IS NULL;

INSERT INTO core.countries (country_code, country_name, continent)
SELECT DISTINCT ON (country_code) country_code, country_name, continent
FROM staging.countries
WHERE country_code ~ '^[A-Z]{2}$' AND country_name IS NOT NULL
  AND continent IN ('AF','AN','AS','EU','NA','OC','SA')
ORDER BY country_code
ON CONFLICT (country_code) DO UPDATE
SET country_name = EXCLUDED.country_name, continent = EXCLUDED.continent;

-- ---------------------------------------------------------------- airports
DROP TABLE IF EXISTS staging.airports;
CREATE TABLE staging.airports AS
WITH typed AS (
    SELECT NULLIF(upper(trim(a.ident)), '')                         AS airport_id,
           NULLIF(trim(a.name), '')                                 AS airport_name,
           NULLIF(trim(a.municipality), '')                         AS city,
           NULLIF(upper(trim(a.iso_country)), '')                   AS country_code,
           staging.to_num(a.latitude_deg)                           AS latitude,
           staging.to_num(a.longitude_deg)                          AS longitude,
           round(staging.to_num(a.elevation_ft))::int               AS elevation_ft,
           trim(a.type)                                             AS airport_type,
           lower(trim(a.scheduled_service)) = 'yes'                 AS scheduled_service,
           CASE WHEN upper(trim(a.iata_code)) ~ '^[A-Z0-9]{3}$' THEN upper(trim(a.iata_code)) END AS iata_code,
           -- ICAO: use icao_code, else gps_code when it looks like an ICAO code
           COALESCE(CASE WHEN upper(trim(a.icao_code)) ~ '^[A-Z0-9]{4}$' THEN upper(trim(a.icao_code)) END,
                    CASE WHEN upper(trim(a.gps_code))  ~ '^[A-Z]{4}$'    THEN upper(trim(a.gps_code))  END) AS icao_code,
           to_jsonb(a)                                              AS raw_row
    FROM raw.ourairports_airports a
)
SELECT t.*,
       h.icao_code IS NOT NULL                                      AS is_hub,
       h.region                                                     AS hub_region,
       z.name                                                       AS timezone   -- only valid IANA names
FROM typed t
LEFT JOIN raw.hub_airports h ON upper(trim(h.icao_code)) = t.icao_code
-- time zone lookup: match by airport_id, else by ICAO, else by IATA
-- (OurAirports sometimes renames an ident; the codes stay the same)
LEFT JOIN LATERAL (
    SELECT tz.timezone FROM raw.airport_timezones tz
    WHERE NULLIF(trim(tz.timezone), '') IS NOT NULL
      AND (upper(trim(tz.airport_id)) = t.airport_id
           OR (t.icao_code IS NOT NULL AND upper(trim(tz.icao_code)) = t.icao_code)
           OR (t.iata_code IS NOT NULL AND upper(trim(tz.iata_code)) = t.iata_code))
    ORDER BY (upper(trim(tz.airport_id)) = t.airport_id) DESC,
             (upper(trim(tz.icao_code)) = t.icao_code) DESC
    LIMIT 1) tz ON true
LEFT JOIN pg_timezone_names z ON z.name = tz.timezone
WHERE t.airport_type = 'large_airport' OR h.icao_code IS NOT NULL;

-- Reject rows that can never be a valid airport
INSERT INTO ops.rejected_rows (dataset, reason, row_data)
SELECT 'airports',
       CASE WHEN airport_id IS NULL OR airport_name IS NULL THEN 'missing airport_id or name'
            WHEN latitude IS NULL OR longitude IS NULL
              OR latitude NOT BETWEEN -90 AND 90 OR longitude NOT BETWEEN -180 AND 180
                 THEN 'latitude/longitude missing or out of range'
            ELSE 'unknown country code' END,
       raw_row
FROM staging.airports s
WHERE airport_id IS NULL OR airport_name IS NULL
   OR latitude IS NULL OR longitude IS NULL
   OR latitude NOT BETWEEN -90 AND 90 OR longitude NOT BETWEEN -180 AND 180
   OR NOT EXISTS (SELECT 1 FROM core.countries c WHERE c.country_code = s.country_code);

-- Network membership; IATA/ICAO must be unique inside the network (join keys)
DROP TABLE IF EXISTS staging.airports_final;
CREATE TABLE staging.airports_final AS
WITH valid AS (
    SELECT s.* FROM staging.airports s
    WHERE airport_id IS NOT NULL AND airport_name IS NOT NULL
      AND latitude BETWEEN -90 AND 90 AND longitude BETWEEN -180 AND 180
      AND EXISTS (SELECT 1 FROM core.countries c WHERE c.country_code = s.country_code)
), candidates AS (
    SELECT v.*,
           (is_hub OR (airport_type = 'large_airport' AND scheduled_service))
           AND iata_code IS NOT NULL AND icao_code IS NOT NULL AND timezone IS NOT NULL AS candidate
    FROM valid v
), ranked AS (
    SELECT c.*,
           row_number() OVER (PARTITION BY candidate, iata_code ORDER BY is_hub DESC, airport_id) AS rn_iata,
           row_number() OVER (PARTITION BY candidate, icao_code ORDER BY is_hub DESC, airport_id) AS rn_icao
    FROM candidates c
)
SELECT DISTINCT ON (airport_id) r.*,
       candidate AND rn_iata = 1 AND rn_icao = 1 AS is_network
FROM ranked r
ORDER BY airport_id;

INSERT INTO core.airports (airport_id, iata_code, icao_code, airport_name, city, country_code,
                           latitude, longitude, elevation_ft, timezone, airport_type,
                           is_network, is_hub, hub_region, loaded_at_utc)
SELECT airport_id, iata_code, icao_code, airport_name, city, country_code,
       round(latitude, 6), round(longitude, 6), elevation_ft, timezone, airport_type,
       is_network, is_hub, hub_region, now()
FROM staging.airports_final
ON CONFLICT (airport_id) DO UPDATE SET
    iata_code = EXCLUDED.iata_code, icao_code = EXCLUDED.icao_code,
    airport_name = EXCLUDED.airport_name, city = EXCLUDED.city,
    country_code = EXCLUDED.country_code, latitude = EXCLUDED.latitude,
    longitude = EXCLUDED.longitude, elevation_ft = EXCLUDED.elevation_ft,
    timezone = EXCLUDED.timezone, airport_type = EXCLUDED.airport_type,
    is_network = EXCLUDED.is_network, is_hub = EXCLUDED.is_hub,
    hub_region = EXCLUDED.hub_region, loaded_at_utc = EXCLUDED.loaded_at_utc;
