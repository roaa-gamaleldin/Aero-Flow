"""Part 4 tests (run AFTER  docker compose run --rm lake):   python -m pytest -v tests"""
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import config  # noqa: E402
from db import connect  # noqa: E402

LAKE = config.LAKE_DIR


def parquet_files(folder):
    return list((LAKE / folder).rglob("*.parquet"))


@pytest.mark.parametrize("folder", ["raw/bts_ontime", "raw/metar_records", "raw/airports", "raw/sim_flights",
                                    "raw/flight_events", "processed/flights_bts", "processed/flights_sim",
                                    "processed/weather", "processed/flight_events", "processed/airports"])
def test_zone_folder_has_parquet(folder):
    assert parquet_files(folder), f"no Parquet files in lake/{folder}"


def test_raw_zone_is_partitioned_by_ingest_date():
    assert list((LAKE / "raw" / "bts_ontime").glob("ingest_date=*")), "raw data must be kept per load day"


@pytest.mark.parametrize("table", ["dim_airport", "fact_flights", "fact_flight_events", "agg_airport_daily"])
def test_iceberg_table_exists(table):
    meta = LAKE / "curated" / "curated" / table / "metadata"
    assert list(meta.glob("*.metadata.json")), f"Iceberg metadata missing for {table}"
    assert list((LAKE / "curated" / "curated" / table / "data").rglob("*.parquet")), f"no data files for {table}"


def latest_lake_checks():
    with connect() as c:
        return c.execute("""SELECT check_name, severity, passed, detail FROM ops.quality_checks
                            WHERE dataset = 'lake' AND checked_at_utc =
                                  (SELECT max(checked_at_utc) FROM ops.quality_checks WHERE dataset = 'lake')""").fetchall()


def test_lake_checks_were_written():
    assert len(latest_lake_checks()) >= 12


def test_no_lake_check_failed():
    bad = [r for r in latest_lake_checks() if not r[2] and r[1] == "ERROR"]
    assert not bad, bad


def test_bts_reconciliation_is_exact():
    rows = {r[0]: r for r in latest_lake_checks()}
    r = rows["processed BTS flights = PostgreSQL core.flights (same flight_ids)"]
    assert r[2] and "only in lake: 0, only in PostgreSQL: 0" in r[3]


def test_last_lake_run_logged_as_success():
    with connect() as c:
        status = c.execute("""SELECT status FROM ops.pipeline_runs WHERE pipeline_name = 'data_lake'
                              ORDER BY run_id DESC LIMIT 1""").fetchone()
    assert status and status[0] == "SUCCESS"
