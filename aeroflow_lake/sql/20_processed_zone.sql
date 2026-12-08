-- =====================================================================
-- AeroFlow · Part 4 · 20_processed_zone.sql   (Spark SQL)
-- PROCESSED ZONE: cleaned, typed, de-duplicated Parquet.
-- Reads only the LATEST raw partition of each source.
-- The BTS and METAR rules are the same rules Part 1 applies in PostgreSQL,
-- re-implemented in Spark SQL - 90_lake_checks.sql proves both give the
-- exact same result (reconciliation).
-- =====================================================================

-- ---------------------------------------------------------------- airports (reference)
-- target: processed/airports
SELECT airport_id, iata_code, icao_code, airport_name, city,
       country_code, country_name, CAST(latitude AS DOUBLE) AS latitude,
       CAST(longitude AS DOUBLE) AS longitude, timezone, is_network, is_hub
FROM raw_airports
WHERE ingest_date = (SELECT max(ingest_date) FROM raw_airports);

-- ---------------------------------------------------------------- BTS historical flights
-- step 1: text -> types (same as staging.to_num / staging.hhmm_to_min in PostgreSQL)
CREATE OR REPLACE TEMPORARY VIEW bts_typed AS
SELECT CASE WHEN flight_date RLIKE '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN to_date(flight_date) END AS flight_date,
       NULLIF(upper(trim(reporting_airline)), '')                     AS carrier,
       NULLIF(trim(flight_number), '')                                AS flight_number,
       CASE WHEN upper(trim(tail_number)) RLIKE '^[A-Z0-9-]{2,10}$' THEN upper(trim(tail_number)) END AS tail_number,
       NULLIF(upper(trim(origin)), '')                                AS origin,
       NULLIF(upper(trim(dest)), '')                                  AS dest,
       lpad(trim(crs_dep_time), 4, '0')                               AS crs_dep_hhmm,
       CASE WHEN trim(crs_dep_time) RLIKE '^[0-9]{1,4}$'
             AND int(substr(lpad(trim(crs_dep_time), 4, '0'), 1, 2)) <= 24
             AND int(substr(lpad(trim(crs_dep_time), 4, '0'), 3, 2)) < 60
            THEN int(substr(lpad(trim(crs_dep_time), 4, '0'), 1, 2)) * 60
               + int(substr(lpad(trim(crs_dep_time), 4, '0'), 3, 2)) END AS dep_min,
       CASE WHEN trim(crs_arr_time) RLIKE '^[0-9]{1,4}$'
             AND int(substr(lpad(trim(crs_arr_time), 4, '0'), 1, 2)) <= 24
             AND int(substr(lpad(trim(crs_arr_time), 4, '0'), 3, 2)) < 60
            THEN int(substr(lpad(trim(crs_arr_time), 4, '0'), 1, 2)) * 60
               + int(substr(lpad(trim(crs_arr_time), 4, '0'), 3, 2)) END AS arr_min,
       CAST(round(CAST(CASE WHEN trim(dep_delay) RLIKE '^[-+]?[0-9]*\\.?[0-9]+$' THEN trim(dep_delay) END AS DECIMAL(12,2))) AS INT) AS dep_delay_min,
       CAST(round(CAST(CASE WHEN trim(arr_delay) RLIKE '^[-+]?[0-9]*\\.?[0-9]+$' THEN trim(arr_delay) END AS DECIMAL(12,2))) AS INT) AS arr_delay_min,
       COALESCE(CAST(CASE WHEN trim(cancelled) RLIKE '^[-+]?[0-9]*\\.?[0-9]+$' THEN trim(cancelled) END AS DECIMAL(12,2)), 0) = 1 AS cancelled,
       NULLIF(upper(trim(cancellation_code)), '')                     AS cancellation_code,
       COALESCE(CAST(CASE WHEN trim(diverted) RLIKE '^[-+]?[0-9]*\\.?[0-9]+$' THEN trim(diverted) END AS DECIMAL(12,2)), 0) = 1 AS diverted,
       CAST(round(CAST(CASE WHEN trim(crs_elapsed_time) RLIKE '^[-+]?[0-9]*\\.?[0-9]+$' THEN trim(crs_elapsed_time) END AS DECIMAL(12,2))) AS INT) AS crs_elapsed_min,
       CAST(CASE WHEN trim(distance) RLIKE '^[-+]?[0-9]*\\.?[0-9]+$' THEN trim(distance) END AS DOUBLE) AS distance_miles,
       source_file
FROM raw_bts_ontime
WHERE ingest_date = (SELECT max(ingest_date) FROM raw_bts_ontime);

