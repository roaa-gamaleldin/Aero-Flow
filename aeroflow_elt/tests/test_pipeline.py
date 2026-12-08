"""
Tests for the ingestion part.  Run after `python run_pipeline.py`:
    python -m pytest -q tests/

1) Checks on the real loaded data in the aeroflow database.
2) Dirty-data tests: the database is copied to a temporary database
   (aeroflow_test), bad rows are injected into the raw tables, the SQL
   transforms are re-run there, and we check the rules caught every bad row.
"""
import json
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from db import _read_env, connect, run_sql_file  # noqa: E402

MAIN_DB = _read_env()["PGDATABASE"] or "aeroflow"
TEST_DB = MAIN_DB + "_test"


def q(conn, sql, *args):
    return conn.execute(sql, args or None).fetchall()


def one(conn, sql, *args):
    return conn.execute(sql, args or None).fetchone()[0]


@pytest.fixture(scope="module")
def db():
    with connect() as conn:
        yield conn


# ============================================================ 1) real data
def test_no_error_level_check_failed(db):
    failed = q(db, "SELECT check_name, detail FROM ops.latest_quality_checks "
                   "WHERE severity = 'ERROR' AND NOT passed")
    assert failed == []


def test_network_size_and_hubs(db):
    assert one(db, "SELECT count(*) FROM core.airports WHERE is_network") >= 1000
    assert one(db, "SELECT count(DISTINCT country_code) FROM core.airports WHERE is_network") >= 200
    assert one(db, "SELECT count(*) FROM core.airports WHERE is_hub AND is_network") == 30


def test_cairo_is_hub_with_cairo_timezone(db):
    assert q(db, "SELECT is_hub, timezone FROM core.airports WHERE iata_code = 'CAI' AND is_network") \
        == [(True, "Africa/Cairo")]


def test_namibia_not_lost(db):
    # 'NA' is Namibia - must not become NULL
    assert one(db, "SELECT country_name FROM core.countries WHERE country_code = 'NA'") == "Namibia"


def test_routes_never_same_airport(db):
    assert one(db, "SELECT count(*) FROM core.routes WHERE origin_airport_id = dest_airport_id") == 0


def test_real_flights_marked_as_real(db):
    # Part 2 (simulation) adds SIMULATOR rows to the same table - real rows must stay marked as real
    assert q(db, "SELECT DISTINCT is_simulated FROM core.flights WHERE data_source = 'BTS'") == [(False,)]
    assert one(db, "SELECT count(*) FROM core.flights WHERE data_source = 'BTS'") > 0


def test_flights_arrive_after_departure(db):
    assert one(db, "SELECT count(*) FROM core.flights WHERE sched_arr_utc <= sched_dep_utc") == 0


def test_status_transition_rule_exists(db):
    # Business rule 3: LANDED -> BOARDING is not an allowed transition
    assert one(db, "SELECT count(*) FROM core.status_transitions "
                   "WHERE from_status = 'LANDED' AND to_status = 'BOARDING'") == 0
    assert one(db, "SELECT count(*) FROM core.status_transitions "
                   "WHERE from_status = 'LANDED' AND to_status = 'ARRIVED'") == 1


def test_pipeline_runs_are_logged(db):
    tasks = {r[0] for r in q(db, "SELECT DISTINCT task_name FROM ops.pipeline_runs WHERE status = 'SUCCESS'")}
    assert {"e01_reference", "e02_bts", "e03_weather", "sql/20_flights.sql"} <= tasks


def test_constraint_blocks_same_origin_and_destination(db):
    import psycopg
    with pytest.raises(psycopg.errors.CheckViolation):
        db.execute("INSERT INTO core.routes (origin_airport_id, dest_airport_id, distance_km) "
                   "VALUES ('HECA', 'HECA', 10)")
    db.rollback()


