"""
AeroFlow - Part 3: Real-time streaming - configuration.
Needs Parts 1 and 2 in the same PostgreSQL database, and Docker for Kafka + Spark.
"""
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
SQL_DIR = BASE_DIR / "sql"
ENV_FILE = BASE_DIR / ".env"                 # same values as Parts 1 and 2

KAFKA_BOOTSTRAP = "localhost:9094"           # Kafka in Docker, as seen from your computer
TOPIC_EVENTS = "flight-events"
TOPIC_ALERTS = "alerts"
TOPIC_AIRPORT_AGG = "agg.airport-delay-15m"  # written by Spark
TOPIC_EVENT_COUNTS = "agg.event-counts-1m"   # written by Spark
SINK_GROUP = "aeroflow-sink"

PRODUCE_BATCH = 2000                         # outbox rows sent per round
LOOP_SECONDS = 2                             # pause between rounds
LOG_EVERY_SECONDS = 60                       # summary row in ops.pipeline_runs

# used by db.py
HTTP_TIMEOUT = 60
HTTP_RETRIES = 3
HTTP_BACKOFF_SEC = 2.0
USER_AGENT = "AeroFlow-DEPI-GraduationProject/3.0"
