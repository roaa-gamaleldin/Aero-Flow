"""
AeroFlow - Part 2: REST API over the SQL simulation.
The API contains NO business logic: each endpoint checks the caller's
permission (core.user_can in SQL) and then reads a table or calls a sim.*
function. Every rule is enforced by PostgreSQL itself.

Run:   python -m uvicorn api.main:app --reload
Docs:  http://127.0.0.1:8000/docs
Login: POST /auth/login -> copy the token -> "Authorize" button in /docs
       Without a token you are a PUBLIC visitor (airport-website view).
"""
import sys
from datetime import date, datetime
from pathlib import Path
from typing import Optional
from uuid import UUID

import psycopg
from fastapi import Depends, FastAPI, Header, HTTPException, Query
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from db import connect  # noqa: E402

app = FastAPI(title="AeroFlow Operations & Simulation API", version="2.0",
              description="Thin API over PostgreSQL. All rules and permissions live in the database.")
bearer = HTTPBearer(auto_error=False)
PUBLIC_PERMISSIONS = ["airports:read", "flights:read"]


# ------------------------------------------------------------------ helpers
def run(sql, params=None, one=False, user=None, source="API"):
    """Run SQL in one transaction; tag changes with source and user for events/audit."""
    try:
        with connect() as conn, conn.cursor(row_factory=dict_row) as cur:
            cur.execute("SELECT set_config('aeroflow.source', %s, true), "
                        "set_config('aeroflow.user_id', %s, true)",
                        (source, str(user["user_id"]) if user and user.get("user_id") else ""))
            cur.execute(sql, params)
            rows = cur.fetchall() if cur.description else []
            conn.commit()
    except (psycopg.errors.CheckViolation, psycopg.errors.ExclusionViolation,
            psycopg.errors.UniqueViolation, psycopg.errors.InsufficientPrivilege,
            psycopg.errors.ForeignKeyViolation, psycopg.errors.RaiseException) as err:
        raise HTTPException(status_code=409, detail=err.diag.message_primary or str(err))
    except psycopg.errors.InvalidPassword as err:
        raise HTTPException(status_code=401, detail=err.diag.message_primary)
    except psycopg.errors.NoDataFound as err:
        raise HTTPException(status_code=404, detail=err.diag.message_primary or str(err))
    if one:
        if not rows:
            raise HTTPException(status_code=404, detail="Not found")
        return rows[0]
    return rows


def current_user(cred: Optional[HTTPAuthorizationCredentials] = Depends(bearer)):
    if cred is None:
        return {"user_id": None, "full_name": "Visitor", "role_name": "PUBLIC",
                "permissions": PUBLIC_PERMISSIONS}
    rows = run("SELECT * FROM core.session_user_info(%s)", (cred.credentials,))
    if not rows:
        raise HTTPException(status_code=401, detail="Invalid or expired token - log in again")
    return rows[0]


def allowed(user, permission):
    p = user["permissions"]
    return "*" in p or permission in p


def need(permission):
    """Dependency: the caller must have this permission."""
    def check(user=Depends(current_user)):
        if not allowed(user, permission):
            raise HTTPException(status_code=403,
                                detail=f"Role {user['role_name']} has no permission '{permission}'")
        return user
    return check


FLIGHT_SELECT = """
    SELECT f.flight_id, al.iata_code || f.flight_number AS flight, al.airline_name,
           o.iata_code AS origin, o.city AS origin_city, d.iata_code AS destination, d.city AS destination_city,
           f.status_code AS status, f.sched_dep_utc, f.sched_arr_utc, f.actual_dep_utc, f.actual_arr_utc,
           f.sched_dep_local, f.sched_arr_local, o.timezone AS origin_timezone,
           f.dep_delay_min, f.arr_delay_min, f.cancellation_reason_code,
           t.terminal_code || '-' || g.gate_code AS gate, at.type_code AS aircraft_type,
           f.data_source, f.is_simulated
    FROM core.flights f
    JOIN core.airlines al USING (airline_id)
    JOIN core.routes r USING (route_id)
    JOIN core.airports o ON o.airport_id = r.origin_airport_id
    JOIN core.airports d ON d.airport_id = r.dest_airport_id
    LEFT JOIN core.aircraft ac ON ac.aircraft_id = f.aircraft_id
    LEFT JOIN core.aircraft_types at ON at.aircraft_type_id = ac.aircraft_type_id
    LEFT JOIN core.gate_assignments ga ON ga.flight_id = f.flight_id AND ga.is_active
    LEFT JOIN core.gates g ON g.gate_id = ga.gate_id
    LEFT JOIN core.terminals t ON t.terminal_id = g.terminal_id
"""


