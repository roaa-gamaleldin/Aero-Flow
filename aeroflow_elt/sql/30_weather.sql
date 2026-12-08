-- =====================================================================
-- AeroFlow · 30_weather.sql
-- raw.metar_records (JSON) -> staging.metar -> core.weather_observations
--   * fields are read straight from JSON with ->> (no Python parsing)
--   * wdir can be a number or 'VRB' (variable)  -> wind_variable flag
--   * visib can be '10+' or '6+' ("or more")    -> visibility_plus flag
--   * runs repeat over time, so the same observation arrives many times:
--     keep the most recently received copy (handles corrected reports too)
-- =====================================================================
DELETE FROM ops.rejected_rows WHERE dataset = 'weather';

DROP TABLE IF EXISTS staging.metar;
CREATE TABLE staging.metar AS
SELECT r.raw_id,
       r.fetched_at_utc,
       NULLIF(upper(trim(p ->> 'icaoId')), '')                                  AS icao_code,
       CASE WHEN p ->> 'obsTime' ~ '^\d+$' THEN to_timestamp((p ->> 'obsTime')::bigint) END AS obs_time_utc,
       CASE WHEN p ->> 'receiptTime' ~ '^\d{4}-\d{2}-\d{2}'
            THEN (p ->> 'receiptTime')::timestamp AT TIME ZONE 'UTC' END        AS receipt_time_utc,
       COALESCE(NULLIF(upper(trim(p ->> 'metarType')), ''), 'METAR')            AS metar_type,
       staging.to_num(p ->> 'temp')                                             AS temp_c,
       staging.to_num(p ->> 'dewp')                                             AS dewpoint_c,
       round(staging.to_num(p ->> 'wdir'))::int                                 AS wind_dir_deg,
       upper(COALESCE(p ->> 'wdir', '')) = 'VRB'                                AS wind_variable,
       round(staging.to_num(p ->> 'wspd'))::int                                 AS wind_speed_kt,
       round(staging.to_num(p ->> 'wgst'))::int                                 AS wind_gust_kt,
       staging.to_num(rtrim(p ->> 'visib', '+'))                                AS visibility_sm,
       COALESCE(p ->> 'visib', '') LIKE '%+'                                    AS visibility_plus,
       staging.to_num(p ->> 'altim')                                            AS pressure_hpa,
       NULLIF(p ->> 'cover', '')                                                AS cloud_cover,
       CASE WHEN p ->> 'fltCat' IN ('VFR', 'MVFR', 'IFR', 'LIFR') THEN p ->> 'fltCat' END AS flight_category,
       NULLIF(p ->> 'rawOb', '')                                                AS raw_metar,
       p                                                                        AS raw_row
FROM raw.metar_records r, LATERAL (SELECT r.payload AS p) x;

INSERT INTO ops.rejected_rows (dataset, reason, row_data)
SELECT 'weather',
       CASE WHEN icao_code IS NULL OR obs_time_utc IS NULL OR raw_metar IS NULL
                THEN 'missing station, observation time or METAR text'
            WHEN metar_type NOT IN ('METAR', 'SPECI') THEN 'unknown report type'
            WHEN NOT EXISTS (SELECT 1 FROM core.airports a WHERE a.is_network AND a.icao_code = m.icao_code)
                THEN 'station not in airport network'
            ELSE 'physically impossible value (temperature, wind)' END,
       raw_row
FROM staging.metar m
WHERE icao_code IS NULL OR obs_time_utc IS NULL OR raw_metar IS NULL
   OR metar_type NOT IN ('METAR', 'SPECI')
   OR NOT EXISTS (SELECT 1 FROM core.airports a WHERE a.is_network AND a.icao_code = m.icao_code)
   OR temp_c NOT BETWEEN -90 AND 60
   OR wind_speed_kt NOT BETWEEN 0 AND 250
   OR wind_dir_deg NOT BETWEEN 0 AND 360;

INSERT INTO core.weather_observations (airport_id, icao_code, obs_time_utc, metar_type, temp_c,
       dewpoint_c, wind_dir_deg, wind_variable, wind_speed_kt, wind_gust_kt, visibility_sm,
       visibility_plus, pressure_hpa, cloud_cover, flight_category, raw_metar)
SELECT DISTINCT ON (a.airport_id, m.obs_time_utc, m.metar_type)
       a.airport_id, m.icao_code, m.obs_time_utc, m.metar_type, m.temp_c, m.dewpoint_c,
       m.wind_dir_deg, m.wind_variable, m.wind_speed_kt, m.wind_gust_kt, m.visibility_sm,
       m.visibility_plus, m.pressure_hpa, m.cloud_cover, m.flight_category, m.raw_metar
FROM staging.metar m
JOIN core.airports a ON a.is_network AND a.icao_code = m.icao_code
WHERE m.obs_time_utc IS NOT NULL AND m.raw_metar IS NOT NULL
  AND m.metar_type IN ('METAR', 'SPECI')
  AND (m.temp_c IS NULL OR m.temp_c BETWEEN -90 AND 60)
  AND (m.wind_speed_kt IS NULL OR m.wind_speed_kt BETWEEN 0 AND 250)
  AND (m.wind_dir_deg IS NULL OR m.wind_dir_deg BETWEEN 0 AND 360)
ORDER BY a.airport_id, m.obs_time_utc, m.metar_type,
         m.receipt_time_utc DESC NULLS LAST, m.raw_id DESC
ON CONFLICT (airport_id, obs_time_utc, metar_type) DO UPDATE SET
    temp_c = EXCLUDED.temp_c, dewpoint_c = EXCLUDED.dewpoint_c,
    wind_dir_deg = EXCLUDED.wind_dir_deg, wind_variable = EXCLUDED.wind_variable,
    wind_speed_kt = EXCLUDED.wind_speed_kt, wind_gust_kt = EXCLUDED.wind_gust_kt,
    visibility_sm = EXCLUDED.visibility_sm, visibility_plus = EXCLUDED.visibility_plus,
    pressure_hpa = EXCLUDED.pressure_hpa, cloud_cover = EXCLUDED.cloud_cover,
    flight_category = EXCLUDED.flight_category, raw_metar = EXCLUDED.raw_metar;
