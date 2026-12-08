-- =====================================================================
-- AeroFlow · Part 4 · 30_curated_iceberg.sql   (Spark SQL)
-- CURATED ZONE (Lakehouse): Apache Iceberg tables in catalog "lake",
-- namespace "curated". Iceberg adds to plain Parquet:
--   * ACID writes (a failed job never leaves half-written data),
--   * MERGE INTO (upsert: re-running does not duplicate rows),
--   * snapshots = time travel + rollback (recovery),
--   * schema evolution and hidden partitioning.
-- =====================================================================

CREATE NAMESPACE IF NOT EXISTS lake.curated;

-- ---------------------------------------------------------------- dim_airport
CREATE TABLE IF NOT EXISTS lake.curated.dim_airport (
    airport_id STRING, iata_code STRING, icao_code STRING, airport_name STRING, city STRING,
    country_code STRING, country_name STRING, latitude DOUBLE, longitude DOUBLE,
    timezone STRING, is_hub BOOLEAN, updated_at TIMESTAMP
) USING iceberg;

MERGE INTO lake.curated.dim_airport t
USING (SELECT airport_id, iata_code, icao_code, airport_name, city, country_code, country_name,
              latitude, longitude, timezone, is_hub
       FROM processed_airports WHERE is_network) s
ON t.airport_id = s.airport_id
WHEN MATCHED AND (t.airport_name <> s.airport_name OR t.timezone <> s.timezone OR t.is_hub <> s.is_hub)
     THEN UPDATE SET airport_name = s.airport_name, timezone = s.timezone, is_hub = s.is_hub,
                     updated_at = TIMESTAMP '${RUN_TS}'
WHEN NOT MATCHED THEN INSERT (airport_id, iata_code, icao_code, airport_name, city, country_code,
     country_name, latitude, longitude, timezone, is_hub, updated_at)
     VALUES (s.airport_id, s.iata_code, s.icao_code, s.airport_name, s.city, s.country_code,
             s.country_name, s.latitude, s.longitude, s.timezone, s.is_hub, TIMESTAMP '${RUN_TS}');

-- ---------------------------------------------------------------- fact_flights
-- Historical (BTS) + simulated flights in ONE table, enriched with the weather
-- at the origin airport in the hour before departure (integration of 3 sources).
CREATE TABLE IF NOT EXISTS lake.curated.fact_flights (
    flight_id STRING, flight_number STRING, flight_date DATE, airline_iata STRING,
    origin_iata STRING, dest_iata STRING, origin_airport_id STRING, dest_airport_id STRING,
    sched_dep_utc TIMESTAMP, sched_arr_utc TIMESTAMP, actual_dep_utc TIMESTAMP, actual_arr_utc TIMESTAMP,
    dep_delay_min INT, arr_delay_min INT, status_code STRING, is_cancelled BOOLEAN, is_diverted BOOLEAN,
    is_delayed_15 BOOLEAN, distance_km DOUBLE, data_source STRING,
    origin_flight_category STRING, origin_temp_c DOUBLE, origin_wind_kt INT, origin_visibility_sm DOUBLE,
    updated_at TIMESTAMP, airline_id BIGINT, route_id BIGINT, aircraft_id BIGINT, cancellation_code STRING
) USING iceberg
PARTITIONED BY (data_source, months(sched_dep_utc))
TBLPROPERTIES ('format-version' = '2', 'write.parquet.compression-codec' = 'snappy',
               'write.merge.mode' = 'merge-on-read', 'write.update.mode' = 'merge-on-read',
               'write.delete.mode' = 'merge-on-read');

CREATE OR REPLACE TEMPORARY VIEW flights_all AS
SELECT * FROM processed_flights_bts
UNION ALL
SELECT * FROM processed_flights_sim;

CREATE OR REPLACE TEMPORARY VIEW flights_enriched AS
SELECT f.*, w.flight_category AS origin_flight_category, w.temp_c AS origin_temp_c,
       w.wind_speed_kt AS origin_wind_kt, w.visibility_sm AS origin_visibility_sm
FROM flights_all f
LEFT JOIN (SELECT f2.flight_id, w.flight_category, w.temp_c, w.wind_speed_kt, w.visibility_sm,
                  row_number() OVER (PARTITION BY f2.flight_id ORDER BY w.obs_time_utc DESC) AS rn
           FROM flights_all f2
           JOIN processed_weather w
             ON w.airport_id = f2.origin_airport_id
            AND w.obs_time_utc BETWEEN f2.sched_dep_utc - INTERVAL 1 HOUR AND f2.sched_dep_utc) w
  ON w.flight_id = f.flight_id AND w.rn = 1;

