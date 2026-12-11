"""AeroFlow website: public site + operations center, served from the Data Lake through Hive."""
import base64
import json
import threading
import time
from datetime import date, datetime
from decimal import Decimal
from pathlib import Path

import uvicorn
from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel
from kafka import KafkaProducer
from pyhive import hive

HERE = Path(__file__).resolve().parent
REFRESH_SECONDS = 600
SIM_AIRPORTS = ["ATL", "DFW", "DEN", "ORD", "LAX", "JFK", "LAS", "MCO", "MIA", "CLT", "SEA", "PHX", "SFO", "BOS"]

app = FastAPI(title="AeroFlow Website", docs_url="/site-docs", redoc_url=None)
cache = {}


# ------------------------------------------------------------------ Hive
def plain(v):
    if isinstance(v, Decimal):
        return float(v)
    if isinstance(v, (datetime, date)):
        return v.isoformat()
    return v


def query(sql):
    conn = hive.connect(host="hive", port=10000, username="hive")
    try:
        cur = conn.cursor()
        cur.execute(sql)
        cols = [c[0].split(".")[-1] for c in cur.description]
        return [{c: plain(v) for c, v in zip(cols, row)} for row in cur.fetchall()]
    finally:
        conn.close()


def safe(sql):
    try:
        return query(sql)
    except Exception as err:
        print(f"[hive] {str(err).splitlines()[0][:200]}", flush=True)
        return []


# ------------------------------------------------------------------ data builders
def build_airports():
    rows = safe("select airport_iata, airport_icao, airport_name, city, country, latitude, longitude from aeroflow.airports")
    return {r["airport_iata"]: r for r in rows}


def build_hero(ap):
    one = lambda sql: (safe(sql) or [{"n": 0}])[0]["n"]
    checks = build_quality_rows()
    return {
        "airports": len(ap),
        "countries": len({a["country"] for a in ap.values() if a.get("country")}),
        "real_flights": one("select count(*) n from analytics.fct_flights"),
        "simulated_flights": one("select count(distinct flight_id) n from analytics.fct_flight_events"),
        "passengers": one("select count(*) n from analytics.dim_passenger"),
        "events": one("select count(*) n from analytics.fct_flight_events"),
        "weather": one("select count(*) n from aeroflow.weather"),
        "checks": len(checks),
        "checks_passed": sum(1 for c in checks if c["passed"]),
        "sim_clock": (safe("select max(event_time) t from analytics.fct_flight_events") or [{"t": None}])[0]["t"],
    }


def build_boards(ap):
    rows = safe("""
        select l.flight_id, l.airline, l.origin, l.destination, l.event_type as status,
               coalesce(l.dep_delay_min, 0) as delay_min,
               date_format(s.sched, 'HH:mm') as sched_local,
               from_unixtime(unix_timestamp(s.sched) + coalesce(l.dep_delay_min, 0) * 60, 'HH:mm') as expected_local,
               s.sched, s.gate
        from (select e.*, row_number() over (partition by flight_id order by event_time desc) as rn
              from analytics.fct_flight_events e) l
        join (select flight_id, min(event_time) as sched, max(gate) as gate
              from analytics.fct_flight_events group by flight_id) s
          on s.flight_id = l.flight_id
        where l.rn = 1
        order by s.sched desc
        limit 3000""")
    boards = {}
    for code in SIM_AIRPORTS:
        out = []
        for r in rows:
            if code not in (r["origin"], r["destination"]):
                continue
            dep = r["origin"] == code
            other = r["destination"] if dep else r["origin"]
            out.append({"direction": "DEP" if dep else "ARR", "flight": r["flight_id"].split("-")[0],
                        "airline": r["airline"], "other_iata": other,
                        "other_city": ap.get(other, {}).get("city", other),
                        "sched_local": r["sched_local"], "expected_local": r["expected_local"],
                        "gate": r["gate"] if dep else None, "status": r["status"], "delay_min": r["delay_min"]})
        boards[code] = out[:120]
    return boards


