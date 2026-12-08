-- AeroFlow · Part 3 · demo queries (run block by block in pgAdmin)

-- 1) The outbox: events waiting to go to Kafka (usually 0 when the bridge is running)
SELECT * FROM stream.v_lag;

-- 2) What a Kafka message contains (the latest event, as JSON)
SELECT jsonb_pretty(to_jsonb(e)) FROM core.flight_events e ORDER BY ingested_at_utc DESC LIMIT 1;

-- 3) Busiest/most delayed airports in the latest 15-minute windows (computed by Spark)
SELECT window_start, airport_iata, departures, delayed, avg_delay_min, cancellations
FROM stream.airport_delay_15m ORDER BY window_start DESC, delayed DESC LIMIT 20;

-- 4) Events per minute by type (computed by Spark)
SELECT window_start, event_type, events FROM stream.event_counts_1m
ORDER BY window_start DESC, events DESC LIMIT 20;

-- 5) Alerts that travelled DB -> Kafka -> DB
SELECT alert_id, severity, alert_type, message, created_at_utc, received_at_utc,
       received_at_utc - created_at_utc AS end_to_end_latency
FROM stream.live_alerts ORDER BY alert_id DESC LIMIT 20;

-- 6) Proof: Spark = PostgreSQL (latest streaming checks)
SELECT check_name, passed, detail FROM ops.quality_checks
WHERE dataset = 'streaming' AND checked_at_utc = (SELECT max(checked_at_utc) FROM ops.quality_checks WHERE dataset='streaming');

-- 7) Observability: one row per minute from the bridge
SELECT started_at_utc, rows_in AS sent_to_kafka, rows_out AS spark_results_written, latency_ms
FROM ops.pipeline_runs WHERE pipeline_name = 'streaming' ORDER BY started_at_utc DESC LIMIT 10;

-- 8) Live demo: make a storm, then rerun query 3 and 5 after ~30 seconds
-- SELECT sim.storm('CAI');
