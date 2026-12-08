"""
Tests for Part 2 (simulation).  Run after `python run_simulation.py`:
    python -m pytest -q tests/

SQL tests run inside a transaction that is rolled back, so they never change
your data. API tests use flights on 2035-01-01 and delete them afterwards.
"""
import sys
from datetime import date
from pathlib import Path

import psycopg
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from db import connect  # noqa: E402

TEST_DAY = date(2035, 1, 1)


@pytest.fixture
def db():
    conn = connect()
    yield conn
    conn.rollback()            # undo everything the test did
    conn.close()


def one(conn, sql, *args):
    return conn.execute(sql, args or None).fetchone()[0]


def new_flight(conn):
    """Create 3 simulated flights in the open transaction and return one id."""
    conn.execute("SELECT sim.generate_flights(%s, 3, 0.42)", (TEST_DAY,))
    conn.execute("SELECT set_config('aeroflow.source', 'TEST', true)")   # act as a normal user again
    return one(conn, "SELECT flight_id FROM core.flights WHERE is_simulated AND flight_date = %s "
                     "AND status_code = 'SCHEDULED' LIMIT 1", TEST_DAY)


# ------------------------------------------------------------- business rules in SQL
def test_rule2_gate_cannot_hold_two_flights(db):
    f1 = new_flight(db)
    gate, start, end = db.execute("SELECT gate_id, start_utc, end_utc FROM core.gate_assignments "
                                  "WHERE flight_id = %s AND is_active", (f1,)).fetchone()
    f2 = one(db, "SELECT flight_id FROM core.flights WHERE flight_date = %s AND flight_id <> %s LIMIT 1",
             TEST_DAY, f1)
    db.execute("UPDATE core.gate_assignments SET is_active = false WHERE flight_id = %s", (f2,))
    with pytest.raises(psycopg.errors.ExclusionViolation):
        db.execute("INSERT INTO core.gate_assignments (gate_id, flight_id, start_utc, end_utc) "
                   "VALUES (%s, %s, %s, %s)", (gate, f2, start, end))


def test_rule3_landed_to_boarding_refused(db):
    f = new_flight(db)
    for s in ("BOARDING", "DEPARTED", "IN_AIR", "LANDED"):
        db.execute("SELECT sim.set_status(%s, %s)", (f, s))
    with pytest.raises(psycopg.errors.CheckViolation, match="LANDED -> BOARDING"):
        db.execute("SELECT sim.set_status(%s, 'BOARDING')", (f,))


def test_rule3_skipping_steps_refused(db):
    f = new_flight(db)
    with pytest.raises(psycopg.errors.CheckViolation):
        db.execute("SELECT sim.set_status(%s, 'ARRIVED')", (f,))


def test_rule5_every_change_logged_with_source(db):
    f = new_flight(db)
    db.execute("SELECT set_config('aeroflow.source', 'TEST', true)")
    db.execute("SELECT sim.delay_flight(%s, 30, 'WEATHER')", (f,))
    ev = db.execute("SELECT sequence_no, event_type, source, old_value, new_value "
                    "FROM core.flight_events WHERE flight_id = %s ORDER BY sequence_no", (f,)).fetchall()
    assert [e[1] for e in ev][:2] == ["CREATED", "GATE_ASSIGNED"]
    last = ev[-1]
    assert last[1] == "DELAYED" and last[2] == "TEST"
    assert last[3]["status_code"] == "SCHEDULED" and last[4]["status_code"] == "DELAYED"
    assert [e[0] for e in ev] == list(range(1, len(ev) + 1))        # 1..n, no gaps


def test_delay_moves_gate_booking_and_records_cause(db):
    f = new_flight(db)
    before = one(db, "SELECT start_utc FROM core.gate_assignments WHERE flight_id = %s AND is_active", f)
    db.execute("SELECT sim.delay_flight(%s, 40, 'WEATHER')", (f,))
    after = one(db, "SELECT start_utc FROM core.gate_assignments WHERE flight_id = %s AND is_active", f)
    assert (after - before).total_seconds() == 40 * 60
    assert one(db, "SELECT delay_minutes FROM core.flight_delays WHERE flight_id = %s "
                   "AND reason_code = 'WEATHER'", f) == 40


def test_cancel_frees_gate_and_blocks_more_changes(db):
    f = new_flight(db)
    db.execute("SELECT sim.cancel_flight(%s, 'WEATHER')", (f,))
    assert one(db, "SELECT count(*) FROM core.gate_assignments WHERE flight_id = %s AND is_active", f) == 0
    with pytest.raises(psycopg.errors.CheckViolation):
        db.execute("SELECT sim.delay_flight(%s, 10)", (f,))