def build_network(ap):
    perf = {p["airport_iata"]: p for p in
            safe("select airport_iata, flights, delayed_pct from analytics.mart_airport_performance")}
    airports = []
    for code, a in ap.items():
        if a.get("latitude") is None or a.get("longitude") is None:
            continue
        p = perf.get(code)
        airports.append({"airport_id": code, "iata_code": code,
                         "airport_name": a["airport_name"], "city": a["city"], "country_name": a["country"],
                         "continent": None, "latitude": a["latitude"], "longitude": a["longitude"],
                         "is_hub": code in SIM_AIRPORTS, "timezone": "UTC",
                         "departures": p["flights"] if p else 0,
                         "on_time_pct": round(100 - (p["delayed_pct"] or 0), 1) if p else None})
    routes = safe("""
        select concat(origin, '-', destination) as route_code, avg(distance_miles) as distance,
               count(*) as flights,
               round(100 * avg(case when status = 'DELAYED' then 1 else 0 end), 1) as delayed_pct,
               round(avg(arr_delay_min), 1) as avg_arr_delay_min
        from aeroflow.flights
        group by origin, destination
        order by flights desc
        limit 15""")
    for r in routes:
        d = r.pop("distance") or 0
        r["haul_type"] = "SHORT" if d < 700 else "MEDIUM" if d < 3000 else "LONG"
    n_routes = (safe("select count(*) n from (select distinct origin, destination from analytics.fct_flights) r")
                or [{"n": 0}])[0]["n"]
    summary = {"airports": len(airports), "countries": len({a["country_name"] for a in airports}),
               "hubs": len(SIM_AIRPORTS), "routes": n_routes}
    return {"summary": summary, "airports": airports, "routes": routes}


def build_weather(ap):
    rows = safe("""
        select w.airport_icao, w.observed_at as obs_time_utc, w.temp_c, w.wind_kt as wind_speed_kt,
               w.flight_category, w.wind_dir_deg, w.visibility_sm, w.pressure_hpa, w.cloud_cover, w.raw_metar
        from aeroflow.weather w
        join aeroflow.airports a on a.airport_icao = w.airport_icao
        join (select distinct origin from analytics.fct_flights) f on f.origin = a.airport_iata
        order by obs_time_utc""")
    icao_to_iata = {a["airport_icao"]: k for k, a in ap.items() if a.get("airport_icao")}
    history, latest = {}, {}
    for r in rows:
        iata = icao_to_iata.get(r["airport_icao"])
        if not iata:
            continue
        history.setdefault(iata, []).append({k: r[k] for k in ("obs_time_utc", "temp_c", "wind_speed_kt",
                                                               "visibility_sm", "flight_category")})
        a = ap[iata]
        latest[iata] = {"iata_code": iata, "airport_name": a["airport_name"], "city": a["city"],
                        "country_code": a["country"], "latitude": a["latitude"], "longitude": a["longitude"],
                        "obs_time_utc": r["obs_time_utc"], "temp_c": r["temp_c"],
                        "wind_speed_kt": r["wind_speed_kt"], "wind_dir_deg": r["wind_dir_deg"],
                        "visibility_sm": r["visibility_sm"], "pressure_hpa": r["pressure_hpa"],
                        "cloud_cover": r["cloud_cover"], "flight_category": r["flight_category"],
                        "raw_metar": r["raw_metar"]}
    return list(latest.values()), history


def build_overview():
    k = (safe("""
        select count(*) as flights,
               sum(case when status = 'ON_TIME' then 1 else 0 end) as on_time,
               sum(case when status in ('DELAYED', 'DIVERTED') then 1 else 0 end) as delayed,
               sum(case when is_cancelled then 1 else 0 end) as cancelled,
               count(distinct origin) as airports,
               round(avg(case when not is_cancelled then dep_delay_min end), 1) as avg_delay
        from analytics.fct_flights""") or [{}])[0]
    trend = safe("select cast(date_day as string) as date_day, flights, delayed as delayed_15, cancelled "
                 "from analytics.mart_daily_trend order by date_day")
    mix = [{"status": "On time", "flights": k.get("on_time", 0)},
           {"status": "Delayed", "flights": k.get("delayed", 0)},
           {"status": "Cancelled", "flights": k.get("cancelled", 0)}]
    return {"kpis": k, "trend": trend, "mix": mix}