# ------------------------------------------------------------------ auth
class LoginIn(BaseModel):
    email: str
    password: str


@app.post("/auth/login", tags=["auth"])
def login(body: LoginIn):
    """Returns a token. In /docs press 'Authorize' and paste it."""
    return run("SELECT * FROM core.login(%s, %s)", (body.email, body.password), one=True)


@app.get("/auth/me", tags=["auth"])
def me(user=Depends(current_user)):
    return user


# ------------------------------------------------------------------ public (website view)
@app.get("/health", tags=["public"])
def health():
    return run("SELECT now() AS db_time, (SELECT count(*) FROM core.flights WHERE is_simulated) AS simulated_flights",
               one=True)


@app.get("/airports", tags=["public"])
def airports(country: Optional[str] = Query(None, min_length=2, max_length=2, description="e.g. EG"),
             hubs_only: bool = False, limit: int = Query(100, le=2000), user=Depends(need("airports:read"))):
    return run("""SELECT airport_id, iata_code, icao_code, airport_name, city, country_code,
                         latitude, longitude, timezone, is_hub
                  FROM core.airports
                  WHERE is_network AND (%(c)s::text IS NULL OR country_code = upper(%(c)s))
                    AND (NOT %(h)s OR is_hub)
                  ORDER BY is_hub DESC, iata_code LIMIT %(l)s""",
               {"c": country, "h": hubs_only, "l": limit})


@app.get("/flights", tags=["public"])
def flights(airport: Optional[str] = Query(None, description="IATA code, departures + arrivals"),
            status: Optional[str] = None, day: Optional[date] = None,
            simulated: Optional[bool] = True, limit: int = Query(100, le=1000),
            user=Depends(need("flights:read"))):
    return run(FLIGHT_SELECT + """
        WHERE (%(a)s::text IS NULL OR o.iata_code = upper(%(a)s) OR d.iata_code = upper(%(a)s))
          AND (%(s)s::text IS NULL OR f.status_code = upper(%(s)s))
          AND (%(d)s::date IS NULL OR f.flight_date = %(d)s)
          AND (%(sim)s::boolean IS NULL OR f.is_simulated = %(sim)s)
        ORDER BY f.sched_dep_utc LIMIT %(l)s""",
               {"a": airport, "s": status, "d": day, "sim": simulated, "l": limit})


@app.get("/flights/{flight_id}", tags=["public"])
def flight(flight_id: UUID, user=Depends(need("flights:read"))):
    return run(FLIGHT_SELECT + " WHERE f.flight_id = %s", (flight_id,), one=True)


# ------------------------------------------------------------------ operations (OPERATOR / OWNER)
class DelayIn(BaseModel):
    minutes: int = Field(gt=0, le=1440)
    reason: str = Field("CARRIER", description="CARRIER, WEATHER, NAS, SECURITY, LATE_AIRCRAFT")


class CancelIn(BaseModel):
    reason: str = "CARRIER"


class StatusIn(BaseModel):
    status: str = Field(description="e.g. BOARDING - must be an allowed transition")


class GenerateIn(BaseModel):
    day: date
    count: int = Field(1000, gt=0, le=20000)


@app.get("/flights/{flight_id}/events", tags=["operations"])
def flight_events(flight_id: UUID, user=Depends(need("flights:write"))):
    return run("""SELECT event_id, sequence_no, event_type, old_value, new_value,
                         event_time_utc, source, user_id, ingested_at_utc
                  FROM core.flight_events WHERE flight_id = %s ORDER BY sequence_no""", (flight_id,))


@app.post("/flights/{flight_id}/delay", tags=["operations"])
def delay(flight_id: UUID, body: DelayIn, user=Depends(need("flights:write"))):
    run("SELECT sim.delay_flight(%s, %s, %s)", (flight_id, body.minutes, body.reason.upper()), user=user)
    return flight(flight_id, user)


@app.post("/flights/{flight_id}/cancel", tags=["operations"])
def cancel(flight_id: UUID, body: CancelIn, user=Depends(need("flights:write"))):
    run("SELECT sim.cancel_flight(%s, %s)", (flight_id, body.reason.upper()), user=user)
    return flight(flight_id, user)


@app.post("/flights/{flight_id}/status", tags=["operations"])
def set_status(flight_id: UUID, body: StatusIn, user=Depends(need("flights:write"))):
    run("SELECT sim.set_status(%s, %s)", (flight_id, body.status.upper()), user=user)
    return flight(flight_id, user)


