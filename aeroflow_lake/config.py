"""AeroFlow - Part 4: Data Lake - configuration (used by run_lake.py and the tests)."""
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
SQL_DIR = BASE_DIR / "sql"
ENV_FILE = BASE_DIR / ".env"              # same values as Parts 1-3
LAKE_DIR = BASE_DIR / "lake"              # raw / processed / curated (local mode)

# used by db.py
HTTP_TIMEOUT = 60
HTTP_RETRIES = 3
HTTP_BACKOFF_SEC = 2.0
USER_AGENT = "AeroFlow-DEPI-GraduationProject/4.0"