def build_analytics():
    airlines = safe("""
        select airline as airline_iata, airline as airline_name, flights, on_time_pct,
               round(100 * cancelled / flights, 2) as cancel_pct, avg_arr_delay_min
        from analytics.mart_airline_performance order by flights desc limit 15""")
    hours = safe("""
        select hour(scheduled_departure) as hour_utc,
               round(100 * avg(case when status = 'DELAYED' then 1 else 0 end), 1) as delayed_pct,
               count(*) as flights
        from aeroflow.flights where not is_cancelled and scheduled_departure is not null
        group by hour(scheduled_departure) order by hour_utc""")
    worst = safe("""
        select airport_iata, airport_name, flights as departures, round(100 - delayed_pct, 1) as on_time_pct
        from analytics.mart_airport_performance where flights >= 300
        order by delayed_pct desc limit 10""")
    complaints = safe("""
        select category as category_name, sum(complaints) as complaints, cast(null as double) as avg_sentiment
        from analytics.mart_complaints_summary group by category order by complaints desc""")
    causes = [{"cause": c["category_name"], "cancellations": c["complaints"]}
              for c in complaints if c["category_name"] in ("CANCELLATION", "DELAY")]
    history = safe("""
        select flight_id as flight_number, count(*) as versions, count(*) - 1 as status_changes,
               0 as gate_changes, count(distinct dep_delay_min) - 1 as delay_changes,
               max(case when rn = 1 then event_type end) as current_status,
               concat_ws(' > ', collect_list(event_type)) as status_path
        from (select flight_id, event_type, dep_delay_min,
                     row_number() over (partition by flight_id order by event_time desc) as rn
              from analytics.fct_flight_events
              distribute by flight_id sort by flight_id, event_time) e
        group by flight_id
        order by versions desc, delay_changes desc
        limit 15""")
    return {"causes": causes, "airlines": airlines, "hours": hours, "worst": worst,
            "complaints": complaints, "history": history}


def build_quality_rows():
    return safe("""
        select pipeline, check_name, passed, cast(run_at as string) as run_at
        from aeroflow.quality_checks
        where run_at = (select max(run_at) from aeroflow.quality_checks)""")


def build_alerts(ap):
    rows = safe("""
        select cast(window_end as string) as created_at_utc, airport_iata, departures, delayed
        from aeroflow.airport_delay_15m
        where departures >= 10 and delayed / departures >= 0.4
        order by created_at_utc desc
        limit 60""")
    out = []
    for i, r in enumerate(rows):
        share = round(100 * r["delayed"] / r["departures"])
        out.append({"alert_id": f"A{i + 1:04d}", "created_at_utc": r["created_at_utc"],
                    "severity": "CRITICAL" if share >= 50 else "WARNING", "alert_type": "DELAY_SPIKE",
                    "airport": r["airport_iata"],
                    "message": f"{ap.get(r['airport_iata'], {}).get('airport_name', r['airport_iata'])}: "
                               f"{r['delayed']} of {r['departures']} departures delayed ({share}%) in 15 minutes",
                    "acknowledged_at_utc": ACKED.get(f"A{i + 1:04d}")})
    return out


