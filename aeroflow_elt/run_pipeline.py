"""
AeroFlow - run the whole ingestion pipeline (ELT) with one command.

    python run_pipeline.py            # everything, in order
    python run_pipeline.py weather    # only refresh weather (run this hourly)
    python run_pipeline.py --reset    # DROP all project schemas first, then everything

Order:  setup -> E01 reference -> T airports -> E02 BTS -> T flights
        -> E03 weather -> T weather -> quality checks
Every step is logged in ops.pipeline_runs; the run stops on the first failure
or if any ERROR-level quality check fails.
"""
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from db import connect, log, pipeline_step, run_sql_file
from extract import e01_reference, e02_bts, e03_weather


def sql_step(name):
    with pipeline_step("ingestion", f"sql/{name}"), connect() as conn:
        run_sql_file(conn, name)


STEPS_ALL = [
    ("SQL   create schemas and tables", lambda: sql_step("00_setup.sql")),
    ("E+L   reference data -> raw",     e01_reference.main),
    ("T     countries + airports",      lambda: sql_step("10_countries_airports.sql")),
    ("E+L   BTS flights -> raw",        e02_bts.main),
    ("T     airlines, routes, flights", lambda: sql_step("20_flights.sql")),
    ("E+L   weather -> raw",            e03_weather.main),
    ("T     weather",                   lambda: sql_step("30_weather.sql")),
    ("SQL   quality checks",            lambda: sql_step("40_quality_checks.sql")),
]
STEPS_WEATHER = [STEPS_ALL[0], STEPS_ALL[5], STEPS_ALL[6], STEPS_ALL[7]]


def reset():
    with connect(autocommit=True) as conn:
        for schema in ("staging", "core", "raw", "ops"):
            conn.execute(f"DROP SCHEMA IF EXISTS {schema} CASCADE")
    log.info("All project schemas dropped")


def main(args):
    if "--reset" in args:
        reset()
    steps = STEPS_WEATHER if "weather" in args else STEPS_ALL
    t_start = time.time()
    for i, (title, fn) in enumerate(steps, 1):
        log.info("===== [%d/%d] %s =====", i, len(steps), title)
        fn()

    with connect() as conn:
        rows = conn.execute("""SELECT passed, severity, dataset, check_name, detail
                               FROM ops.latest_quality_checks""").fetchall()
    errors = [r for r in rows if not r[0] and r[1] == "ERROR"]
    warnings = [r for r in rows if not r[0] and r[1] == "WARNING"]
    print("\n================ QUALITY REPORT ================")
    for passed, sev, ds, name, detail in rows:
        mark = "PASS" if passed else ("FAIL" if sev == "ERROR" else "WARN")
        print(f"{mark:4}  [{ds}] {name}  ->  {detail}")
    print("================================================")
    print(f"{len(rows) - len(errors) - len(warnings)} passed, {len(warnings)} warnings, "
          f"{len(errors)} errors   ({time.time() - t_start:.0f}s)")
    if errors:
        sys.exit("Pipeline FAILED: ERROR-level quality checks did not pass")
    print("Pipeline finished successfully.")


if __name__ == "__main__":
    main(sys.argv[1:])