def test_real_bts_flights_are_read_only(db):
    bts = one(db, "SELECT flight_id FROM core.flights WHERE NOT is_simulated LIMIT 1")
    with pytest.raises(psycopg.errors.InsufficientPrivilege):
        db.execute("UPDATE core.flights SET dep_delay_min = 999 WHERE flight_id = %s", (bts,))


def test_clock_moves_flight_to_arrival(db):
    f = new_flight(db)
    arr = one(db, "SELECT sched_arr_utc FROM core.flights WHERE flight_id = %s", f)
    db.execute("DELETE FROM sim.planned_disruptions WHERE flight_id = %s", (f,))   # no surprises
    db.execute("SELECT sim.tick(%s + interval '3 hours')", (arr,))
    status, adep, aarr, delay = db.execute(
        "SELECT status_code, actual_dep_utc, actual_arr_utc, arr_delay_min FROM core.flights "
        "WHERE flight_id = %s", (f,)).fetchone()
    assert status == "ARRIVED" and adep and aarr and delay is not None
    steps = [r[0] for r in db.execute(
        "SELECT new_value->>'status_code' FROM core.flight_events WHERE flight_id = %s "
        "AND event_type = 'STATUS_CHANGED' ORDER BY sequence_no", (f,)).fetchall()]
    assert steps == ["BOARDING", "DEPARTED", "IN_AIR", "LANDED", "ARRIVED"]


def test_flight_number_can_repeat_but_id_cannot(db):
    assert one(db, "SELECT count(*) - count(DISTINCT flight_id) FROM core.flights WHERE is_simulated") == 0


def test_simulation_quality_checks_have_no_errors(db):
    failed = db.execute("""SELECT check_name FROM ops.quality_checks q
                           WHERE dataset IN ('simulation', 'people') AND severity = 'ERROR' AND NOT passed
                             AND checked_at_utc = (SELECT max(checked_at_utc) FROM ops.quality_checks x
                                                   WHERE x.dataset = q.dataset)""").fetchall()
    assert failed == []


# ------------------------------------------------------------- people rules (rolled back)
def test_flight_has_aircraft_and_passengers(db):
    f = new_flight(db)
    assert one(db, "SELECT aircraft_id FROM core.flights WHERE flight_id = %s", f) is not None
    assert one(db, "SELECT count(*) FROM core.bookings WHERE flight_id = %s", f) > 0


def test_aircraft_cannot_fly_two_flights_at_once(db):
    f = new_flight(db)
    other = one(db, "SELECT flight_id FROM core.flights WHERE is_simulated AND flight_id <> %s "
                    "AND status_code = 'SCHEDULED' LIMIT 1", f)
    times = db.execute("SELECT sched_dep_utc, sched_arr_utc, aircraft_id FROM core.flights WHERE flight_id = %s",
                       (f,)).fetchone()
    db.execute("SELECT set_config('aeroflow.allow_real_update', 'on', true)")
    with pytest.raises(psycopg.errors.ExclusionViolation):
        db.execute("UPDATE core.flights SET aircraft_id = %s, sched_dep_utc = %s, sched_arr_utc = %s "
                   "WHERE flight_id = %s", (times[2], times[0], times[1], other))


def test_tier_follows_points(db):
    p = one(db, "SELECT passenger_id FROM core.passengers LIMIT 1")
    db.execute("UPDATE core.passengers SET loyalty_points = 45000 WHERE passenger_id = %s", (p,))
    assert one(db, "SELECT t.tier_name FROM core.passengers JOIN core.loyalty_tiers t USING (tier_id) "
                   "WHERE passenger_id = %s", p) == "GOLD"


def test_cabin_cannot_be_overbooked(db):
    f = new_flight(db)
    used = one(db, "SELECT count(*) FROM core.bookings WHERE flight_id = %s AND cabin_class = 'ECONOMY'", f)
    db.execute("""UPDATE core.aircraft_types SET seats_economy = %s WHERE aircraft_type_id =
                  (SELECT a.aircraft_type_id FROM core.flights fl JOIN core.aircraft a USING (aircraft_id)
                   WHERE fl.flight_id = %s)""", (used, f))
    p = one(db, "SELECT passenger_id FROM core.passengers p WHERE NOT EXISTS "
                "(SELECT 1 FROM core.bookings b WHERE b.passenger_id = p.passenger_id) LIMIT 1")
    with pytest.raises(psycopg.errors.CheckViolation, match="cabin is full"):
        db.execute("INSERT INTO core.bookings (passenger_id, flight_id, cabin_class, seat_no, fare_usd, "
                   "booking_channel, booked_at_utc) VALUES (%s, %s, 'ECONOMY', '99K', 100, 'WEB', now())", (p, f))