@app.post("/flights/{flight_id}/gate", tags=["operations"])
def change_gate(flight_id: UUID, user=Depends(need("flights:write"))):
    run("SELECT sim.change_gate(%s)", (flight_id,), user=user)
    return flight(flight_id, user)


@app.post("/simulation/generate", tags=["operations"])
def generate(body: GenerateIn, user=Depends(need("simulation:run"))):
    return {"created": run("SELECT sim.generate_flights(%s, %s) AS n", (body.day, body.count),
                           one=True, user=user, source="SIMULATOR")["n"]}


@app.post("/simulation/tick", tags=["operations"])
def tick(user=Depends(need("simulation:run"))):
    return run("SELECT sim.tick_all() AS result", one=True, user=user, source="SIMULATOR")["result"]


@app.post("/simulation/storm/{iata}", tags=["operations"])
def storm(iata: str, hours: int = Query(3, ge=1, le=12), minutes: int = Query(90, ge=15, le=600),
          user=Depends(need("simulation:run"))):
    """Demo: bad weather at one airport delays its departures -> anomaly alert."""
    return {"flights_delayed": run("SELECT sim.storm(%s, %s, %s) AS n", (iata, hours, minutes),
                                   one=True, user=user)["n"]}


# ------------------------------------------------------------------ passengers & bookings
@app.get("/passengers", tags=["passengers"])
def passengers(tier: Optional[str] = Query(None, description="BASIC, SILVER, GOLD, PLATINUM"),
               nationality: Optional[str] = None, limit: int = Query(50, le=500),
               user=Depends(need("passengers:read"))):
    """OWNER sees full personal data, other roles see masked data."""
    source = "core.passengers p JOIN core.loyalty_tiers t USING (tier_id)" if "*" in user["permissions"] \
        else "core.v_passengers_masked p"
    cols = ("p.passenger_id, p.first_name, p.last_name, p.gender, p.birth_date, p.nationality, "
            "t.tier_name, p.loyalty_points, p.email") if "*" in user["permissions"] else "p.*"
    return run(f"""SELECT {cols} FROM {source}
                   WHERE (%(t)s::text IS NULL OR {'t' if '*' in user['permissions'] else 'p'}.tier_name = upper(%(t)s))
                     AND (%(n)s::text IS NULL OR p.nationality = upper(%(n)s))
                   ORDER BY p.passenger_no LIMIT %(l)s""",
               {"t": tier, "n": nationality, "l": limit})


@app.get("/flights/{flight_id}/passengers", tags=["passengers"])
def flight_passengers(flight_id: UUID, user=Depends(need("passengers:read"))):
    return run("""SELECT b.booking_id, b.seat_no, b.cabin_class, b.status, b.booking_channel, b.fare_usd,
                         m.first_name, m.last_name, m.tier_name, m.nationality
                  FROM core.bookings b JOIN core.v_passengers_masked m USING (passenger_id)
                  WHERE b.flight_id = %s ORDER BY b.cabin_class, b.seat_no""", (flight_id,))


# ------------------------------------------------------------------ complaints
class ComplaintIn(BaseModel):
    passenger_id: UUID
    flight_id: Optional[UUID] = None
    category: str = Field(description="DELAY, CANCELLATION, BAGGAGE, STAFF, REFUND, SEAT, FOOD, OTHER")
    text: str = Field(min_length=10)
    priority: str = "MEDIUM"


class ComplaintStatusIn(BaseModel):
    status: str = Field(description="IN_PROGRESS, RESOLVED, CLOSED, OPEN")
    note: Optional[str] = None


@app.get("/complaints", tags=["complaints"])
def complaints(status: Optional[str] = None, category: Optional[str] = None,
               limit: int = Query(50, le=500), user=Depends(need("complaints:read"))):
    return run("""SELECT c.complaint_id, cc.category_name AS category, c.priority, c.status,
                         c.complaint_text, c.sentiment_score, c.created_at_utc, c.resolved_at_utc,
                         al.iata_code || f.flight_number AS flight, u.full_name AS assigned_to
                  FROM core.complaints c
                  JOIN core.complaint_categories cc USING (category_id)
                  LEFT JOIN core.flights f USING (flight_id)
                  LEFT JOIN core.airlines al ON al.airline_id = f.airline_id
                  LEFT JOIN core.users u ON u.user_id = c.assigned_to
                  WHERE (%(s)s::text IS NULL OR c.status = upper(%(s)s))
                    AND (%(c)s::text IS NULL OR cc.category_name = upper(%(c)s))
                  ORDER BY c.created_at_utc DESC LIMIT %(l)s""",
               {"s": status, "c": category, "l": limit})


