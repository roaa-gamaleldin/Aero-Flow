-- =====================================================================
-- AeroFlow · 20_flights.sql
-- raw.bts_ontime -> staging -> core.airlines, core.routes, core.aircraft,
--                               core.flights, core.flight_delays
--
-- Scope : flights whose origin AND destination are network airports.
-- Times : BTS gives LOCAL clock times 'HHMM' -> converted to UTC with each
--         airport's IANA time zone (origin for departure, destination for arrival).
-- Actual time = scheduled time + delay minutes (correct across midnight).
-- =====================================================================
DELETE FROM ops.rejected_rows WHERE dataset IN ('flights', 'airlines');

-- ------------------------------------------------------------ 1) typing
DROP TABLE IF EXISTS staging.bts_typed;
CREATE TABLE staging.bts_typed AS
SELECT CASE WHEN r.flight_date ~ '^\d{4}-\d{2}-\d{2}$' THEN r.flight_date::date END AS flight_date,
       NULLIF(upper(trim(r.reporting_airline)), '')                  AS carrier,
       NULLIF(trim(r.flight_number), '')                             AS flight_number,
       CASE WHEN upper(trim(r.tail_number)) ~ '^[A-Z0-9-]{2,10}$' THEN upper(trim(r.tail_number)) END AS tail_number,
       NULLIF(upper(trim(r.origin)), '')                             AS origin,
       NULLIF(upper(trim(r.dest)), '')                               AS dest,
       lpad(trim(r.crs_dep_time), 4, '0')                            AS crs_dep_hhmm,
       staging.hhmm_to_min(r.crs_dep_time)                           AS dep_min,
       staging.hhmm_to_min(r.crs_arr_time)                           AS arr_min,
       NULLIF(lpad(trim(r.dep_time), 4, '0'), '0000')                AS dep_time_hhmm,   -- for verification
       round(staging.to_num(r.dep_delay))::int                       AS dep_delay_min,
       round(staging.to_num(r.arr_delay))::int                       AS arr_delay_min,
       COALESCE(staging.to_num(r.cancelled), 0) = 1                  AS cancelled,
       NULLIF(upper(trim(r.cancellation_code)), '')                  AS cancellation_code,
       COALESCE(staging.to_num(r.diverted), 0) = 1                   AS diverted,
       round(staging.to_num(r.crs_elapsed_time))::int                AS crs_elapsed_min,
       staging.to_num(r.distance)                                    AS distance_miles,
       round(staging.to_num(r.carrier_delay))::int                   AS carrier_delay,
       round(staging.to_num(r.weather_delay))::int                   AS weather_delay,
       round(staging.to_num(r.nas_delay))::int                       AS nas_delay,
       round(staging.to_num(r.security_delay))::int                  AS security_delay,
       round(staging.to_num(r.late_aircraft_delay))::int             AS late_aircraft_delay,
       r.source_file,
       to_jsonb(r)                                                   AS raw_row
FROM raw.bts_ontime r;

-- ------------------------------------------------------------ 2) scope + reject
DROP TABLE IF EXISTS staging.bts_scope;
CREATE TABLE staging.bts_scope AS
SELECT t.*, o.airport_id AS origin_airport_id, o.timezone AS origin_tz,
            d.airport_id AS dest_airport_id,   d.timezone AS dest_tz
FROM staging.bts_typed t
JOIN core.airports o ON o.is_network AND o.iata_code = t.origin
JOIN core.airports d ON d.is_network AND d.iata_code = t.dest;

INSERT INTO ops.rejected_rows (dataset, reason, row_data)
SELECT 'flights',
       CASE WHEN origin = dest THEN 'origin equals destination'
            ELSE 'missing/invalid essential field (date, carrier, number or scheduled time)' END,
       raw_row
FROM staging.bts_scope
WHERE flight_date IS NULL OR carrier IS NULL OR flight_number IS NULL
   OR dep_min IS NULL OR arr_min IS NULL OR origin = dest;