def test_passenger_cannot_be_on_two_flights_at_once(db):
    f = new_flight(db)
    p, dep, arr, ac = db.execute("""SELECT b.passenger_id, fl.sched_dep_utc, fl.sched_arr_utc, fl.aircraft_id
                                    FROM core.bookings b JOIN core.flights fl USING (flight_id)
                                    WHERE b.flight_id = %s LIMIT 1""", (f,)).fetchone()
    # make a second flight (other aircraft) that flies at the same time
    other = one(db, """SELECT flight_id FROM core.flights WHERE is_simulated AND flight_date = %s
                       AND flight_id <> %s AND aircraft_id IS DISTINCT FROM %s LIMIT 1""", TEST_DAY, f, ac)
    db.execute("UPDATE core.flights SET sched_dep_utc = %s, sched_arr_utc = %s WHERE flight_id = %s",
               (dep, arr, other))
    with pytest.raises(psycopg.errors.CheckViolation, match="already has a flight"):
        db.execute("INSERT INTO core.bookings (passenger_id, flight_id, cabin_class, seat_no, fare_usd, "
                   "booking_channel, booked_at_utc) VALUES (%s, %s, 'ECONOMY', '98K', 100, 'WEB', now())",
                   (p, other))


def test_complaint_needs_booking_and_valid_status_flow(db):
    f = new_flight(db)
    stranger = one(db, "SELECT passenger_id FROM core.passengers p WHERE NOT EXISTS "
                       "(SELECT 1 FROM core.bookings b WHERE b.passenger_id = p.passenger_id AND b.flight_id = %s) "
                       "LIMIT 1", f)
    with pytest.raises(psycopg.errors.CheckViolation, match="no booking"), db.transaction():   # savepoint
        db.execute("INSERT INTO core.complaints (passenger_id, flight_id, category_id, complaint_text, priority) "
                   "VALUES (%s, %s, 1, 'Very late flight today', 'LOW')", (stranger, f))
    pax = one(db, "SELECT passenger_id FROM core.bookings WHERE flight_id = %s LIMIT 1", f)
    cid = one(db, "INSERT INTO core.complaints (passenger_id, flight_id, category_id, complaint_text, priority) "
                  "VALUES (%s, %s, 1, 'Very late flight today', 'LOW') RETURNING complaint_id", pax, f)
    with pytest.raises(psycopg.errors.CheckViolation, match="OPEN -> CLOSED"), db.transaction():
        db.execute("UPDATE core.complaints SET status = 'CLOSED' WHERE complaint_id = %s", (cid,))


def test_complaint_history_is_written(db):
    f = new_flight(db)
    pax = one(db, "SELECT passenger_id FROM core.bookings WHERE flight_id = %s LIMIT 1", f)
    cid = one(db, "INSERT INTO core.complaints (passenger_id, flight_id, category_id, complaint_text, priority) "
                  "VALUES (%s, %s, 3, 'My bag did not arrive', 'MEDIUM') RETURNING complaint_id", pax, f)
    db.execute("UPDATE core.complaints SET status = 'IN_PROGRESS' WHERE complaint_id = %s", (cid,))
    db.execute("UPDATE core.complaints SET status = 'RESOLVED' WHERE complaint_id = %s", (cid,))
    hist = [r[0] for r in db.execute("SELECT new_status FROM core.complaint_updates WHERE complaint_id = %s "
                                     "ORDER BY update_id", (cid,)).fetchall()]
    assert hist == ["OPEN", "IN_PROGRESS", "RESOLVED"]
    assert one(db, "SELECT resolved_at_utc IS NOT NULL FROM core.complaints WHERE complaint_id = %s", cid)


def test_cancellation_cancels_bookings_and_raises_alert(db):
    f = new_flight(db)
    db.execute("SELECT sim.cancel_flight(%s, 'WEATHER')", (f,))
    assert one(db, "SELECT count(*) FROM core.bookings WHERE flight_id = %s AND status <> 'CANCELLED'", f) == 0
    assert one(db, "SELECT alert_type FROM core.alerts WHERE flight_id = %s", f) == "CANCELLATION"


def test_big_delay_alert(db):
    f = new_flight(db)
    db.execute("SELECT sim.delay_flight(%s, 200, 'WEATHER')", (f,))
    assert db.execute("SELECT alert_type, severity FROM core.alerts WHERE flight_id = %s", (f,)).fetchone() \
        == ("BIG_DELAY", "CRITICAL")


def test_pipeline_failure_raises_alert(db):
    run = one(db, """INSERT INTO ops.pipeline_runs (pipeline_name, task_name, status, started_at_utc,
                     finished_at_utc, error_message) VALUES ('test', 'broken_step', 'FAILED', now(), now(), 'boom')
                     RETURNING run_id""")
    assert one(db, "SELECT severity FROM core.alerts WHERE run_id = %s", run) == "CRITICAL"