def build_quality(alerts):
    checks = build_quality_rows()
    summary = {}
    for c in checks:
        s = summary.setdefault(c["pipeline"], {"dataset": c["pipeline"], "checks": 0, "passed": 0,
                                               "errors": 0, "warnings": 0, "last_checked": c["run_at"]})
        s["checks"] += 1
        s["passed"] += 1 if c["passed"] else 0
        s["errors"] += 0 if c["passed"] else 1
    failures = [{"dataset": c["pipeline"], "check_name": c["check_name"], "severity": "ERROR",
                 "detail": "", "checked_at_utc": c["run_at"]} for c in checks if not c["passed"]]
    count = lambda sql: (safe(sql) or [{"n": 0}])[0]["n"]
    rows = [
        {"dataset": "Real BTS flights (batch)", "rows": count("select count(*) n from analytics.fct_flights")},
        {"dataset": "Weather observations (batch)", "rows": count("select count(*) n from aeroflow.weather")},
        {"dataset": "Airports (batch)", "rows": count("select count(*) n from aeroflow.airports")},
        {"dataset": "Flight events (streaming)", "rows": count("select count(*) n from analytics.fct_flight_events")},
        {"dataset": "Bookings (streaming)", "rows": count("select count(*) n from analytics.fct_bookings")},
        {"dataset": "Complaints (streaming)", "rows": count("select count(*) n from analytics.fct_complaints")},
        {"dataset": "Passengers (dbt)", "rows": count("select count(*) n from analytics.dim_passenger")},
    ]
    last = checks[0]["run_at"] if checks else None
    pipelines = [{"pipeline_name": name, "task_name": task, "status": "SUCCESS" if checks else "UNKNOWN",
                  "started_at_utc": last, "finished_at_utc": last, "rows_in": None, "rows_out": None, "seconds": None}
                 for name, task in [("batch", "Python ingest > Spark batch"),
                                    ("streaming", "Producer > Kafka > Spark Streaming"),
                                    ("quality", "Spark quality checks"), ("analytics", "dbt build on Hive")]]
    return {"summary": list(summary.values()), "pipelines": pipelines, "failures": failures,
            "rows": [r for r in rows if r["rows"]], "lag": [], "alerts": alerts[:20]}


def build_passengers():
    return safe("select passenger_id, loyalty_tier, bookings from analytics.dim_passenger "
                "order by bookings desc limit 500")


def build_complaints():
    return safe("""
        select cast(created_at as string) as created_at_utc, flight_id as flight, category,
               complaint_id
        from analytics.fct_complaints order by created_at_utc desc limit 60""")


ACKED = {}


def refresh():
    started = time.time()
    ap = build_airports()
    hubs = [{"iata_code": c, "city": ap.get(c, {}).get("city", c), "country_code": ap.get(c, {}).get("country")}
            for c in SIM_AIRPORTS]
    weather, weather_history = build_weather(ap)
    alerts = build_alerts(ap)
    data = {"hero": build_hero(ap), "hubs": sorted(hubs, key=lambda h: h["city"]), "boards": build_boards(ap),
            "network": build_network(ap), "weather": weather, "weather_history": weather_history,
            "overview": build_overview(), "analytics": build_analytics(), "alerts": alerts,
            "quality": build_quality(alerts), "passengers": build_passengers(), "complaints": build_complaints()}
    cache.update(data)
    print(f"[cache] refreshed in {time.time() - started:.0f}s", flush=True)


def refresher():
    while True:
        try:
            refresh()
        except Exception as err:
            print(f"[cache] refresh failed: {err}", flush=True)
        time.sleep(REFRESH_SECONDS)


def get(key, default=None):
    if key not in cache:
        raise HTTPException(503, "Data is still loading from Hive, try again in a minute")
    return cache.get(key, default)


# ------------------------------------------------------------------ website data
@app.get("/data/hero")
def hero():
    return get("hero")


@app.get("/data/overview")
def overview(source: str = "BTS"):
    return get("overview")


@app.get("/data/network")
def network(source: str = "BTS"):
    return get("network")


@app.get("/data/hubs")
def hubs():
    return get("hubs")


@app.get("/data/board/{airport}")
def board(airport: str):
    return get("boards").get(airport.upper(), [])


@app.get("/data/weather")
def weather():
    return get("weather")


@app.get("/data/weather/{airport}")
def weather_history(airport: str):
    return get("weather_history").get(airport.upper(), [])


@app.get("/data/analytics")
def analytics(source: str = "BTS"):
    return get("analytics")


@app.get("/data/quality")
def quality():
    return get("quality")


# ------------------------------------------------------------------ operations center
USERS = {
    "owner@aeroflow.local": {"full_name": "Platform Owner", "role_name": "OWNER", "permissions": ["*"]},
    "ops1@aeroflow.local": {"full_name": "Operations Agent", "role_name": "OPERATOR",
                            "permissions": ["alerts:read", "alerts:write", "passengers:read",
                                            "complaints:read", "simulation:run"]},
    "analyst@aeroflow.local": {"full_name": "Data Analyst", "role_name": "ANALYST",
                               "permissions": ["alerts:read", "complaints:read"]},
}
PASSWORD = "aeroflow"


