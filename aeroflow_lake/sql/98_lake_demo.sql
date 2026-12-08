-- =====================================================================
-- AeroFlow · Part 4 · 98_lake_demo.sql   (Spark SQL - results are printed)
--   docker compose run --rm lake 98_lake_demo.sql
-- =====================================================================

-- 1) The three zones and their size
SELECT 'raw' AS zone, 'bts_ontime' AS dataset, count(*) AS row_count FROM raw_bts_ontime
UNION ALL SELECT 'raw', 'metar_records', count(*) FROM raw_metar_records
UNION ALL SELECT 'raw', 'flight_events', count(*) FROM raw_flight_events
UNION ALL SELECT 'processed', 'flights_bts', count(*) FROM processed_flights_bts
UNION ALL SELECT 'processed', 'flights_sim', count(*) FROM processed_flights_sim
UNION ALL SELECT 'processed', 'weather', count(*) FROM processed_weather
UNION ALL SELECT 'processed', 'flight_events', count(*) FROM processed_flight_events
UNION ALL SELECT 'curated (iceberg)', 'fact_flights', count(*) FROM lake.curated.fact_flights
UNION ALL SELECT 'curated (iceberg)', 'fact_flight_events', count(*) FROM lake.curated.fact_flight_events
UNION ALL SELECT 'curated (iceberg)', 'dim_airport', count(*) FROM lake.curated.dim_airport
UNION ALL SELECT 'curated (iceberg)', 'agg_airport_daily', count(*) FROM lake.curated.agg_airport_daily;

-- 2) Integration: historical + simulated flights in one table, with weather
SELECT data_source, count(*) AS flights, count(origin_flight_category) AS with_weather,
       round(avg(dep_delay_min), 1) AS avg_dep_delay, round(100 * avg(int(is_cancelled)), 2) AS cancel_pct
FROM lake.curated.fact_flights GROUP BY data_source;

-- 3) Does bad weather (IFR / LIFR) delay departures?
SELECT coalesce(origin_flight_category, 'unknown') AS weather, count(*) AS flights,
       round(avg(dep_delay_min), 1) AS avg_dep_delay_min,
       round(100 * avg(int(is_delayed_15)), 1) AS delayed_pct
FROM lake.curated.fact_flights WHERE data_source = 'SIMULATOR'
GROUP BY 1 ORDER BY 1;

-- 4) Top 10 airports by departures (historical BTS)
SELECT airport_iata, sum(departures) AS departures, round(avg(on_time_pct), 1) AS on_time_pct,
       round(avg(cancel_pct), 2) AS cancel_pct
FROM lake.curated.agg_airport_daily WHERE data_source = 'BTS'
GROUP BY airport_iata ORDER BY departures DESC LIMIT 10;

-- 5) Iceberg history: every write is a snapshot
SELECT made_current_at, snapshot_id, is_current_ancestor FROM lake.curated.fact_flights.history ORDER BY made_current_at;

SELECT committed_at, snapshot_id, operation,
       summary['added-records'] AS added, summary['deleted-records'] AS deleted,
       summary['total-records'] AS total
FROM lake.curated.fact_flights.snapshots ORDER BY committed_at;

-- 6) Physical layout: Iceberg hidden partitioning (data_source + month)
SELECT partition, record_count, file_count FROM lake.curated.fact_flights.partitions ORDER BY record_count DESC LIMIT 10;

-- 7) RECOVERY demo: count, then simulate a bad job that deletes data ...
SELECT 'before' AS moment, count(*) AS atl_flights FROM lake.curated.fact_flights WHERE origin_iata = 'ATL';

DELETE FROM lake.curated.fact_flights WHERE origin_iata = 'ATL';

SELECT 'after the bad delete' AS moment, count(*) AS atl_flights FROM lake.curated.fact_flights WHERE origin_iata = 'ATL';

-- ... read the table as it was BEFORE the delete (time travel to the moment this demo started) ...
SELECT 'time travel (before the delete)' AS moment, count(*) AS atl_flights
FROM lake.curated.fact_flights TIMESTAMP AS OF '${RUN_TS}'
WHERE origin_iata = 'ATL';

-- ... and restore the table: roll back to the last snapshot before the delete
CALL lake.system.rollback_to_timestamp('curated.fact_flights', TIMESTAMP '${RUN_TS}');

SELECT 'after rollback' AS moment, count(*) AS atl_flights FROM lake.curated.fact_flights WHERE origin_iata = 'ATL';
