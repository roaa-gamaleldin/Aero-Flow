-- =====================================================================
-- AeroFlow · Part 4 · 00_sources.sql   (Spark SQL)
-- Connect Spark to the operational PostgreSQL database with JDBC.
-- Every source table becomes a Spark view named pg_<table>.
-- Nothing is copied yet - the data is read when a later query uses it.
-- =====================================================================

-- Raw data exactly as Part 1 collected it
CREATE OR REPLACE TEMPORARY VIEW pg_bts_ontime USING jdbc OPTIONS (
  url '${PG_URL}', driver 'org.postgresql.Driver', user '${PG_USER}', password '${PG_PASSWORD}',
  dbtable 'raw.bts_ontime', fetchsize '20000');

CREATE OR REPLACE TEMPORARY VIEW pg_metar_records USING jdbc OPTIONS (
  url '${PG_URL}', driver 'org.postgresql.Driver', user '${PG_USER}', password '${PG_PASSWORD}',
  dbtable '(SELECT raw_id, fetched_at_utc, source_file, payload::text AS payload FROM raw.metar_records) m',
  fetchsize '20000');

-- Reference data (the airport network and airlines curated in Part 1)
CREATE OR REPLACE TEMPORARY VIEW pg_airports USING jdbc OPTIONS (
  url '${PG_URL}', driver 'org.postgresql.Driver', user '${PG_USER}', password '${PG_PASSWORD}',
  dbtable '(SELECT a.*, c.country_name FROM core.airports a LEFT JOIN core.countries c USING (country_code)) a');

CREATE OR REPLACE TEMPORARY VIEW pg_airlines USING jdbc OPTIONS (
  url '${PG_URL}', driver 'org.postgresql.Driver', user '${PG_USER}', password '${PG_PASSWORD}', dbtable 'core.airlines');

CREATE OR REPLACE TEMPORARY VIEW pg_routes USING jdbc OPTIONS (
  url '${PG_URL}', driver 'org.postgresql.Driver', user '${PG_USER}', password '${PG_PASSWORD}', dbtable 'core.routes');

-- Simulated operations (Part 2)
CREATE OR REPLACE TEMPORARY VIEW pg_sim_flights USING jdbc OPTIONS (
  url '${PG_URL}', driver 'org.postgresql.Driver', user '${PG_USER}', password '${PG_PASSWORD}',
  dbtable '(SELECT * FROM core.flights WHERE is_simulated) f', fetchsize '20000');

-- Used only by the reconciliation checks (90_lake_checks.sql)
CREATE OR REPLACE TEMPORARY VIEW pg_core_bts_flights USING jdbc OPTIONS (
  url '${PG_URL}', driver 'org.postgresql.Driver', user '${PG_USER}', password '${PG_PASSWORD}',
  dbtable "(SELECT flight_id::text AS flight_id, dep_delay_min, arr_delay_min, status_code FROM core.flights WHERE data_source = 'BTS') f",
  fetchsize '50000');

CREATE OR REPLACE TEMPORARY VIEW pg_core_weather USING jdbc OPTIONS (
  url '${PG_URL}', driver 'org.postgresql.Driver', user '${PG_USER}', password '${PG_PASSWORD}',
  dbtable '(SELECT airport_id, obs_time_utc, metar_type FROM core.weather_observations) w');

CREATE OR REPLACE TEMPORARY VIEW pg_core_events USING jdbc OPTIONS (
  url '${PG_URL}', driver 'org.postgresql.Driver', user '${PG_USER}', password '${PG_PASSWORD}',
  dbtable '(SELECT event_id::text AS event_id FROM core.flight_events) e', fetchsize '50000');

-- Where the check results are written back (same table as all other checks)
CREATE OR REPLACE TEMPORARY VIEW pg_quality_checks USING jdbc OPTIONS (
  url '${PG_URL}', driver 'org.postgresql.Driver', user '${PG_USER}', password '${PG_PASSWORD}', dbtable 'ops.quality_checks');

CREATE OR REPLACE TEMPORARY VIEW pg_pipeline_runs USING jdbc OPTIONS (
  url '${PG_URL}', driver 'org.postgresql.Driver', user '${PG_USER}', password '${PG_PASSWORD}', dbtable 'ops.pipeline_runs');

-- Streaming events written by Spark in Part 3 (already Parquet = the lake's landing zone)
CREATE OR REPLACE TEMPORARY VIEW stream_bronze_events USING parquet OPTIONS (path '${STREAM_BRONZE}');
