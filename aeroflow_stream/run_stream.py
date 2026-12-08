"""
AeroFlow - Part 3: the bridge between PostgreSQL and Kafka (runs on your computer).

    python run_stream.py setup    create the stream tables + outbox, queue older events once
    python run_stream.py          run producer + sink forever (Ctrl+C to stop)
    python run_stream.py status   what is waiting, what arrived, topic sizes
    python run_stream.py check    streaming quality checks

PRODUCER : stream.outbox (filled by triggers)  ->  Kafka topics flight-events / alerts
SINK     : Kafka topics written by Spark (+ alerts)  ->  stream.* tables in PostgreSQL
Python only moves messages: the messages are built in SQL (stream.v_event_messages)
and the results are written with plain SQL UPSERTs.
"""
import json
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import config  # noqa: E402
from db import connect, log, run_sql_file  # noqa: E402
import logging  # noqa: E402
logging.getLogger("kafka").setLevel(logging.WARNING)   # hide kafka-python chatter

try:
    from kafka import KafkaConsumer, KafkaProducer
    from kafka.admin import KafkaAdminClient
except ImportError:                       # setup / check work without Kafka
    KafkaConsumer = KafkaProducer = KafkaAdminClient = None


# ------------------------------------------------------------------ setup
def setup():
    with connect() as conn:
        run_sql_file(conn, "70_stream_tables.sql")
        res = conn.execute("SELECT stream.load_history()").fetchone()[0]
        conn.commit()
    log.info("Stream tables ready. History: %s", json.dumps(res))


# ------------------------------------------------------------------ producer
def make_producer():
    return KafkaProducer(bootstrap_servers=config.KAFKA_BOOTSTRAP, acks="all", retries=5,
                         linger_ms=50, key_serializer=str.encode, value_serializer=str.encode)


def produce_once(conn, producer):
    """Send one batch from the outbox, then delete exactly what was sent."""
    rows = conn.execute("""
        SELECT outbox_id, topic, message_key, message FROM (
            SELECT outbox_id, topic, message_key, message FROM stream.v_event_messages
            UNION ALL
            SELECT outbox_id, topic, message_key, message FROM stream.v_alert_messages) m
        ORDER BY outbox_id LIMIT %s""", (config.PRODUCE_BATCH,)).fetchall()
    if not rows:
        conn.rollback()
        return 0
    for _, topic, key, message in rows:
        producer.send(topic, key=key or "none", value=message)
    producer.flush(timeout=60)                        # every message confirmed by Kafka ...
    conn.execute("DELETE FROM stream.outbox WHERE outbox_id = ANY(%s)", ([r[0] for r in rows],))
    conn.commit()                                     # ... before it leaves the outbox
    return len(rows)


# ------------------------------------------------------------------ sink
UPSERT = {
    config.TOPIC_AIRPORT_AGG: """
        INSERT INTO stream.airport_delay_15m (window_start, window_end, airport_iata, departures,
                                              delayed, avg_delay_min, cancellations, updated_at_utc)
        VALUES (%(window_start)s, %(window_end)s, %(airport_iata)s, %(departures)s, %(delayed)s,
                %(avg_delay_min)s, %(cancellations)s, now())
        ON CONFLICT (window_start, airport_iata) DO UPDATE SET
            departures = EXCLUDED.departures, delayed = EXCLUDED.delayed,
            avg_delay_min = EXCLUDED.avg_delay_min, cancellations = EXCLUDED.cancellations,
            updated_at_utc = now()""",
    config.TOPIC_EVENT_COUNTS: """
        INSERT INTO stream.event_counts_1m (window_start, event_type, events, updated_at_utc)
        VALUES (%(window_start)s, %(event_type)s, %(events)s, now())
        ON CONFLICT (window_start, event_type) DO UPDATE SET
            events = EXCLUDED.events, updated_at_utc = now()""",
    config.TOPIC_ALERTS: """
        INSERT INTO stream.live_alerts (alert_id, alert_type, severity, message, created_at_utc)
        VALUES (%(alert_id)s, %(alert_type)s, %(severity)s, %(message)s, %(created_at_utc)s)
        ON CONFLICT (alert_id) DO NOTHING""",
}


def make_consumer():
    return KafkaConsumer(*UPSERT.keys(), bootstrap_servers=config.KAFKA_BOOTSTRAP,
                         group_id=config.SINK_GROUP, enable_auto_commit=False,
                         auto_offset_reset="earliest",
                         value_deserializer=lambda b: json.loads(b.decode("utf-8")))


def sink_once(conn, consumer):
    """Write one batch of Spark results / alerts to PostgreSQL, then commit the Kafka offsets."""
    batch = consumer.poll(timeout_ms=500, max_records=5000)
    n = 0
    for tp, messages in batch.items():
        sql = UPSERT[tp.topic]
        for m in messages:
            row = m.value
            if tp.topic == config.TOPIC_AIRPORT_AGG:
                row = {"avg_delay_min": None, **row}
            conn.execute(sql, row)
            n += 1
    if n:
        conn.commit()          # database first ...
        consumer.commit()      # ... then Kafka: a crash in between only repeats an UPSERT
    return n


