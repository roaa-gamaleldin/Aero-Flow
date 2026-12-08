-- =====================================================================
-- AeroFlow · Part 3 · 70_stream_tables.sql
-- Real-time streaming: PostgreSQL -> Kafka -> Spark -> PostgreSQL / Parquet
--
-- TRANSACTIONAL OUTBOX: a trigger copies every new flight event and alert id
-- into stream.outbox IN THE SAME TRANSACTION. The producer sends what is in
-- the outbox to Kafka and only then deletes it. Result:
--   * no event is ever lost (even if Kafka or the producer is down - it waits)
--   * no event is skipped because of transaction timing
--   * at-least-once delivery -> consumers remove duplicates by event_id
-- Needs Parts 1 and 2 in the same database.
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS stream;

CREATE TABLE IF NOT EXISTS stream.outbox (
    outbox_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    topic       text NOT NULL CHECK (topic IN ('flight-events', 'alerts')),
    event_id    uuid,                              -- for topic flight-events
    alert_id    bigint,                            -- for topic alerts
    created_at  timestamptz NOT NULL DEFAULT now(),
    CHECK ((topic = 'flight-events') = (event_id IS NOT NULL)),
    CHECK ((topic = 'alerts') = (alert_id IS NOT NULL))
);
-- remembers one-time actions (e.g. the first full load of older events)
CREATE TABLE IF NOT EXISTS stream.state (key text PRIMARY KEY, value text NOT NULL, set_at timestamptz NOT NULL DEFAULT now());
CREATE INDEX IF NOT EXISTS ix_outbox_topic ON stream.outbox (topic, outbox_id);

CREATE OR REPLACE FUNCTION stream.trg_outbox_event() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO stream.outbox (topic, event_id) VALUES ('flight-events', NEW.event_id);
    RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS outbox_event ON core.flight_events;
CREATE TRIGGER outbox_event AFTER INSERT ON core.flight_events
    FOR EACH ROW EXECUTE FUNCTION stream.trg_outbox_event();

CREATE OR REPLACE FUNCTION stream.trg_outbox_alert() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO stream.outbox (topic, alert_id) VALUES ('alerts', NEW.alert_id);
    RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS outbox_alert ON core.alerts;
CREATE TRIGGER outbox_alert AFTER INSERT ON core.alerts
    FOR EACH ROW EXECUTE FUNCTION stream.trg_outbox_alert();

-- Messages are built in SQL (the producer only ships them).
-- One JSON per event, with the flight context the stream needs (airport, airline, delay).
CREATE OR REPLACE VIEW stream.v_event_messages AS
SELECT o.outbox_id, o.topic,
       e.flight_id::text AS message_key,                 -- same flight -> same partition -> in order
       json_build_object(
           'event_id', e.event_id, 'flight_id', e.flight_id, 'sequence_no', e.sequence_no,
           'event_type', e.event_type, 'event_time_utc', e.event_time_utc,
           'ingested_at_utc', e.ingested_at_utc, 'source', e.source,
           'flight', al.iata_code || f.flight_number, 'airline', al.iata_code,
           'origin', ao.iata_code, 'destination', ad.iata_code,
           'status', COALESCE(e.new_value ->> 'status_code', f.status_code),
           'dep_delay_min', COALESCE((e.new_value ->> 'dep_delay_min')::int, f.dep_delay_min),
           'is_simulated', f.is_simulated,
           'old_value', e.old_value, 'new_value', e.new_value)::text AS message
FROM stream.outbox o
JOIN core.flight_events e ON e.event_id = o.event_id
JOIN core.flights f ON f.flight_id = e.flight_id
JOIN core.airlines al ON al.airline_id = f.airline_id
JOIN core.routes r ON r.route_id = f.route_id
JOIN core.airports ao ON ao.airport_id = r.origin_airport_id
JOIN core.airports ad ON ad.airport_id = r.dest_airport_id
WHERE o.topic = 'flight-events';