# ============================================================ 2) dirty data
@pytest.fixture(scope="module")
def dirty(db):
    db.close()                                    # template copy needs no open connections
    with connect(dbname="postgres", autocommit=True) as admin:
        admin.execute(f"DROP DATABASE IF EXISTS {TEST_DB}")
        admin.execute(f"CREATE DATABASE {TEST_DB} TEMPLATE {MAIN_DB}")
    conn = connect(dbname=TEST_DB)
    base = conn.execute("""SELECT to_jsonb(r) FROM raw.bts_ontime r
                           WHERE origin = 'ATL' AND dest = 'LAX' AND cancelled LIKE '0%'
                             AND diverted LIKE '0%' LIMIT 1""").fetchone()[0]

    def bts(**changes):
        row = {**base, **changes}
        cols = ", ".join(row)
        conn.execute(f"INSERT INTO raw.bts_ontime ({cols}) VALUES ({', '.join(['%s'] * len(row))})",
                     list(row.values()))

    bts()                                                             # exact duplicate
    bts(flight_number="99001", reporting_airline="")                  # missing carrier
    bts(flight_number="99002", crs_dep_time="2575")                   # impossible clock time
    bts(flight_number="99003", dest="ATL")                            # origin = destination

    good = conn.execute("""SELECT payload FROM raw.metar_records
                           WHERE payload->>'icaoId' = 'HECA' LIMIT 1""").fetchone()[0]
    t = int(good["obsTime"])
    recs = [
        dict(good, obsTime=t + 120, wdir="VRB", visib="10+", rawOb=good["rawOb"] + " TEST1"),
        dict(good, obsTime=t + 180, temp=99, rawOb=good["rawOb"] + " TEST2"),
        dict(good, icaoId="ZZZZ", rawOb="METAR ZZZZ TEST3"),
        dict(good, receiptTime="2099-01-01 00:00:00", rawOb=good["rawOb"] + " CORRECTED"),
    ]
    for r in recs:
        conn.execute("INSERT INTO raw.metar_records (fetched_at_utc, source_file, payload) "
                     "VALUES (now(), 'dirty_test.json', %s)", (json.dumps(r),))
    conn.execute("""INSERT INTO raw.ourairports_airports (ident, type, name, latitude_deg,
                    longitude_deg, iso_country, scheduled_service, iata_code, icao_code)
                    VALUES ('XX-TEST', 'large_airport', 'Broken Airport', '200', '10', 'EG',
                            'yes', 'ZZQ', 'ZZQQ')""")
    conn.commit()
    for f in ["10_countries_airports.sql", "20_flights.sql", "30_weather.sql", "40_quality_checks.sql"]:
        run_sql_file(conn, f)
    yield conn, good, t
    conn.close()
    with connect(dbname="postgres", autocommit=True) as admin:
        admin.execute(f"DROP DATABASE IF EXISTS {TEST_DB}")


def reasons(conn, dataset):
    return {r[0]: r[1] for r in q(conn, "SELECT reason, count(*) FROM ops.rejected_rows "
                                        "WHERE dataset = %s GROUP BY 1", dataset)}


def test_dirty_flights_rejected_with_reason(dirty):
    conn, *_ = dirty
    r = reasons(conn, "flights")
    assert r.get("duplicate flight (same airline, number and scheduled departure)") == 1
    assert r.get("missing/invalid essential field (date, carrier, number or scheduled time)") == 2
    assert r.get("origin equals destination") == 1


def test_dirty_flights_not_loaded(dirty):
    conn, *_ = dirty
    assert one(conn, "SELECT count(*) FROM core.flights WHERE flight_number LIKE '9900%'") == 0


def test_every_flight_accounted_for(dirty):
    conn, *_ = dirty
    assert one(conn, "SELECT count(*) FROM staging.bts_scope") == \
        one(conn, "SELECT count(*) FROM core.flights WHERE data_source = 'BTS'") + \
        one(conn, "SELECT count(*) FROM ops.rejected_rows WHERE dataset = 'flights'")


def test_dirty_weather_rejected(dirty):
    conn, *_ = dirty
    r = reasons(conn, "weather")
    assert r.get("station not in airport network") == 1
    assert r.get("physically impossible value (temperature, wind)") == 1


def test_vrb_and_plus_parsed(dirty):
    conn, good, t = dirty
    row = q(conn, """SELECT wind_variable, wind_dir_deg, visibility_sm, visibility_plus
                     FROM core.weather_observations
                     WHERE icao_code = 'HECA' AND obs_time_utc = to_timestamp(%s)""", t + 120)
    assert row == [(True, None, 10, True)]


def test_corrected_report_replaces_old_copy(dirty):
    conn, good, t = dirty
    rows = q(conn, """SELECT raw_metar FROM core.weather_observations
                      WHERE icao_code = 'HECA' AND obs_time_utc = to_timestamp(%s)
                        AND metar_type = %s""", t, good.get("metarType") or "METAR")
    assert len(rows) == 1 and rows[0][0].endswith("CORRECTED")


def test_broken_airport_rejected(dirty):
    conn, *_ = dirty
    assert reasons(conn, "airports").get("latitude/longitude missing or out of range") == 1
    assert one(conn, "SELECT count(*) FROM core.airports WHERE airport_id = 'XX-TEST'") == 0


def test_dirty_run_still_passes_error_checks(dirty):
    conn, *_ = dirty
    assert q(conn, "SELECT check_name FROM ops.latest_quality_checks "
                   "WHERE severity = 'ERROR' AND NOT passed") == []
