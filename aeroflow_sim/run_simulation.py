"""
AeroFlow - Part 2: run the simulation. All logic is in PostgreSQL; this file only
calls the SQL functions in order and prints the results.

    python run_simulation.py               # setup + network + passengers + today's & tomorrow's
                                           #   flights + replay until now + quality checks
    python run_simulation.py --flights 5000
    python run_simulation.py tick          # move the clock to now once (schedule every minute)
    python run_simulation.py live          # keep moving the clock every minute (Ctrl+C to stop)
    python run_simulation.py --reset       # delete all simulated flights first (real data is kept)
"""
import json
import sys
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import config  # noqa: E402
from db import connect, log, pipeline_step, run_sql_file  # noqa: E402


def sql_value(sql, *params):
    with connect() as conn:
        value = conn.execute(sql, params or None).fetchone()[0]
        conn.commit()
    return value


SQL_FILES = ("50_sim_tables.sql", "51_sim_rules.sql", "52_sim_engine.sql", "53_fleet.sql",
             "60_people_tables.sql", "61_people_rules.sql", "62_people_engine.sql", "63_users_auth.sql")
CHECK_FILES = ("59_sim_quality_checks.sql", "69_people_quality_checks.sql")


def setup():
    for f in SQL_FILES:
        with pipeline_step("simulation", f"sql/{f}"), connect() as conn:
            run_sql_file(conn, f)


def reset():
    with connect() as conn:
        # bulk maintenance: tag as SIMULATOR so the audit log gets one entry, not one per deleted row
        conn.execute("SELECT set_config('aeroflow.source', 'SIMULATOR', true)")
        conn.execute("INSERT INTO core.audit_log (action, table_name, source) VALUES ('RESET_SIMULATION', 'core.flights', 'SQL')")
        conn.execute("DELETE FROM core.flights WHERE is_simulated")   # cascades: gates, events, bookings, complaints
        conn.execute("DELETE FROM core.alerts WHERE flight_id IS NULL AND alert_type IN ('BAD_WEATHER', 'DELAY_ANOMALY')")
        conn.execute("DELETE FROM core.aircraft a WHERE registration LIKE 'SIM-%' "
                     "AND NOT EXISTS (SELECT 1 FROM core.flights f WHERE f.aircraft_id = a.aircraft_id)")
        conn.commit()
    log.info("All simulated flights, their aircraft and alerts deleted (real data and passengers are kept)")


def analyze():
    """Refresh PostgreSQL's table statistics so it keeps choosing fast query plans
    while the tables are growing (matters most on a brand-new database)."""
    with connect(autocommit=True) as conn:
        conn.execute("ANALYZE core.flights, core.bookings, core.passengers, core.aircraft, "
                     "core.gate_assignments, core.flight_events")


def tick():
    with pipeline_step("simulation", "tick") as run:
        res = sql_value("SELECT sim.tick_all()")
        run["rows_out"] = res["status_changes"]
    log.info("Tick: %s", json.dumps(res))
    return res


def quality_report():
    for f in CHECK_FILES:
        with pipeline_step("simulation", f"sql/{f}"), connect() as conn:
            run_sql_file(conn, f)
    with connect() as conn:
        rows = conn.execute("""SELECT q.dataset, q.passed, q.severity, q.check_name, q.detail
                               FROM ops.quality_checks q
                               WHERE q.dataset IN ('simulation', 'people') AND q.checked_at_utc =
                                     (SELECT max(checked_at_utc) FROM ops.quality_checks x
                                      WHERE x.dataset = q.dataset)
                               ORDER BY q.passed, q.severity, q.dataset, q.check_name""").fetchall()
        s = conn.execute("""
            SELECT (SELECT count(*) FROM core.flights WHERE is_simulated),
                   (SELECT count(*) FROM core.flight_events),
                   (SELECT count(*) FROM core.gates),
                   (SELECT count(*) FROM core.aircraft WHERE registration LIKE 'SIM-%%'),
                   (SELECT count(*) FROM core.passengers),
                   (SELECT count(*) FROM core.bookings),
                   (SELECT count(*) FROM core.complaints),
                   (SELECT count(*) FROM core.alerts),
                   (SELECT count(*) FROM core.flight_weather)""").fetchone()
        status = conn.execute("""SELECT status_code, count(*) FROM core.flights WHERE is_simulated
                                 GROUP BY 1 ORDER BY 2 DESC""").fetchall()
    print("\n=============== SIMULATION REPORT ===============")
    print(f"flights {s[0]:,} | events {s[1]:,} | gates {s[2]:,} | aircraft {s[3]:,}")
    print(f"passengers {s[4]:,} | bookings {s[5]:,} | complaints {s[6]:,} | alerts {s[7]:,} | weather links {s[8]:,}")
    print("flight status now: " + ", ".join(f"{st} {n:,}" for st, n in status))
    for ds, passed, sev, name, detail in rows:
        mark = "PASS" if passed else ("FAIL" if sev == "ERROR" else "WARN")
        print(f"{mark:4}  [{ds}] {name}  ->  {detail}")
    errors = [r for r in rows if not r[1] and r[2] == "ERROR"]
    warns = [r for r in rows if not r[1] and r[2] == "WARNING"]
    print("=================================================")
    print(f"{len(rows) - len(errors) - len(warns)} passed, {len(warns)} warnings, {len(errors)} errors")
    if errors:
        sys.exit("Simulation FAILED: ERROR-level checks did not pass")


