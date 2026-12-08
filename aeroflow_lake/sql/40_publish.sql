-- =====================================================================
-- AeroFlow · Part 4 · 40_publish.sql   (Spark SQL)
-- PUBLISH (serving layer): the curated Iceberg tables are copied into
-- PostgreSQL, schema "lakehouse", so Part 5 (dbt) and the dashboard can
-- read the Lakehouse output with normal SQL.
--   Lakehouse (Iceberg)  --Spark JDBC-->  PostgreSQL lakehouse.*  -->  dbt (Part 5)
-- The rows are replaced on every run (the tables themselves are kept).
-- =====================================================================

-- target: pg/lakehouse.fact_flights
SELECT flight_id, flight_number, flight_date, airline_id, airline_iata, route_id, aircraft_id,
       origin_iata, dest_iata, origin_airport_id, dest_airport_id,
       sched_dep_utc, sched_arr_utc, actual_dep_utc, actual_arr_utc,
       dep_delay_min, arr_delay_min, status_code, cancellation_code,
       is_cancelled, is_diverted, is_delayed_15, distance_km, data_source,
       origin_flight_category, origin_temp_c, origin_wind_kt, origin_visibility_sm,
       updated_at AS lake_updated_at
FROM lake.curated.fact_flights;

-- target: pg/lakehouse.dim_airport
SELECT airport_id, iata_code, icao_code, airport_name, city, country_code, country_name,
       latitude, longitude, timezone, is_hub, updated_at AS lake_updated_at
FROM lake.curated.dim_airport;

-- target: pg/lakehouse.fact_flight_events
SELECT event_id, flight_id, sequence_no, event_type, event_time, source, origin, destination,
       status, dep_delay_min, is_simulated, loaded_at
FROM lake.curated.fact_flight_events;

-- target: pg/lakehouse.agg_airport_daily
SELECT * FROM lake.curated.agg_airport_daily;
