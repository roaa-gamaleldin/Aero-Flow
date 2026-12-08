"""
AeroFlow - Part 6: the website (public site + operations center) and its data API.

    python server.py            -> http://localhost:8050

* /            the website (static/index.html, Arabic + English)
* /data/...    read-only analytics for the website (SQL in sql/web_queries.sql)
* /api/...     Part 2's REST API (login, passengers, complaints, alerts, storm ...),
               mounted as-is, so the website uses exactly the same users and permissions.
"""
import re
import sys
from datetime import date, datetime
from decimal import Decimal
from pathlib import Path

import uvicorn
from fastapi import FastAPI, HTTPException
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles

HERE = Path(__file__).resolve().parent
SIM_DIR = HERE.parent / "aeroflow_sim"          # Part 2 (its db.py reads Part 2's .env)
sys.path.insert(0, str(SIM_DIR))
from db import connect  # noqa: E402
from api.main import app as operations_api  # noqa: E402

TEXT = (HERE / "sql" / "web_queries.sql").read_text(encoding="utf-8")
_parts = re.split(r"^-- name:\s*(\w+)\s*$", TEXT, flags=re.M)
QUERIES = {_parts[i]: _parts[i + 1].strip().rstrip(";") for i in range(1, len(_parts), 2)}
SOURCES = {"BTS", "SIMULATOR", "ALL"}

app = FastAPI(title="AeroFlow Website", docs_url="/site-docs", redoc_url=None)


def plain(v):
    if isinstance(v, Decimal):
        return float(v)
    if isinstance(v, (datetime, date)):
        return v.isoformat()
    return v


def query(name, **params):
    """Run one named SQL query; a missing table (part not run yet) gives an empty list."""
    try:
        with connect() as conn:
            cur = conn.execute(QUERIES[name], params or None)
            cols = [c.name for c in cur.description]
            return [{c: plain(v) for c, v in zip(cols, row)} for row in cur.fetchall()]
    except Exception as err:
        print(f"[data] {name}: {str(err).splitlines()[0]}")
        return []


def src(source):
    source = (source or "BTS").upper()
    if source not in SOURCES:
        raise HTTPException(400, "source must be BTS, SIMULATOR or ALL")
    return source


def iata(code):
    code = (code or "").upper()
    if not re.fullmatch(r"[A-Z0-9]{3}", code):
        raise HTTPException(400, "airport must be a 3-letter IATA code")
    return code


# ------------------------------------------------------------------ data for the pages
@app.get("/data/hero")
def hero():
    rows = query("hero")
    return rows[0] if rows else {}


@app.get("/data/overview")
def overview(source: str = "BTS"):
    s = src(source)
    k = query("kpis", source=s)
    return {"kpis": k[0] if k else {}, "trend": query("daily_trend", source=s),
            "mix": query("status_mix", source=s)}


@app.get("/data/network")
def network(source: str = "BTS"):
    s = src(source)
    summary = query("network_summary")
    return {"summary": summary[0] if summary else {}, "airports": query("airports_map", source=s),
            "routes": query("top_routes", source=s)}


@app.get("/data/hubs")
def hubs():
    return query("hub_list")


@app.get("/data/board/{airport}")
def board(airport: str):
    return query("board_split", airport=iata(airport))


@app.get("/data/weather")
def weather():
    return query("weather_latest")


@app.get("/data/weather/{airport}")
def weather_history(airport: str):
    return query("weather_history", airport=iata(airport))


@app.get("/data/analytics")
def analytics(source: str = "BTS"):
    s = src(source)
    return {"causes": query("cancellation_causes", source=s), "airlines": query("airline_ranking", source=s),
            "hours": query("delay_by_hour", source=s), "worst": query("worst_airports", source=s),
            "complaints": query("complaints"), "history": query("flight_history")}


@app.get("/data/quality")
def quality():
    return {"summary": query("quality_summary"), "pipelines": query("pipeline_status"),
            "failures": query("quality_failures"), "rows": query("row_counts"),
            "lag": query("stream_lag"), "alerts": query("recent_alerts")}


# ------------------------------------------------------------------ Part 2 API + website files
app.mount("/api", operations_api)
app.mount("/static", StaticFiles(directory=HERE / "static"), name="static")


@app.get("/", include_in_schema=False)
def index():
    return FileResponse(HERE / "static" / "index.html")


if __name__ == "__main__":
    print("AeroFlow website: http://localhost:8050   (Ctrl+C to stop)")
    uvicorn.run(app, host="127.0.0.1", port=8050, log_level="warning")