@app.post("/complaints", tags=["complaints"])
def new_complaint(body: ComplaintIn, user=Depends(need("complaints:write"))):
    return run("""INSERT INTO core.complaints (passenger_id, flight_id, category_id, complaint_text,
                                               priority, channel, created_at_utc)
                  SELECT %s, %s, category_id, %s, upper(%s), 'WEB', now()
                  FROM core.complaint_categories WHERE category_name = upper(%s)
                  RETURNING complaint_id, status, created_at_utc""",
               (body.passenger_id, body.flight_id, body.text, body.priority, body.category),
               one=True, user=user)


@app.post("/complaints/{complaint_id}/status", tags=["complaints"])
def complaint_status(complaint_id: UUID, body: ComplaintStatusIn, user=Depends(need("complaints:write"))):
    rows = run("""WITH note AS (SELECT set_config('aeroflow.note', %s, true) AS n)
                  UPDATE core.complaints c SET status = upper(%s), assigned_to = COALESCE(c.assigned_to, %s)
                  FROM note WHERE c.complaint_id = %s RETURNING c.complaint_id""",
               (body.note or "", body.status, user["user_id"], complaint_id), user=user)
    if not rows:
        raise HTTPException(status_code=404, detail="Complaint not found")
    return run("""SELECT c.complaint_id, c.status, c.resolved_at_utc,
                         (SELECT json_agg(u ORDER BY u.update_id) FROM core.complaint_updates u
                          WHERE u.complaint_id = c.complaint_id) AS history
                  FROM core.complaints c WHERE c.complaint_id = %s""", (complaint_id,), one=True)


# ------------------------------------------------------------------ alerts & observability
@app.get("/alerts", tags=["alerts"])
def alerts(open_only: bool = True, alert_type: Optional[str] = None, limit: int = Query(100, le=1000),
           user=Depends(need("alerts:read"))):
    return run("""SELECT alert_id, alert_type, severity, message, details, airport_id, flight_id,
                         created_at_utc, acknowledged_at_utc
                  FROM core.alerts
                  WHERE (NOT %(o)s OR acknowledged_at_utc IS NULL)
                    AND (%(t)s::text IS NULL OR alert_type = upper(%(t)s))
                  ORDER BY CASE severity WHEN 'CRITICAL' THEN 1 WHEN 'WARNING' THEN 2 ELSE 3 END,
                           created_at_utc DESC LIMIT %(l)s""",
               {"o": open_only, "t": alert_type, "l": limit})


@app.post("/alerts/{alert_id}/ack", tags=["alerts"])
def ack_alert(alert_id: int, user=Depends(need("alerts:write"))):
    return run("""UPDATE core.alerts SET acknowledged_by = %s, acknowledged_at_utc = now()
                  WHERE alert_id = %s AND acknowledged_at_utc IS NULL
                  RETURNING alert_id, acknowledged_at_utc""", (user["user_id"], alert_id), one=True, user=user)


@app.get("/ops/pipeline-health", tags=["observability"])
def pipeline_health(user=Depends(need("ops:read"))):
    return run("SELECT * FROM ops.v_pipeline_health")


@app.get("/ops/audit-log", tags=["observability"])
def audit_log(limit: int = Query(100, le=1000), user=Depends(need("audit:read"))):
    """OWNER only ('*')."""
    return run("""SELECT a.audit_id, u.email, a.action, a.table_name, a.record_id, a.source, a.created_at_utc
                  FROM core.audit_log a LEFT JOIN core.users u USING (user_id)
                  ORDER BY a.audit_id DESC LIMIT %s""", (limit,))


@app.get("/events", tags=["streaming"])
def events(after: Optional[datetime] = Query(None, description="only events written after this time"),
           limit: int = Query(500, le=5000), user=Depends(need("flights:write"))):
    """Event feed in write order - used by the streaming part (Kafka producer)."""
    return run("""SELECT event_id, flight_id, sequence_no, event_type, old_value, new_value,
                         event_time_utc, source, ingested_at_utc
                  FROM core.flight_events
                  WHERE %(a)s::timestamptz IS NULL OR ingested_at_utc > %(a)s
                  ORDER BY ingested_at_utc, flight_id, sequence_no LIMIT %(l)s""",
               {"a": after, "l": limit})
