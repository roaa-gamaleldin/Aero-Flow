"""
AeroFlow - Part 2: Flight Operations & Simulation - configuration.
All simulation logic lives in PostgreSQL (sql/). Python only runs the SQL
and serves a small API. Needs Part 1 (aeroflow_elt) loaded in the same database.
"""
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
SQL_DIR = BASE_DIR / "sql"
ENV_FILE = BASE_DIR / ".env"          # same values as Part 1's .env

FLIGHTS_PER_DAY = 3000                # simulated flights per day (missing ones are added)
PASSENGERS = 500000                   # synthetic passengers in core.passengers
LIVE_TICK_SECONDS = 60                # how often `run_simulation.py live` moves the clock

# used by db.py
HTTP_TIMEOUT = 60
HTTP_RETRIES = 3
HTTP_BACKOFF_SEC = 2.0
USER_AGENT = "AeroFlow-DEPI-GraduationProject/2.0"
