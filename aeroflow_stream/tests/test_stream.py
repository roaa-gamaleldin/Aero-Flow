"""Part 3 tests:  python -m pytest -v tests   (Kafka tests are skipped if Docker is off)"""
import json, socket, sys
from pathlib import Path
import pytest
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import config
from db import connect


@pytest.fixture
def conn():
    c = connect()
    yield c
    c.rollback(); c.close()


def kafka_up():
    try:
        socket.create_connection(("localhost", 9094), timeout=2).close(); return True
    except OSError:
        return False


def test_stream_schema_exists(conn):
    n = conn.execute("SELECT count(*) FROM information_schema.tables WHERE table_schema='stream'").fetchone()[0]
    assert n >= 5


def test_new_event_goes_to_outbox(conn):
    f = conn.execute("SELECT flight_id FROM core.flights WHERE is_simulated LIMIT 1").fetchone()[0]
    before = conn.execute("SELECT count(*) FROM stream.outbox").fetchone()[0]
    conn.execute("SELECT sim.log_event(%s, 'GATE_CHANGED', NULL, %s::jsonb)", (f, json.dumps({"test": True})))
    assert conn.execute("SELECT count(*) FROM stream.outbox").fetchone()[0] == before + 1


def test_message_is_valid_json_keyed_by_flight(conn):
    f = conn.execute("SELECT flight_id FROM core.flights WHERE is_simulated LIMIT 1").fetchone()[0]
    conn.execute("SELECT sim.log_event(%s, 'GATE_CHANGED', NULL, %s::jsonb)", (f, json.dumps({"test": True})))
    key, msg = conn.execute("SELECT message_key, message FROM stream.v_event_messages "
                            "ORDER BY outbox_id DESC LIMIT 1").fetchone()
    m = json.loads(msg)
    assert key == str(f) and m["flight_id"] == str(f) and m["event_type"] == "GATE_CHANGED"
    for field in ("event_id", "event_time_utc", "origin", "destination", "status"):
        assert field in m


def test_history_loaded_only_once(conn):
    r = conn.execute("SELECT stream.load_history()").fetchone()[0]
    assert r.get("history_loaded") == "already done"


def test_outbox_rejects_wrong_topic(conn):
    with pytest.raises(Exception):
        conn.execute("INSERT INTO stream.outbox (topic, alert_id) VALUES ('flight-events', 1)")


def test_streaming_checks_pass():
    with connect() as c:
        from db import run_sql_file
        run_sql_file(c, "79_stream_quality_checks.sql")
        bad = c.execute("""SELECT check_name, detail FROM ops.quality_checks
            WHERE dataset='streaming' AND severity='ERROR' AND NOT passed AND checked_at_utc =
            (SELECT max(checked_at_utc) FROM ops.quality_checks WHERE dataset='streaming')""").fetchall()
        c.commit()
    assert not bad, bad


@pytest.mark.skipif(not kafka_up(), reason="Kafka (Docker) is not running")
def test_kafka_topics_have_messages():
    from kafka import KafkaConsumer, TopicPartition
    c = KafkaConsumer(bootstrap_servers=config.KAFKA_BOOTSTRAP)
    for topic in (config.TOPIC_EVENTS, config.TOPIC_AIRPORT_AGG, config.TOPIC_EVENT_COUNTS):
        tps = [TopicPartition(topic, p) for p in c.partitions_for_topic(topic) or []]
        assert tps and sum(c.end_offsets(tps).values()) > 0, topic
    c.close()


def test_bronze_parquet_written():
    files = list((Path(__file__).resolve().parents[1] / "lake" / "bronze" / "flight_events").rglob("*.parquet"))
    if not files:
        pytest.skip("No Parquet yet - is Spark running?")
    assert len(files) > 0