-- ------------------------------------------------------------ 3) times + dedupe
DROP TABLE IF EXISTS staging.bts_flights;
CREATE TABLE staging.bts_flights AS
-- Scheduled arrival in UTC = scheduled departure (UTC) + scheduled block time (CRSElapsedTime).
-- This is exact even across midnight and the International Date Line (e.g. Honolulu -> Guam).
-- Fallback when the block time is missing: local arrival on the same day, or the next day if
-- it is more than 3h before departure. Quality checks verify the result against BTS CRSArrTime.
WITH valid AS (
    SELECT s.*, s.flight_date + make_interval(mins => s.dep_min) AS sched_dep_local
    FROM staging.bts_scope s
    WHERE flight_date IS NOT NULL AND carrier IS NOT NULL AND flight_number IS NOT NULL
      AND dep_min IS NOT NULL AND arr_min IS NOT NULL AND origin <> dest
), dep AS (
    SELECT v.*, v.sched_dep_local AT TIME ZONE v.origin_tz AS sched_dep_utc FROM valid v
), utc AS (
    SELECT d.*,
           CASE WHEN d.crs_elapsed_min > 0
                THEN d.sched_dep_utc + make_interval(mins => d.crs_elapsed_min)
                ELSE (d.flight_date + make_interval(mins => d.arr_min)
                      + CASE WHEN d.arr_min < d.dep_min - 180 THEN interval '1 day' ELSE interval '0' END)
                     AT TIME ZONE d.dest_tz
           END AS sched_arr_utc
    FROM dep d
), utc2 AS (
    SELECT u.*, u.sched_arr_utc AT TIME ZONE u.dest_tz AS sched_arr_local FROM utc u
), ranked AS (
    SELECT u.*,
           row_number() OVER (PARTITION BY carrier, flight_number, sched_dep_utc
                              ORDER BY source_file DESC, origin, dest) AS rn
    FROM utc2 u
)
SELECT r.*,
       r.sched_dep_utc + make_interval(mins => r.dep_delay_min) AS actual_dep_utc,
       r.sched_arr_utc + make_interval(mins => r.arr_delay_min) AS actual_arr_utc,
       r.sched_dep_local + make_interval(mins => r.dep_delay_min) AS actual_dep_local,
       md5('BTS|' || r.carrier || '|' || r.flight_number || '|' || r.flight_date
           || '|' || r.origin || '|' || r.dest || '|' || r.crs_dep_hhmm)::uuid AS flight_id
FROM ranked r;

INSERT INTO ops.rejected_rows (dataset, reason, row_data)
SELECT 'flights', 'duplicate flight (same airline, number and scheduled departure)', raw_row
FROM staging.bts_flights WHERE rn > 1;
DELETE FROM staging.bts_flights WHERE rn > 1;

-- ------------------------------------------------------------ 4) airlines
-- BTS carriers get the official BTS name. OpenFlights is used for the rest of
-- the world and for ICAO codes - but only when its name agrees with BTS
-- (OpenFlights is community data, partly outdated, e.g. YX was Midwest, now Republic).
DROP TABLE IF EXISTS staging.airlines;
CREATE TABLE staging.airlines AS
WITH ofl AS (
    SELECT DISTINCT ON (upper(trim(iata)))
           upper(trim(iata)) AS iata,
           CASE WHEN upper(trim(icao)) ~ '^[A-Z]{3}$' THEN upper(trim(icao)) END AS icao,
           trim(name) AS name, NULLIF(trim(country), '') AS country
    FROM raw.openflights_airlines
    WHERE upper(trim(active)) = 'Y' AND upper(trim(iata)) ~ '^[A-Z0-9]{2}$'
    ORDER BY upper(trim(iata)), (icao IS NOT NULL) DESC, (callsign IS NOT NULL) DESC,
             staging.to_num(airline_id)
), bts AS (
    SELECT DISTINCT f.carrier, bc.description
    FROM staging.bts_flights f
    LEFT JOIN (SELECT DISTINCT ON (upper(trim(code))) upper(trim(code)) AS code, trim(description) AS description
               FROM raw.bts_carriers ORDER BY upper(trim(code)), description) bc ON bc.code = f.carrier
), first_word AS (
    SELECT b.carrier, b.description, o.icao, o.name AS of_name,
           split_part(regexp_replace(lower(b.description), '[^a-z0-9 ]', '', 'g'), ' ', 1) =
           split_part(regexp_replace(lower(o.name),        '[^a-z0-9 ]', '', 'g'), ' ', 1) AS names_agree
    FROM bts b LEFT JOIN ofl o ON o.iata = b.carrier
)
SELECT carrier AS iata_code,
       CASE WHEN names_agree THEN icao END AS icao_code,
       description AS airline_name, 'United States' AS country_name,
       true AS in_bts_data, 'BTS' AS name_source,
       CASE WHEN of_name IS NOT NULL AND NOT names_agree
            THEN 'openflights_outdated(was:' || of_name || ');' ELSE '' END AS quality_flags
