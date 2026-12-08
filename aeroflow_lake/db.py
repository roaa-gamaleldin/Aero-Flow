"""
Shared helpers: PostgreSQL connection, running .sql files, COPY into raw tables,
HTTP downloads with retry, and pipeline-run logging (ops.pipeline_runs).
"""
import contextlib
import logging
import os
import time
from pathlib import Path

import psycopg
import requests

import config

logging.basicConfig(level=logging.INFO, format="%(asctime)s | %(levelname)s | %(message)s",
                    datefmt="%H:%M:%S")
log = logging.getLogger("aeroflow")


# ---------------------------------------------------------------------------
# Connection
# ---------------------------------------------------------------------------
def _read_env(path=config.ENV_FILE):
    """Minimal .env reader (KEY=VALUE lines). Real environment variables win."""
    values = {}
    if Path(path).exists():
        for line in Path(path).read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                values[k.strip()] = v.strip().strip('"').strip("'")
    keys = ["PGHOST", "PGPORT", "PGDATABASE", "PGUSER", "PGPASSWORD"]
    return {k: os.environ.get(k, values.get(k)) for k in keys}


def connect(dbname=None, autocommit=False):
    env = _read_env()
    if not env["PGPASSWORD"]:
        raise RuntimeError("PGPASSWORD is empty - copy .env.example to .env and fill it in")
    return psycopg.connect(host=env["PGHOST"] or "localhost", port=env["PGPORT"] or 5432,
                           dbname=dbname or env["PGDATABASE"] or "aeroflow",
                           user=env["PGUSER"] or "postgres", password=env["PGPASSWORD"],
                           autocommit=autocommit)


def run_sql_file(conn, name):
    """Execute one file from sql/ (many statements allowed) in one transaction."""
    sql = (config.SQL_DIR / name).read_text(encoding="utf-8")
    with conn.cursor() as cur:
        cur.execute(sql)
    conn.commit()
    log.info("SQL done: %s", name)


def copy_csv(conn, table, path, columns=None, header=True, null="", truncate=True):
    """Bulk-load a CSV file into a raw table with PostgreSQL COPY (fast, no pandas)."""
    cols = f"({', '.join(columns)})" if columns else ""
    opts = f"FORMAT csv, HEADER {str(header).lower()}, NULL '{null}'"
    with conn.cursor() as cur:
        if truncate:
            cur.execute(f"TRUNCATE {table}")
        with open(path, "rb") as fh, cur.copy(f"COPY {table} {cols} FROM STDIN WITH ({opts})") as cp:
            while chunk := fh.read(1 << 20):
                cp.write(chunk)
        cur.execute(f"SELECT count(*) FROM {table}")
        n = cur.fetchone()[0]
    conn.commit()
    log.info("Loaded %s rows into %s", f"{n:,}", table)
    return n


# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------
RETRY_STATUS = {429, 500, 502, 503, 504}


def http_get(url, params=None, stream=False, timeout=config.HTTP_TIMEOUT):
    last = None
    for attempt in range(1, config.HTTP_RETRIES + 1):
        try:
            r = requests.get(url, params=params, stream=stream, timeout=timeout,
                             headers={"User-Agent": config.USER_AGENT})
            if r.status_code in RETRY_STATUS:
                raise requests.HTTPError(f"HTTP {r.status_code}", response=r)
            r.raise_for_status()
            return r
        except requests.RequestException as err:
            status = getattr(getattr(err, "response", None), "status_code", None)
            if status is not None and status not in RETRY_STATUS:
                raise
            last = err
            wait = config.HTTP_BACKOFF_SEC * 2 ** (attempt - 1)
            log.warning("Attempt %d/%d failed (%s) - retry in %.0fs", attempt,
                        config.HTTP_RETRIES, err, wait)
            time.sleep(wait)
    raise last


def download(url, dest: Path):
    """Stream to <dest>.part then rename, so a broken download never looks complete."""
    tmp = dest.with_suffix(dest.suffix + ".part")
    t0, size = time.time(), 0
    with http_get(url, stream=True) as r, open(tmp, "wb") as fh:
        for chunk in r.iter_content(1 << 20):
            fh.write(chunk)
            size += len(chunk)
    tmp.replace(dest)
    log.info("Downloaded %s (%.1f MB, %.0fs)", dest.name, size / 1e6, time.time() - t0)
    return size


# ---------------------------------------------------------------------------
# Observability: every step is recorded in ops.pipeline_runs (ERD: PIPELINE_RUNS)
# ---------------------------------------------------------------------------
@contextlib.contextmanager
def pipeline_step(pipeline, task):
    """Usage:  with pipeline_step("ingestion", "load_bts") as run: run["rows_in"] = n"""
    run = {"rows_in": None, "rows_out": None, "rows_rejected": None}
    t0 = time.time()
    status, error = "SUCCESS", None
    try:
        yield run
    except Exception as err:
        status, error = "FAILED", f"{type(err).__name__}: {err}"[:2000]
        raise
    finally:
        try:
            with connect(autocommit=True) as c:
                c.execute(
                    """INSERT INTO ops.pipeline_runs (pipeline_name, task_name, status,
                       started_at_utc, finished_at_utc, rows_in, rows_out, rows_rejected,
                       latency_ms, error_message)
                       VALUES (%s, %s, %s, to_timestamp(%s), now(), %s, %s, %s, %s, %s)""",
                    (pipeline, task, status, t0, run["rows_in"], run["rows_out"],
                     run["rows_rejected"], int((time.time() - t0) * 1000), error))
        except Exception as log_err:   # logging must never hide the real error
            log.warning("Could not write pipeline run log: %s", log_err)