def main(args):
    n = config.FLIGHTS_PER_DAY
    if "--flights" in args:
        n = int(args[args.index("--flights") + 1])

    if "tick" in args:
        tick()
        return
    if "live" in args:
        log.info("Live mode: moving the clock every %ss (Ctrl+C to stop)", config.LIVE_TICK_SECONDS)
        try:
            while True:
                tick()
                time.sleep(config.LIVE_TICK_SECONDS)
        except KeyboardInterrupt:
            log.info("Live mode stopped")
        return

    t0 = time.time()
    log.info("===== [1/7] SQL: tables, rules (triggers) and engine =====")
    setup()
    if "--reset" in args:
        reset()

    log.info("===== [2/7] Network: terminals, gates, routes, BTS profile =====")
    with pipeline_step("simulation", "build_network"):
        log.info("Network: %s", json.dumps(sql_value("SELECT sim.build_network()")))

    log.info("===== [3/7] Passengers =====")
    have = sql_value("SELECT count(*) FROM core.passengers")
    if have < config.PASSENGERS:
        with pipeline_step("simulation", "generate_passengers") as run:
            run["rows_out"] = sql_value("SELECT sim.generate_passengers(%s)", config.PASSENGERS - have)
    log.info("Passengers: %s", f"{sql_value('SELECT count(*) FROM core.passengers'):,}")
    analyze()

    log.info("===== [4/7] Aircraft + bookings for existing flights =====")
    while True:                       # batches of 300 flights, statistics refreshed in between
        with pipeline_step("simulation", "backfill") as run:
            res = sql_value("SELECT sim.backfill(300)")
            run["rows_out"] = res["bookings_created"]
        analyze()
        log.info("Backfill: %s", json.dumps(res))
        if res["remaining"] == 0 or (res["aircraft_assigned"] == 0 and res["flights_booked"] == 0):
            break
    log.info("Alerts for older flights: %s", sql_value("SELECT sim.backfill_alerts()"))

    today = datetime.now(timezone.utc).date()
    log.info("===== [5/7] Flights for %s and %s (%s per day) =====", today, today + timedelta(days=1), f"{n:,}")
    for day in (today, today + timedelta(days=1)):
        missing = n - sql_value("SELECT count(*) FROM core.flights WHERE is_simulated AND flight_date = %s", day)
        created = 0
        while missing > 0:            # batches of 500, refreshing table statistics in between
            batch = min(500, missing)
            with pipeline_step("simulation", "generate_flights") as run:
                made = sql_value("SELECT sim.generate_flights(%s, %s)", day, batch)
                run["rows_out"] = made
            created += made
            missing -= batch
            analyze()
            if made == 0:
                break
        log.info("%s: %s new flights", day, f"{created:,}")

    log.info("===== [6/7] Replay the clock up to now (5-minute steps) =====")
    with pipeline_step("simulation", "fast_forward"):
        start = datetime.combine(today, datetime.min.time(), timezone.utc) - timedelta(hours=14)
        res = sql_value("SELECT sim.fast_forward(%s, now(), interval '5 minutes')", start)
    log.info("Replay: %s", json.dumps(res))

    log.info("===== [7/7] Quality checks =====")
    quality_report()
    print(f"Simulation ready ({time.time() - t0:.0f}s). Keep it moving with:  python run_simulation.py live")


if __name__ == "__main__":
    main(sys.argv[1:])
