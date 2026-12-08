"""AeroFlow - Part 6: Dashboard - configuration."""
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
SQL_DIR = BASE_DIR / "sql"
ENV_FILE = BASE_DIR / ".env"          # same values as the other parts
REFRESH_SECONDS = 60                  # how long query results are cached

# used by db.py
HTTP_TIMEOUT = 60
HTTP_RETRIES = 3
HTTP_BACKOFF_SEC = 2.0
USER_AGENT = "AeroFlow-DEPI-GraduationProject/6.0"