def test_storm_is_detected_as_anomaly(db):
    db.execute("SELECT sim.generate_flights(current_date, 40, 0.7)")
    iata = one(db, """SELECT a.iata_code FROM core.flights f JOIN core.routes r USING (route_id)
                      JOIN core.airports a ON a.airport_id = r.origin_airport_id
                      WHERE f.is_simulated AND f.status_code IN ('SCHEDULED', 'DELAYED')
                        AND f.sched_dep_utc BETWEEN now() AND now() + interval '2 hours'
                      GROUP BY 1 HAVING count(*) >= 5 ORDER BY count(*) DESC LIMIT 1""")
    if iata is None:
        pytest.skip("no airport with 5+ departures in the next 2 hours right now")
    db.execute("SELECT sim.storm(%s, 2, 120)", (iata,))
    assert one(db, "SELECT count(*) FROM core.alerts a JOIN core.airports ap USING (airport_id) "
                   "WHERE a.alert_type = 'DELAY_ANOMALY' AND ap.iata_code = %s", iata) >= 1


def test_passwords_are_hashed_and_login_works(db):
    assert one(db, "SELECT bool_and(password_hash LIKE '$2%%') FROM core.users")
    role = one(db, "SELECT role_name FROM core.login('ops1@aeroflow.local', 'Operator#2026')")
    assert role == "OPERATOR"
    with pytest.raises(psycopg.errors.InvalidPassword):
        db.execute("SELECT * FROM core.login('ops1@aeroflow.local', 'wrong')")


# ------------------------------------------------------------- API
@pytest.fixture(scope="module")
def api():
    from fastapi.testclient import TestClient
    from api.main import app
    client = TestClient(app)
    yield client
    with connect() as conn:
        conn.execute("SELECT set_config('aeroflow.source', 'SIMULATOR', false)")
        conn.execute("DELETE FROM core.flights WHERE is_simulated AND flight_date = %s", (TEST_DAY,))
        conn.commit()


def token(api, email, password):
    r = api.post("/auth/login", json={"email": email, "password": password})
    assert r.status_code == 200, r.text
    return {"Authorization": "Bearer " + r.json()["token"]}


def test_api_public_can_read_but_not_change(api):
    flights = api.get("/flights", params={"limit": 1}).json()
    assert flights and "gate" in flights[0]
    assert api.post(f"/flights/{flights[0]['flight_id']}/delay", json={"minutes": 5}).status_code == 403
    assert api.get("/passengers").status_code == 403


def test_api_operator_generate_delay_and_bad_transition(api):
    ops = token(api, "ops1@aeroflow.local", "Operator#2026")
    assert api.post("/simulation/generate", json={"day": str(TEST_DAY), "count": 3}, headers=ops).json()["created"] >= 1
    fid = api.get("/flights", params={"day": str(TEST_DAY), "limit": 1}).json()[0]["flight_id"]
    r = api.post(f"/flights/{fid}/delay", json={"minutes": 25, "reason": "NAS"}, headers=ops)
    assert r.status_code == 200 and r.json()["status"] == "DELAYED" and r.json()["dep_delay_min"] == 25
    r = api.post(f"/flights/{fid}/status", json={"status": "LANDED"}, headers=ops)
    assert r.status_code == 409 and "Invalid status transition" in r.json()["detail"]
    last = api.get(f"/flights/{fid}/events", headers=ops).json()[-1]
    assert last["event_type"] == "DELAYED" and last["source"] == "API" and last["user_id"] is not None


def test_api_personal_data_only_for_owner(api):
    ana = token(api, "analyst@aeroflow.local", "Analyst#2026")
    own = token(api, "owner@aeroflow.local", "Owner#2026")
    masked = api.get("/passengers", params={"limit": 1}, headers=ana).json()[0]
    full = api.get("/passengers", params={"limit": 1}, headers=own).json()[0]
    assert "***@" in masked["email"] and masked["last_name"].endswith(".")
    assert "***" not in full["email"] and "birth_date" in full
    assert api.get("/ops/audit-log", headers=ana).status_code == 403
    assert api.get("/ops/audit-log", headers=own).status_code == 200


def test_api_wrong_password(api):
    assert api.post("/auth/login", json={"email": "owner@aeroflow.local", "password": "nope"}).status_code == 401


def test_api_event_feed(api):
    ops = token(api, "ops1@aeroflow.local", "Operator#2026")
    feed = api.get("/events", params={"limit": 10}, headers=ops).json()
    assert len(feed) == 10 and {"event_id", "flight_id", "event_type", "source"} <= set(feed[0])