CREATE OR REPLACE VIEW stream.v_alert_messages AS
SELECT o.outbox_id, o.topic, COALESCE(a.airport_id, a.flight_id::text, a.alert_type) AS message_key,
       json_build_object('alert_id', a.alert_id, 'alert_type', a.alert_type, 'severity', a.severity,
                         'message', a.message, 'airport_id', a.airport_id, 'flight_id', a.flight_id,
                         'details', a.details, 'created_at_utc', a.created_at_utc)::text AS message
FROM stream.outbox o JOIN core.alerts a ON a.alert_id = o.alert_id
WHERE o.topic = 'alerts';

-- ---------------------------------------------------------------- results written back by the sink
-- Per departure airport, per 15-minute window (event time): departures, delays, cancellations
CREATE TABLE IF NOT EXISTS stream.airport_delay_15m (
    window_start   timestamptz NOT NULL,
    window_end     timestamptz NOT NULL,
    airport_iata   char(3) NOT NULL,
    departures     integer NOT NULL,
    delayed        integer NOT NULL,
    avg_delay_min  numeric(7,1),
    cancellations  integer NOT NULL,
    updated_at_utc timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (window_start, airport_iata),
    CHECK (delayed <= departures)
);
-- Events per type per minute (event time)
CREATE TABLE IF NOT EXISTS stream.event_counts_1m (
    window_start   timestamptz NOT NULL,
    event_type     text NOT NULL,
    events         integer NOT NULL CHECK (events >= 0),
    updated_at_utc timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (window_start, event_type)
);
-- Latest alerts as they arrived through Kafka (live feed for the dashboard)
CREATE TABLE IF NOT EXISTS stream.live_alerts (
    alert_id        bigint PRIMARY KEY,
    alert_type      text NOT NULL,
    severity        text NOT NULL,
    message         text NOT NULL,
    created_at_utc  timestamptz NOT NULL,
    received_at_utc timestamptz NOT NULL DEFAULT now()
);

-- How far behind is the stream?  (observability)
CREATE OR REPLACE VIEW stream.v_lag AS
SELECT topic, count(*) AS waiting_in_outbox,
       min(created_at) AS oldest_waiting,
       round(extract(epoch FROM now() - min(created_at)))::int AS oldest_age_seconds
FROM stream.outbox GROUP BY topic;

-- One-time: put events/alerts that existed BEFORE streaming was set up into the outbox,
-- so Kafka and Spark also receive the history. Runs only once (remembered in stream.state).
CREATE OR REPLACE FUNCTION stream.load_history() RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_e bigint := 0; v_a bigint := 0;
BEGIN
    IF EXISTS (SELECT 1 FROM stream.state WHERE key = 'history_loaded') THEN
        RETURN jsonb_build_object('history_loaded', 'already done');
    END IF;
    INSERT INTO stream.outbox (topic, event_id)
    SELECT 'flight-events', event_id FROM core.flight_events
    WHERE NOT EXISTS (SELECT 1 FROM stream.outbox o WHERE o.event_id = core.flight_events.event_id)
    ORDER BY ingested_at_utc, event_time_utc, sequence_no;
    GET DIAGNOSTICS v_e = ROW_COUNT;
    INSERT INTO stream.outbox (topic, alert_id)
    SELECT 'alerts', alert_id FROM core.alerts
    WHERE NOT EXISTS (SELECT 1 FROM stream.outbox o WHERE o.alert_id = core.alerts.alert_id)
    ORDER BY alert_id;
    GET DIAGNOSTICS v_a = ROW_COUNT;
    INSERT INTO stream.state (key, value) VALUES ('history_loaded', now()::text);
    RETURN jsonb_build_object('events_queued', v_e, 'alerts_queued', v_a);
END $$;

-- Outbox rows whose event/alert was deleted (e.g. simulation reset) can never be sent
CREATE OR REPLACE FUNCTION stream.clean_orphans() RETURNS integer LANGUAGE sql AS $$
    WITH d AS (
        DELETE FROM stream.outbox o
        WHERE (o.topic = 'flight-events' AND NOT EXISTS (SELECT 1 FROM core.flight_events e WHERE e.event_id = o.event_id))
           OR (o.topic = 'alerts' AND NOT EXISTS (SELECT 1 FROM core.alerts a WHERE a.alert_id = o.alert_id))
        RETURNING 1)
    SELECT count(*)::int FROM d
$$;
