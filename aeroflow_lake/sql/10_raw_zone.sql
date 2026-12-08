-- =====================================================================
-- AeroFlow · Part 4 · 10_raw_zone.sql   (Spark SQL)
-- RAW ZONE: an exact copy of every source, saved as Parquet.
-- * No cleaning here - values stay as they came (BTS and METAR stay text/JSON).
-- * Each load is a new partition  ingest_date=YYYY-MM-DD, so history is kept
--   and a day can be re-processed later. Re-running on the same day replaces
--   only that day's partition (no duplicates).
-- =====================================================================

-- target: raw/bts_ontime partition: ingest_date
SELECT *, DATE '${RUN_DATE}' AS ingest_date FROM pg_bts_ontime;

-- target: raw/metar_records partition: ingest_date
SELECT *, DATE '${RUN_DATE}' AS ingest_date FROM pg_metar_records;

-- target: raw/airports partition: ingest_date
SELECT *, DATE '${RUN_DATE}' AS ingest_date FROM pg_airports;

-- target: raw/airlines partition: ingest_date
SELECT *, DATE '${RUN_DATE}' AS ingest_date FROM pg_airlines;

-- target: raw/routes partition: ingest_date
SELECT *, DATE '${RUN_DATE}' AS ingest_date FROM pg_routes;

-- target: raw/sim_flights partition: ingest_date
SELECT *, DATE '${RUN_DATE}' AS ingest_date FROM pg_sim_flights;

-- Streaming events: Part 3 already wrote them as Parquet (bronze).
-- They are copied into the lake as-is, partitioned by the day the event happened.
-- target: raw/flight_events partition: event_date
SELECT * FROM stream_bronze_events;
