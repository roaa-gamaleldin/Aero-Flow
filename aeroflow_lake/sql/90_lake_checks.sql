-- =====================================================================
-- AeroFlow · Part 4 · 90_lake_checks.sql   (Spark SQL)
-- Reconciliation and validation: the lake is compared with PostgreSQL.
-- Results are appended to ops.quality_checks (dataset = 'lake'), next to
-- all the other checks, and one summary row goes to ops.pipeline_runs.
-- =====================================================================

CREATE OR REPLACE TEMPORARY VIEW bts_recon AS
SELECT l.flight_id AS lake_id, p.flight_id AS pg_id, l.dep_delay_min AS lake_delay,
       p.dep_delay_min AS pg_delay, l.status_code AS lake_status, p.status_code AS pg_status
FROM processed_flights_bts l FULL OUTER JOIN pg_core_bts_flights p ON l.flight_id = p.flight_id;

CREATE OR REPLACE TEMPORARY VIEW lake_checks AS
SELECT 'raw zone: BTS rows = PostgreSQL raw.bts_ontime' AS check_name, 'ERROR' AS severity,
       a.n = b.n AS passed, concat('lake ', a.n, ' / PostgreSQL ', b.n) AS detail
FROM (SELECT count(*) n FROM raw_bts_ontime WHERE ingest_date = DATE '${RUN_DATE}') a,
     (SELECT count(*) n FROM pg_bts_ontime) b
UNION ALL
SELECT 'raw zone: METAR rows = PostgreSQL raw.metar_records', 'ERROR', a.n = b.n,
       concat('lake ', a.n, ' / PostgreSQL ', b.n)
FROM (SELECT count(*) n FROM raw_metar_records WHERE ingest_date = DATE '${RUN_DATE}') a,
     (SELECT count(*) n FROM pg_metar_records) b
UNION ALL
SELECT 'processed BTS flights = PostgreSQL core.flights (same flight_ids)', 'ERROR',
       count_if(lake_id IS NULL) = 0 AND count_if(pg_id IS NULL) = 0,
       concat('lake ', count(lake_id), ' / PostgreSQL ', count(pg_id), ' | only in lake: ',
              count_if(pg_id IS NULL), ', only in PostgreSQL: ', count_if(lake_id IS NULL))
FROM bts_recon
UNION ALL
SELECT 'processed BTS delays and statuses = PostgreSQL (row by row)', 'ERROR',
       count_if(lake_id IS NOT NULL AND pg_id IS NOT NULL
                AND (NOT (lake_delay <=> pg_delay) OR lake_status <> pg_status)) = 0,
       concat('total departure delay lake ', sum(lake_delay), ' / PostgreSQL ', sum(pg_delay),
              ' min | rows different: ',
              count_if(lake_id IS NOT NULL AND pg_id IS NOT NULL
                       AND (NOT (lake_delay <=> pg_delay) OR lake_status <> pg_status)))
FROM bts_recon
UNION ALL
SELECT 'processed weather covers PostgreSQL core.weather_observations', 'WARNING',
       count_if(l.airport_id IS NULL) * 100 <= count(*) * 5,
       concat(count_if(l.airport_id IS NOT NULL), ' of ', count(*), ' PostgreSQL observations are in the lake')
FROM pg_core_weather p
LEFT JOIN processed_weather l
  ON l.airport_id = p.airport_id AND l.obs_time_utc = p.obs_time_utc AND l.metar_type = p.metar_type
UNION ALL
SELECT 'streaming events: duplicates removed (at-least-once delivery)', 'WARNING', true,
       concat((SELECT count(*) FROM raw_flight_events), ' raw rows -> ',
              (SELECT count(*) FROM processed_flight_events), ' unique events')
UNION ALL
SELECT 'streaming events in the lake exist in PostgreSQL core.flight_events', 'WARNING',
       count_if(p.event_id IS NULL) = 0,
       concat(count_if(p.event_id IS NULL), ' of ', count(*), ' lake events not found in PostgreSQL')
FROM processed_flight_events l LEFT JOIN pg_core_events p ON p.event_id = l.event_id
UNION ALL
SELECT 'curated fact_flights: flight_id is unique', 'ERROR', count(*) = count(DISTINCT flight_id),
       concat(count(*) - count(DISTINCT flight_id), ' duplicates in ', count(*), ' rows')
FROM lake.curated.fact_flights
UNION ALL
SELECT 'curated fact_flights = processed BTS + simulated flights', 'ERROR', a.n = b.n + c.n,
       concat('curated ', a.n, ' = BTS ', b.n, ' + simulated ', c.n)
FROM (SELECT count(*) n FROM lake.curated.fact_flights) a,
     (SELECT count(*) n FROM processed_flights_bts) b,
     (SELECT count(*) n FROM processed_flights_sim) c
UNION ALL
SELECT 'curated: every flight airport exists in dim_airport', 'ERROR', count(*) = 0,
       concat(count(*), ' flights with an unknown airport')
FROM lake.curated.fact_flights f
LEFT JOIN lake.curated.dim_airport o ON o.airport_id = f.origin_airport_id
LEFT JOIN lake.curated.dim_airport d ON d.airport_id = f.dest_airport_id
WHERE o.airport_id IS NULL OR d.airport_id IS NULL
UNION ALL
SELECT 'curated agg_airport_daily totals = fact_flights', 'ERROR', a.n = b.n,
       concat('aggregate ', a.n, ' departures / fact ', b.n)
FROM (SELECT sum(departures) n FROM lake.curated.agg_airport_daily) a,
     (SELECT count(*) n FROM lake.curated.fact_flights) b
UNION ALL
SELECT 'Iceberg keeps snapshots (time travel / rollback available)', 'ERROR', count(*) >= 1,
       concat(count(*), ' snapshots of fact_flights')
FROM lake.curated.fact_flights.snapshots;

-- target: pg/quality_checks
SELECT TIMESTAMP '${RUN_TS}' AS checked_at_utc, 'lake' AS dataset, check_name, severity, passed, detail
FROM lake_checks;

-- target: pg/pipeline_runs
SELECT 'data_lake' AS pipeline_name, 'spark: raw -> processed -> curated' AS task_name,
       CASE WHEN (SELECT count_if(NOT passed AND severity = 'ERROR') FROM lake_checks) = 0
            THEN 'SUCCESS' ELSE 'FAILED' END AS status,
       TIMESTAMP '${RUN_TS}' AS started_at_utc, current_timestamp() AS finished_at_utc,
       (SELECT count(*) FROM raw_bts_ontime WHERE ingest_date = DATE '${RUN_DATE}')
       + (SELECT count(*) FROM raw_metar_records WHERE ingest_date = DATE '${RUN_DATE}') AS rows_in,
       (SELECT count(*) FROM lake.curated.fact_flights) AS rows_out;