class Login(BaseModel):
    email: str
    password: str


def user_from(authorization):
    try:
        email = base64.b64decode((authorization or "").split(" ")[1]).decode()
        return email, USERS[email]
    except Exception:
        raise HTTPException(401, "Please log in")


def need(authorization, permission):
    email, user = user_from(authorization)
    if "*" not in user["permissions"] and permission not in user["permissions"]:
        raise HTTPException(403, "Not allowed for this role")
    return email, user


@app.post("/api/auth/login")
def login(body: Login):
    if body.email not in USERS or body.password != PASSWORD:
        raise HTTPException(401, "Wrong email or password")
    return {"token": base64.b64encode(body.email.encode()).decode()}


@app.get("/api/auth/me")
def me(authorization: str = Header(None)):
    email, user = user_from(authorization)
    return {"email": email, **user}


@app.get("/api/alerts")
def alerts(open_only: bool = False, limit: int = 60, authorization: str = Header(None)):
    need(authorization, "alerts:read")
    rows = [{**a, "acknowledged_at_utc": ACKED.get(a["alert_id"])} for a in get("alerts")]
    return rows[:limit]


@app.post("/api/alerts/{alert_id}/ack")
def ack(alert_id: str, authorization: str = Header(None)):
    need(authorization, "alerts:write")
    ACKED[alert_id] = datetime.utcnow().isoformat()
    return {"alert_id": alert_id, "acknowledged_at_utc": ACKED[alert_id]}


@app.get("/api/passengers")
def passengers(limit: int = 60, tier: str = "", authorization: str = Header(None)):
    _, user = need(authorization, "passengers:read")
    full = "*" in user["permissions"]
    rows = []
    for p in get("passengers"):
        t = "BASIC" if p["loyalty_tier"] == "NONE" else p["loyalty_tier"]
        if tier and t != tier:
            continue
        pid = p["passenger_id"]
        rows.append({"first_name": pid, "last_name": "", "gender": "", "nationality": "",
                     "tier_name": t, "loyalty_points": p["bookings"] * 250,
                     "email": f"{pid.lower()}@mail.example" if full else f"{pid[:2].lower()}***@***"})
    return rows[:limit]


@app.get("/api/complaints")
def complaints(limit: int = 60, authorization: str = Header(None)):
    need(authorization, "complaints:read")
    texts = {"DELAY": "Flight delayed", "CANCELLATION": "Flight cancelled",
             "BAGGAGE": "Baggage issue", "SERVICE": "Service on board"}
    return [{**c, "priority": "HIGH" if c["category"] in ("DELAY", "CANCELLATION") else "NORMAL",
             "status": "OPEN", "sentiment_score": None, "complaint_text": texts.get(c["category"], "")}
            for c in get("complaints")][:limit]


def send_command(command):
    producer = KafkaProducer(bootstrap_servers="kafka:9092", value_serializer=lambda v: json.dumps(v).encode())
    producer.send("control", command)
    producer.flush()
    producer.close()


@app.post("/api/simulation/storm/{airport}")
def storm(airport: str, authorization: str = Header(None)):
    need(authorization, "simulation:run")
    airport = airport.upper()
    send_command({"action": "storm", "airport": airport})
    expected = sum(1 for r in cache.get("boards", {}).get(airport, []) if r["direction"] == "DEP")
    return {"airport": airport, "flights_delayed": expected, "minutes": 10}


@app.post("/api/simulation/tick")
def tick(authorization: str = Header(None)):
    need(authorization, "simulation:run")
    send_command({"action": "rush"})
    return {"extra_flights": 30}


# ------------------------------------------------------------------ files
app.mount("/static", StaticFiles(directory=HERE / "static"), name="static")


@app.get("/", include_in_schema=False)
def index():
    return FileResponse(HERE / "static" / "index.html")


if __name__ == "__main__":
    threading.Thread(target=refresher, daemon=True).start()
    print("AeroFlow website: http://localhost:8050", flush=True)
    uvicorn.run(app, host="0.0.0.0", port=8050, log_level="warning")