# ------------------------------------------------------------------ main loop
def run_forever():
    if KafkaProducer is None:
        sys.exit("kafka-python is missing: python -m pip install -r requirements.txt")
    producer, consumer = make_producer(), make_consumer()
    log.info("Streaming: outbox -> Kafka (%s) and Spark results -> PostgreSQL. Ctrl+C to stop.",
             config.KAFKA_BOOTSTRAP)
    sent = received = 0
    last_log = t_window = time.time()
    try:
        while True:
            with connect() as conn:
                conn.execute("SELECT stream.clean_orphans()")
                conn.commit()
                s = produce_once(conn, producer)
                r = sink_once(conn, consumer)
            sent += s
            received += r
            if s or r:
                log.info("sent %s to Kafka | wrote %s Spark results to PostgreSQL", f"{s:,}", f"{r:,}")
            if time.time() - last_log >= config.LOG_EVERY_SECONDS:
                log_summary(sent, received, t_window)
                sent = received = 0
                last_log = t_window = time.time()
            if not s:
                time.sleep(config.LOOP_SECONDS)
    except KeyboardInterrupt:
        log.info("Stopped.")
    finally:
        log_summary(sent, received, t_window)
        producer.close()
        consumer.close()


def log_summary(sent, received, since):
    """One row per minute in ops.pipeline_runs (observability), not one per batch."""
    with connect(autocommit=True) as conn:
        conn.execute("""INSERT INTO ops.pipeline_runs (pipeline_name, task_name, status, started_at_utc,
                        finished_at_utc, rows_in, rows_out, latency_ms)
                        VALUES ('streaming', 'producer+sink', 'SUCCESS', to_timestamp(%s), now(), %s, %s,
                                (SELECT COALESCE(max(oldest_age_seconds), 0) * 1000 FROM stream.v_lag))""",
                     (since, sent, received))


# ------------------------------------------------------------------ status / check
def status():
    with connect() as conn:
        lag = conn.execute("SELECT topic, waiting_in_outbox, oldest_age_seconds FROM stream.v_lag").fetchall()
        tables = conn.execute("""
            SELECT 'stream.airport_delay_15m', count(*), max(updated_at_utc) FROM stream.airport_delay_15m
            UNION ALL SELECT 'stream.event_counts_1m', count(*), max(updated_at_utc) FROM stream.event_counts_1m
            UNION ALL SELECT 'stream.live_alerts', count(*), max(received_at_utc) FROM stream.live_alerts""").fetchall()
    print("\n=== waiting in outbox (not yet in Kafka) ===")
    print("\n".join(f"  {t}: {n:,} (oldest {a}s)" for t, n, a in lag) or "  nothing waiting")
    print("=== results written back by the stream ===")
    for name, n, last in tables:
        print(f"  {name}: {n:,} rows, last update {last}")
    if KafkaConsumer is not None:
        try:
            c = KafkaConsumer(bootstrap_servers=config.KAFKA_BOOTSTRAP)
            print("=== Kafka topics (messages per topic) ===")
            for topic in sorted(t for t in c.topics() if not t.startswith("__")):
                parts = [p for p in c.partitions_for_topic(topic) or []]
                from kafka import TopicPartition
                tps = [TopicPartition(topic, p) for p in parts]
                end = c.end_offsets(tps)
                print(f"  {topic}: {sum(end.values()):,}")
            c.close()
        except Exception as err:
            print(f"  Kafka not reachable ({err}) - is Docker running?  docker compose up -d")


def check():
    with connect() as conn:
        run_sql_file(conn, "79_stream_quality_checks.sql")
        rows = conn.execute("""SELECT passed, severity, check_name, detail FROM ops.quality_checks
                               WHERE dataset = 'streaming' AND checked_at_utc =
                                     (SELECT max(checked_at_utc) FROM ops.quality_checks WHERE dataset = 'streaming')
                               ORDER BY passed, severity, check_name""").fetchall()
    for passed, sev, name, detail in rows:
        print(f"{'PASS' if passed else ('FAIL' if sev == 'ERROR' else 'WARN'):4}  {name}  ->  {detail}")
    errors = [r for r in rows if not r[0] and r[1] == "ERROR"]
    warns = [r for r in rows if not r[0] and r[1] == "WARNING"]
    print(f"{len(rows) - len(errors) - len(warns)} passed, {len(warns)} warnings, {len(errors)} errors")
    if errors:
        sys.exit("Streaming checks FAILED")


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "run"
    {"setup": setup, "run": run_forever, "status": status, "check": check}.get(cmd, run_forever)()