-- step 2: keep flights between network airports, with valid essential fields
CREATE OR REPLACE TEMPORARY VIEW bts_valid AS
SELECT t.*, o.airport_id AS origin_airport_id, o.timezone AS origin_tz,
            d.airport_id AS dest_airport_id,   d.timezone AS dest_tz,
       to_timestamp(t.flight_date) + make_interval(0, 0, 0, 0, 0, t.dep_min, 0) AS sched_dep_local
FROM bts_typed t
JOIN processed_airports o ON o.is_network AND o.iata_code = t.origin
JOIN processed_airports d ON d.is_network AND d.iata_code = t.dest
WHERE t.flight_date IS NOT NULL AND t.carrier IS NOT NULL AND t.flight_number IS NOT NULL
  AND t.dep_min IS NOT NULL AND t.arr_min IS NOT NULL AND t.origin <> t.dest;

-- step 3: local time -> UTC, arrival = departure + block time, remove duplicates
CREATE OR REPLACE TEMPORARY VIEW bts_ranked AS
SELECT u.*, from_utc_timestamp(u.sched_arr_utc, u.dest_tz) AS sched_arr_local,
       row_number() OVER (PARTITION BY carrier, flight_number, sched_dep_utc
                          ORDER BY source_file DESC, origin, dest) AS rn
FROM (SELECT d.*,
             CASE WHEN d.crs_elapsed_min > 0
                  THEN d.sched_dep_utc + make_interval(0, 0, 0, 0, 0, d.crs_elapsed_min, 0)
                  ELSE to_utc_timestamp(to_timestamp(d.flight_date) + make_interval(0, 0, 0, 0, 0, d.arr_min, 0)
                       + CASE WHEN d.arr_min < d.dep_min - 180 THEN INTERVAL 1 DAY ELSE INTERVAL 0 DAY END, d.dest_tz)
             END AS sched_arr_utc
      FROM (SELECT v.*, to_utc_timestamp(v.sched_dep_local, v.origin_tz) AS sched_dep_utc FROM bts_valid v) d) u;

-- target: processed/flights_bts
SELECT regexp_replace(md5(concat('BTS|', r.carrier, '|', r.flight_number, '|', CAST(r.flight_date AS STRING),
                                 '|', r.origin, '|', r.dest, '|', r.crs_dep_hhmm)),
                      '^(.{8})(.{4})(.{4})(.{4})(.{12})$', '$1-$2-$3-$4-$5') AS flight_id,
       r.flight_number, r.flight_date, r.carrier AS airline_iata,
       r.origin AS origin_iata, r.dest AS dest_iata, r.origin_airport_id, r.dest_airport_id,
       r.tail_number, r.sched_dep_utc, r.sched_arr_utc, r.sched_dep_local, r.sched_arr_local,
       CASE WHEN r.cancelled THEN NULL ELSE r.sched_dep_utc + make_interval(0, 0, 0, 0, 0, r.dep_delay_min, 0) END AS actual_dep_utc,
       CASE WHEN r.cancelled OR r.diverted THEN NULL ELSE r.sched_arr_utc + make_interval(0, 0, 0, 0, 0, r.arr_delay_min, 0) END AS actual_arr_utc,
       r.dep_delay_min, r.arr_delay_min,
       CASE WHEN r.cancelled THEN 'CANCELLED' WHEN r.diverted THEN 'DIVERTED' ELSE 'ARRIVED' END AS status_code,
       r.cancelled, r.diverted, r.cancellation_code, ro.distance_km, 'BTS' AS data_source,
       al.airline_id, ro.route_id, CAST(NULL AS BIGINT) AS aircraft_id
FROM bts_ranked r
JOIN raw_airlines al ON al.ingest_date = (SELECT max(ingest_date) FROM raw_airlines) AND al.iata_code = r.carrier
JOIN raw_routes ro   ON ro.ingest_date = (SELECT max(ingest_date) FROM raw_routes)
                    AND ro.origin_airport_id = r.origin_airport_id AND ro.dest_airport_id = r.dest_airport_id
WHERE r.rn = 1;

-- ---------------------------------------------------------------- simulated flights (already typed)
-- target: processed/flights_sim
SELECT CAST(f.flight_id AS STRING) AS flight_id, f.flight_number, f.flight_date, al.iata_code AS airline_iata,
       o.iata_code AS origin_iata, d.iata_code AS dest_iata, ro.origin_airport_id, ro.dest_airport_id,
       CAST(NULL AS STRING) AS tail_number, f.sched_dep_utc, f.sched_arr_utc, f.sched_dep_local, f.sched_arr_local,
       f.actual_dep_utc, f.actual_arr_utc, f.dep_delay_min, f.arr_delay_min, f.status_code,
       f.status_code = 'CANCELLED' AS cancelled, f.status_code = 'DIVERTED' AS diverted,
       f.cancellation_reason_code AS cancellation_code, ro.distance_km, 'SIMULATOR' AS data_source,
       f.airline_id, f.route_id, CAST(f.aircraft_id AS BIGINT) AS aircraft_id