MERGE INTO lake.curated.fact_flights t
USING flights_enriched s
ON t.flight_id = s.flight_id
WHEN MATCHED AND (t.status_code <> s.status_code
              OR coalesce(t.dep_delay_min, -99999) <> coalesce(s.dep_delay_min, -99999)
              OR coalesce(t.actual_arr_utc, TIMESTAMP '1900-01-01') <> coalesce(s.actual_arr_utc, TIMESTAMP '1900-01-01')
              OR coalesce(t.origin_flight_category, '') <> coalesce(s.origin_flight_category, ''))
     THEN UPDATE SET status_code = s.status_code, actual_dep_utc = s.actual_dep_utc,
                     actual_arr_utc = s.actual_arr_utc, dep_delay_min = s.dep_delay_min,
                     arr_delay_min = s.arr_delay_min, is_cancelled = s.cancelled, is_diverted = s.diverted,
                     is_delayed_15 = (NOT s.cancelled AND coalesce(s.arr_delay_min, 0) >= 15),
                     origin_flight_category = s.origin_flight_category, origin_temp_c = s.origin_temp_c,
                     origin_wind_kt = s.origin_wind_kt, origin_visibility_sm = s.origin_visibility_sm,
                     aircraft_id = s.aircraft_id, cancellation_code = s.cancellation_code,
                     updated_at = TIMESTAMP '${RUN_TS}'
WHEN NOT MATCHED THEN INSERT (flight_id, flight_number, flight_date, airline_iata, origin_iata, dest_iata,
     origin_airport_id, dest_airport_id, sched_dep_utc, sched_arr_utc, actual_dep_utc, actual_arr_utc,
     dep_delay_min, arr_delay_min, status_code, is_cancelled, is_diverted, is_delayed_15, distance_km,
     data_source, origin_flight_category, origin_temp_c, origin_wind_kt, origin_visibility_sm, updated_at,
     airline_id, route_id, aircraft_id, cancellation_code)
     VALUES (s.flight_id, s.flight_number, s.flight_date, s.airline_iata, s.origin_iata, s.dest_iata,
             s.origin_airport_id, s.dest_airport_id, s.sched_dep_utc, s.sched_arr_utc, s.actual_dep_utc,
             s.actual_arr_utc, s.dep_delay_min, s.arr_delay_min, s.status_code, s.cancelled, s.diverted,
             (NOT s.cancelled AND coalesce(s.arr_delay_min, 0) >= 15), s.distance_km, s.data_source,
             s.origin_flight_category, s.origin_temp_c, s.origin_wind_kt, s.origin_visibility_sm,
             TIMESTAMP '${RUN_TS}', s.airline_id, s.route_id, s.aircraft_id, s.cancellation_code);

-- ---------------------------------------------------------------- fact_flight_events
CREATE TABLE IF NOT EXISTS lake.curated.fact_flight_events (
    event_id STRING, flight_id STRING, sequence_no INT, event_type STRING, event_time TIMESTAMP,
    source STRING, origin STRING, destination STRING, status STRING, dep_delay_min INT,
    is_simulated BOOLEAN, loaded_at TIMESTAMP
) USING iceberg
PARTITIONED BY (days(event_time))
TBLPROPERTIES ('format-version' = '2', 'write.parquet.compression-codec' = 'snappy',
               'write.merge.mode' = 'merge-on-read', 'write.update.mode' = 'merge-on-read',
               'write.delete.mode' = 'merge-on-read');

MERGE INTO lake.curated.fact_flight_events t
USING processed_flight_events s
ON t.event_id = s.event_id
WHEN NOT MATCHED THEN INSERT (event_id, flight_id, sequence_no, event_type, event_time, source, origin,
     destination, status, dep_delay_min, is_simulated, loaded_at)
     VALUES (s.event_id, s.flight_id, s.sequence_no, s.event_type, s.event_time, s.source, s.origin,
             s.destination, s.status, s.dep_delay_min, s.is_simulated, TIMESTAMP '${RUN_TS}');

-- ---------------------------------------------------------------- agg_airport_daily
-- Ready-made KPIs per airport per day (rebuilt fully every run).
CREATE TABLE IF NOT EXISTS lake.curated.agg_airport_daily (
    flight_date DATE, airport_iata STRING, data_source STRING, departures BIGINT, cancelled BIGINT,
    diverted BIGINT, delayed_15 BIGINT, avg_dep_delay_min DOUBLE, on_time_pct DOUBLE,
    cancel_pct DOUBLE, bad_weather_departures BIGINT
) USING iceberg
PARTITIONED BY (data_source)
TBLPROPERTIES ('format-version' = '2', 'write.parquet.compression-codec' = 'snappy',
               'write.merge.mode' = 'merge-on-read', 'write.update.mode' = 'merge-on-read',
               'write.delete.mode' = 'merge-on-read');

INSERT OVERWRITE lake.curated.agg_airport_daily
SELECT flight_date, origin_iata, data_source,
       count(*), count_if(is_cancelled), count_if(is_diverted), count_if(is_delayed_15),
       round(avg(dep_delay_min), 2),
       round(100.0 * count_if(NOT is_cancelled AND NOT is_delayed_15) / count(*), 2),
       round(100.0 * count_if(is_cancelled) / count(*), 2),
       count_if(origin_flight_category IN ('IFR', 'LIFR'))
FROM lake.curated.fact_flights
GROUP BY flight_date, origin_iata, data_source;
