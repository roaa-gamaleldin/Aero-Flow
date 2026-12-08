-- =====================================================================
-- AeroFlow · Part 3 · 79_stream_quality_checks.sql
-- End-to-end checks: what Spark computed from Kafka must equal what is in
-- PostgreSQL. Only "closed" windows are compared (older than Spark's
-- 2-hour watermark), and only events that already left the outbox.
-- Results -> ops.quality_checks with dataset = 'streaming'.
-- =====================================================================
WITH run AS (SELECT now() AS ts),
closed AS (    -- minutes Spark has certainly finished
    SELECT min(window_start) AS first_min,
           max(window_start) - interval '2 hours' AS last_min
    FROM stream.event_counts_1m
),
db_counts AS (
    SELECT date_trunc('minute', e.event_time_utc) AS window_start, e.event_type, count(*) AS events
    FROM core.flight_events e, closed c
    WHERE e.event_time_utc >= c.first_min AND e.event_time_utc < c.last_min
      AND NOT EXISTS (SELECT 1 FROM stream.outbox o WHERE o.event_id = e.event_id)
    GROUP BY 1, 2
),
stream_counts AS (
    SELECT s.window_start, s.event_type, s.events
    FROM stream.event_counts_1m s, closed c
    WHERE s.window_start >= c.first_min AND s.window_start < c.last_min
),
cmp AS (
    SELECT COALESCE(d.window_start, s.window_start) AS w, COALESCE(d.event_type, s.event_type) AS t,
           COALESCE(d.events, 0) AS db_n, COALESCE(s.events, 0) AS stream_n
    FROM db_counts d FULL JOIN stream_counts s USING (window_start, event_type)
),
dep_db AS (
    SELECT to_timestamp(floor(extract(epoch FROM e.event_time_utc) / 900) * 900) AS window_start,
           ao.iata_code AS airport_iata, count(*) AS departures
    FROM core.flight_events e
    JOIN core.flights f USING (flight_id) JOIN core.routes r USING (route_id)
    JOIN core.airports ao ON ao.airport_id = r.origin_airport_id, closed c
    WHERE e.event_type = 'STATUS_CHANGED' AND e.new_value ->> 'status_code' = 'DEPARTED'
      AND e.event_time_utc >= c.first_min AND e.event_time_utc < c.last_min
      AND NOT EXISTS (SELECT 1 FROM stream.outbox o WHERE o.event_id = e.event_id)
    GROUP BY 1, 2
),
dep_cmp AS (
    SELECT COALESCE(d.departures, 0) AS db_n, COALESCE(s.departures, 0) AS stream_n
    FROM dep_db d
    FULL JOIN (SELECT a.* FROM stream.airport_delay_15m a, closed c
               WHERE a.window_start >= c.first_min AND a.window_start < c.last_min - interval '15 minutes'
                 AND a.departures > 0) s USING (window_start, airport_iata)
    WHERE COALESCE(d.window_start, s.window_start) < (SELECT last_min FROM closed) - interval '15 minutes'
)
INSERT INTO ops.quality_checks (checked_at_utc, dataset, check_name, severity, passed, detail)
SELECT run.ts, 'streaming', c.* FROM run, (

SELECT 'stream has produced results', 'ERROR',
       (SELECT count(*) FROM stream.event_counts_1m) > 0,
       (SELECT count(*) FROM stream.event_counts_1m)::text || ' minute windows, '
       || (SELECT count(*) FROM stream.airport_delay_15m) || ' airport windows'
UNION ALL
SELECT 'outbox is not stuck (oldest waiting < 5 min)', 'WARNING',
       COALESCE((SELECT max(oldest_age_seconds) FROM stream.v_lag), 0) < 300,
       COALESCE((SELECT sum(waiting_in_outbox) FROM stream.v_lag), 0)::text || ' waiting, oldest '
       || COALESCE((SELECT max(oldest_age_seconds) FROM stream.v_lag), 0) || ' s'
UNION ALL
SELECT 'events per minute: Spark = PostgreSQL (closed windows)', 'ERROR',
       (SELECT count(*) FROM cmp) = 0
       OR (SELECT avg((db_n = stream_n)::int) FROM cmp) >= 0.99,
       (SELECT count(*) FILTER (WHERE db_n = stream_n) || ' of ' || count(*) || ' (minute, type) windows equal; '
               || 'events PostgreSQL ' || sum(db_n) || ' vs Spark ' || sum(stream_n) FROM cmp)
UNION ALL
SELECT 'departures per airport per 15 min: Spark = PostgreSQL', 'ERROR',
       (SELECT count(*) FROM dep_cmp) = 0 OR (SELECT avg((db_n = stream_n)::int) FROM dep_cmp) >= 0.99,
       (SELECT count(*) FILTER (WHERE db_n = stream_n) || ' of ' || count(*) || ' windows equal; departures '
               || sum(db_n) || ' vs ' || sum(stream_n) FROM dep_cmp)
UNION ALL
SELECT 'delayed departures never exceed departures', 'ERROR',
       count(*) = 0, count(*)::text || ' rows'
FROM stream.airport_delay_15m WHERE delayed > departures
UNION ALL
SELECT 'every alert sent through Kafka arrived in live_alerts', 'WARNING',
       count(*) = 0, count(*)::text || ' missing'
FROM core.alerts a
WHERE a.created_at_utc < now() - interval '1 minute'
  AND NOT EXISTS (SELECT 1 FROM stream.outbox o WHERE o.alert_id = a.alert_id)
  AND NOT EXISTS (SELECT 1 FROM stream.live_alerts l WHERE l.alert_id = a.alert_id)
) AS c(check_name, severity, passed, detail);