FROM first_word
UNION ALL
SELECT iata, icao, name, country, false, 'OpenFlights', ''
FROM ofl WHERE iata NOT IN (SELECT carrier FROM bts);

INSERT INTO core.airlines (iata_code, icao_code, airline_name, country_name, in_bts_data,
                           name_source, quality_flags)
SELECT iata_code, icao_code, COALESCE(airline_name, 'Unknown (' || iata_code || ')'),
       country_name, in_bts_data, name_source, quality_flags
FROM staging.airlines
ON CONFLICT (iata_code) DO UPDATE SET
    icao_code = EXCLUDED.icao_code, airline_name = EXCLUDED.airline_name,
    country_name = EXCLUDED.country_name, in_bts_data = EXCLUDED.in_bts_data,
    name_source = EXCLUDED.name_source, quality_flags = EXCLUDED.quality_flags;

-- ------------------------------------------------------------ 5) routes
INSERT INTO core.routes (origin_airport_id, dest_airport_id, distance_km, typical_duration_min)
SELECT origin_airport_id, dest_airport_id,
       round(avg(distance_miles) * 1.609344)::int,
       round(percentile_cont(0.5) WITHIN GROUP (ORDER BY crs_elapsed_min))::int
FROM staging.bts_flights
WHERE distance_miles > 0
GROUP BY origin_airport_id, dest_airport_id
ON CONFLICT (origin_airport_id, dest_airport_id) DO UPDATE SET
    distance_km = EXCLUDED.distance_km, typical_duration_min = EXCLUDED.typical_duration_min;

-- ------------------------------------------------------------ 6) aircraft (tail numbers)
INSERT INTO core.aircraft (registration, airline_id)
SELECT DISTINCT ON (f.tail_number) f.tail_number, a.airline_id
FROM (SELECT tail_number, carrier, count(*) AS n FROM staging.bts_flights
      WHERE tail_number IS NOT NULL GROUP BY 1, 2) f
JOIN core.airlines a ON a.iata_code = f.carrier
ORDER BY f.tail_number, f.n DESC, f.carrier
ON CONFLICT (registration) DO UPDATE SET airline_id = EXCLUDED.airline_id;

-- ------------------------------------------------------------ 7) flights (BTS rows are refreshed)
DELETE FROM core.flights WHERE data_source = 'BTS';     -- simulated flights are never touched

INSERT INTO core.flights (flight_id, flight_number, flight_date, airline_id, route_id, aircraft_id,
                          status_code, sched_dep_utc, sched_arr_utc, actual_dep_utc, actual_arr_utc,
                          sched_dep_local, sched_arr_local, dep_delay_min, arr_delay_min, is_delayed,
                          cancellation_reason_code, data_source, is_simulated)
SELECT f.flight_id, f.flight_number, f.flight_date, al.airline_id, r.route_id, ac.aircraft_id,
       CASE WHEN f.cancelled THEN 'CANCELLED' WHEN f.diverted THEN 'DIVERTED' ELSE 'ARRIVED' END,
       f.sched_dep_utc, f.sched_arr_utc,
       CASE WHEN f.cancelled THEN NULL ELSE f.actual_dep_utc END,
       CASE WHEN f.cancelled OR f.diverted THEN NULL ELSE f.actual_arr_utc END,
       f.sched_dep_local, f.sched_arr_local, f.dep_delay_min, f.arr_delay_min,
       NOT f.cancelled AND COALESCE(f.arr_delay_min, 0) >= 15,
       dr.reason_code,
       'BTS', false
FROM staging.bts_flights f
JOIN core.airlines al ON al.iata_code = f.carrier
JOIN core.routes r    ON r.origin_airport_id = f.origin_airport_id AND r.dest_airport_id = f.dest_airport_id
LEFT JOIN core.aircraft ac     ON ac.registration = f.tail_number
LEFT JOIN core.delay_reasons dr ON f.cancelled AND dr.bts_cancellation_code = f.cancellation_code;

-- ------------------------------------------------------------ 8) delay causes (one row per cause)
INSERT INTO core.flight_delays (flight_id, reason_code, delay_minutes)
SELECT f.flight_id, c.reason_code, c.minutes
FROM staging.bts_flights f
CROSS JOIN LATERAL (VALUES ('CARRIER', f.carrier_delay), ('WEATHER', f.weather_delay),
                           ('NAS', f.nas_delay), ('SECURITY', f.security_delay),
                           ('LATE_AIRCRAFT', f.late_aircraft_delay)) AS c(reason_code, minutes)
WHERE c.minutes > 0;
