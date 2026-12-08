"""Part 6 tests: every screen of the dashboard opens without an error, and every query runs.
    python -m pytest -v tests
"""
import sys
from pathlib import Path

import pytest
from streamlit.testing.v1 import AppTest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import config  # noqa: E402
from db import connect  # noqa: E402

PAGES = ["Overview", "Airport Network", "Flight Board", "Aviation Weather",
         "Flight Analytics", "Pipeline & Data Quality"]


@pytest.mark.parametrize("page", PAGES)
@pytest.mark.parametrize("source", ["Real (BTS)", "Simulated", "All"])
def test_page_opens(page, source):
    at = AppTest.from_file(str(ROOT / "app.py"), default_timeout=120).run()
    at.sidebar.radio[0].set_value(page)
    at.sidebar.radio[1].set_value(source)
    at.run()
    assert not at.exception, at.exception
    assert at.title[0].value


def queries():
    import re
    text = (config.SQL_DIR / "dashboard_queries.sql").read_text(encoding="utf-8")
    parts = re.split(r"^-- name:\s*(\w+)\s*$", text, flags=re.M)
    return {parts[i]: parts[i + 1].strip().rstrip(";") for i in range(1, len(parts), 2)}


@pytest.mark.parametrize("name", sorted(queries()))
def test_query_runs(name):
    params = {"source": "ALL", "airport": "ALL", "status": "ALL"}
    if name == "weather_history":
        params["airport"] = "CAI"
    with connect() as conn:
        conn.execute(queries()[name], params)


def test_numbers_match_the_marts():
    with connect() as conn:
        mart = conn.execute("SELECT count(*) FROM analytics_marts.fct_flights WHERE data_source='BTS'").fetchone()[0]
        kpi = conn.execute(queries()["kpis"], {"source": "BTS"}).fetchone()[0]
    assert mart == kpi
