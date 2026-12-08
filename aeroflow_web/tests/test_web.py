"""Part 6 website tests:   python -m pytest -v tests
Every data endpoint answers, the numbers match the analytics marts, and the
roles behave exactly like the REST API (public / analyst / operator / owner)."""
import sys
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import server  # noqa: E402

client = TestClient(server.app)
PASSWORDS = {"owner@aeroflow.local": "Owner#2026", "ops1@aeroflow.local": "Operator#2026",
             "analyst@aeroflow.local": "Analyst#2026"}


def login(email):
    r = client.post("/api/auth/login", json={"email": email, "password": PASSWORDS[email]})
    assert r.status_code == 200, r.text
    return {"Authorization": "Bearer " + r.json()["token"]}


def test_home_page_and_assets():
    assert client.get("/").status_code == 200
    for f in ("app.js", "app.css", "i18n.js", "vendor/chart.umd.min.js", "vendor/d3.min.js",
              "vendor/topojson-client.min.js", "data/countries-110m.json"):
        assert client.get("/static/" + f).status_code == 200, f


@pytest.mark.parametrize("path", ["/data/hero", "/data/overview?source=BTS", "/data/overview?source=SIMULATOR",
                                  "/data/overview?source=ALL", "/data/network", "/data/hubs", "/data/board/CAI",
                                  "/data/weather", "/data/weather/CAI", "/data/analytics", "/data/quality"])
def test_data_endpoints(path):
    r = client.get(path)
    assert r.status_code == 200
    assert r.json() not in ({}, [])


def test_bad_input_is_rejected():
    assert client.get("/data/overview?source=XYZ").status_code == 400
    assert client.get("/data/board/CAIRO").status_code == 400


def test_numbers_match_the_marts():
    hero = client.get("/data/hero").json()
    kpis = client.get("/data/overview?source=BTS").json()["kpis"]
    assert hero["airports"] == 1150 and hero["real_flights"] == kpis["flights"]
    assert kpis["on_time"] + kpis["delayed"] + kpis["cancelled"] == kpis["flights"]


def test_public_visitor_cannot_see_passengers():
    assert client.get("/api/passengers").status_code in (401, 403)


def test_analyst_sees_masked_data_and_cannot_run_storm():
    h = login("analyst@aeroflow.local")
    p = client.get("/api/passengers?limit=5", headers=h).json()
    assert all("***" in x["email"] for x in p)
    assert client.post("/api/simulation/storm/CAI", headers=h).status_code == 403


def test_owner_sees_full_data():
    h = login("owner@aeroflow.local")
    p = client.get("/api/passengers?limit=5", headers=h).json()
    assert all("***" not in x["email"] for x in p)


def test_operator_can_run_storm():
    h = login("ops1@aeroflow.local")
    r = client.post("/api/simulation/storm/CAI?hours=1&minutes=30", headers=h)
    assert r.status_code == 200 and "flights_delayed" in r.json()