FROM raw_sim_flights f
JOIN raw_routes ro ON ro.ingest_date = f.ingest_date AND ro.route_id = f.route_id
JOIN processed_airports o ON o.airport_id = ro.origin_airport_id
JOIN processed_airports d ON d.airport_id = ro.dest_airport_id
LEFT JOIN raw_airlines al ON al.ingest_date = f.ingest_date AND al.airline_id = f.airline_id
WHERE f.ingest_date = (SELECT max(ingest_date) FROM raw_sim_flights);

-- ---------------------------------------------------------------- weather (METAR JSON -> columns)
CREATE OR REPLACE TEMPORARY VIEW metar_parsed AS
SELECT raw_id,
       upper(trim(get_json_object(payload, '$.icaoId')))                           AS icao_code,
       CASE WHEN get_json_object(payload, '$.obsTime') RLIKE '^[0-9]+$'
            THEN timestamp_seconds(CAST(get_json_object(payload, '$.obsTime') AS BIGINT)) END AS obs_time_utc,
       to_timestamp(get_json_object(payload, '$.receiptTime'))                    AS receipt_time_utc,
       COALESCE(NULLIF(upper(trim(get_json_object(payload, '$.metarType'))), ''), 'METAR') AS metar_type,
       CAST(get_json_object(payload, '$.temp') AS DOUBLE)                          AS temp_c,
       CAST(get_json_object(payload, '$.dewp') AS DOUBLE)                          AS dewpoint_c,
       CAST(round(CAST(get_json_object(payload, '$.wdir') AS DOUBLE)) AS INT)      AS wind_dir_deg,
       CAST(round(CAST(get_json_object(payload, '$.wspd') AS DOUBLE)) AS INT)      AS wind_speed_kt,
       CAST(round(CAST(get_json_object(payload, '$.wgst') AS DOUBLE)) AS INT)      AS wind_gust_kt,
       CAST(regexp_replace(get_json_object(payload, '$.visib'), '[+]$', '') AS DOUBLE)             AS visibility_sm,
       CAST(get_json_object(payload, '$.altim') AS DOUBLE)                         AS pressure_hpa,
       NULLIF(get_json_object(payload, '$.cover'), '')                             AS cloud_cover,
       CASE WHEN get_json_object(payload, '$.fltCat') IN ('VFR', 'MVFR', 'IFR', 'LIFR')
            THEN get_json_object(payload, '$.fltCat') END                          AS flight_category,
       NULLIF(get_json_object(payload, '$.rawOb'), '')                             AS raw_metar
FROM raw_metar_records
WHERE ingest_date = (SELECT max(ingest_date) FROM raw_metar_records);

-- target: processed/weather
SELECT airport_id, icao_code, obs_time_utc, metar_type, temp_c, dewpoint_c, wind_dir_deg,
       wind_speed_kt, wind_gust_kt, visibility_sm, pressure_hpa, cloud_cover, flight_category, raw_metar
FROM (SELECT a.airport_id, m.*,
             row_number() OVER (PARTITION BY a.airport_id, m.obs_time_utc, m.metar_type
                                ORDER BY m.receipt_time_utc DESC NULLS LAST, m.raw_id DESC) AS rn
      FROM metar_parsed m
      JOIN processed_airports a ON a.is_network AND a.icao_code = m.icao_code
      WHERE m.obs_time_utc IS NOT NULL AND m.raw_metar IS NOT NULL
        AND m.metar_type IN ('METAR', 'SPECI')
        AND (m.temp_c IS NULL OR m.temp_c BETWEEN -90 AND 60)
        AND (m.wind_speed_kt IS NULL OR m.wind_speed_kt BETWEEN 0 AND 250)
        AND (m.wind_dir_deg IS NULL OR m.wind_dir_deg BETWEEN 0 AND 360)) x
WHERE rn = 1;

-- ---------------------------------------------------------------- streaming events
-- Kafka delivery is at-least-once, so the same event can arrive twice:
-- keep one row per event_id (the first offset), drop rows that could not be parsed.
-- target: processed/flight_events partition: event_date
SELECT event_id, flight_id, sequence_no, event_type, event_time, event_date, source, flight,
       airline, origin, destination, status, dep_delay_min, is_simulated, kafka_partition, kafka_offset
FROM (SELECT e.*, row_number() OVER (PARTITION BY event_id ORDER BY kafka_partition, kafka_offset) AS rn
      FROM raw_flight_events e
      WHERE event_id IS NOT NULL AND flight_id IS NOT NULL AND event_time IS NOT NULL) x
WHERE rn = 1;
