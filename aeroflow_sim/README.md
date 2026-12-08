# AeroFlow · Part 2: Operations Simulation, Passengers, Complaints & Access Control
**Depends on:** Part 1 (`aeroflow_elt`) run first on the same `aeroflow` database.
**Tools:** PostgreSQL (all logic) + small Python layer (runner + API) · **Feeds:** Part 3 (Kafka)

---

## 1) What this part does
It brings the 1,150-airport network to life:

| Feature | Scale | Tables |
|---|---|---|
| Terminals and gates for every airport | 24,209 gates | `terminals`, `gates` |
| Simulated flights | 3,000 per day | `flights` (`is_simulated = true`) |
| Aircraft fleet | 12 types (ATR72 to A380) | `aircraft_types`, `aircraft` |
| Gate assignment per flight | no overlaps | `gate_assignments` |
| Passengers (**synthetic**) | 500,000 | `passengers`, `loyalty_tiers` |
| Bookings | ~730K, ~80% load factor | `bookings` |
| Complaints with full lifecycle | grow with delays | `complaints`, `complaint_updates` |
| Event log | every change with time and source | `flight_events` |
| Alerts & anomaly detection | large delay, cancellation, bad weather, abnormal delay rate | `alerts` |
| Weather linked to flights | departure and arrival weather | `flight_weather` |
| Users and roles | OWNER, OPERATOR, ANALYST, PUBLIC | `users`, `roles`, `user_sessions`, `audit_log` |
| Pipeline monitoring | duration, failures, volume | `ops.v_pipeline_health` |

**Realism:** delay, cancellation and diversion rates, delay sizes and causes are derived from the 456K real BTS flights.
- Delay rate: 24.0% simulated vs 23.7% real.
- Complaints: 71 per 1,000 passengers on delayed/cancelled flights vs 3 on on-time flights.

---

## 2) Business rules (all inside PostgreSQL)
| # | Rule | Enforcement |
|---|---|---|
| 1 | Origin ≠ destination | `CHECK` on `routes` |
| 2 | A gate cannot serve two flights at once | `EXCLUDE` on `gate_assignments` |
| 3 | Valid flight status sequence | Trigger + `status_transitions` |
| 4 | Unique ID per flight | `flight_id uuid` |
| 5 | Every change logged with time, source and event ID | Trigger writing to `flight_events` |
| + | An aircraft cannot fly two flights at once | `EXCLUDE` on `flights` |
| + | A seat cannot be sold twice | `UNIQUE (flight_id, seat_no)` |
| + | Cabin class cannot be overbooked | Trigger |
| + | A passenger cannot be on two flights at once | Trigger |
| + | Loyalty tier derived from points | Trigger |
| + | A complaint about a flight requires a booking on it | Trigger |
| + | Valid complaint status sequence | Trigger + `complaint_status_transitions` |
| + | Real (BTS) data is read-only | Trigger |
| + | Passwords hashed with bcrypt; PII visible to OWNER only | `pgcrypto`, `v_passengers_masked` |

---

## 3) Running
1. Create `.env` (copy from `.env.example` or from `../aeroflow_elt/.env`).
2. `python -m pip install -r requirements.txt`
3. `python run_simulation.py` (~2–3 minutes the first time; expected `0 errors`).
4. Tests: `python -m pytest -q tests/` (expected `27 passed`).
5. Live mode: `python run_simulation.py live` (stop with `Ctrl + C`).
6. API: `python -m uvicorn api.main:app --reload`, then open http://127.0.0.1:8000/docs
7. pgAdmin demos: `sql/98_sim_demo.sql` (flights, gates) and `sql/97_people_demo.sql` (passengers, complaints, alerts).

### Demo accounts
| Email | Password | Role | Can see |
|---|---|---|---|
| `owner@aeroflow.local` | `Owner#2026` | OWNER | Everything, including PII and audit log |
| `ops1@aeroflow.local` | `Operator#2026` | OPERATOR | Operations, complaints, alerts |
| `analyst@aeroflow.local` | `Analyst#2026` | ANALYST | Read-only, masked passenger data |
| `viewer@aeroflow.local` | `Viewer#2026` | PUBLIC | Flights and airports only |
| (not logged in) | | PUBLIC | Same as above |

⚠️ Demo passwords only. Change them before any public showing:
`SELECT core.set_password('owner@aeroflow.local', 'new-strong-password');`

**Logging in via `/docs`:** call `POST /auth/login`, copy the returned `token`, click **Authorize** and paste it.

---

## 4) Files
```
sql/50_sim_tables.sql            Terminals, gates, gate assignments, flight events
sql/51_sim_rules.sql             Flight triggers: statuses, events, protecting real data
sql/52_sim_engine.sql            Flight engine: build_network, generate_flights, tick, delay, cancel, gate
sql/53_fleet.sql                 Aircraft types, fleet, no double-booked aircraft
sql/60_people_tables.sql         Passengers, tiers, bookings, complaints, users, alerts, flight_weather
sql/61_people_rules.sql          Passenger/booking/complaint/alert triggers and audit
sql/62_people_engine.sql         Passenger/booking/complaint generation, weather link, alerts, anomaly detection, storm
sql/63_users_auth.sql            Roles, users, login, PII masking, pipeline monitoring
sql/59_sim_quality_checks.sql    16 flight checks
sql/69_people_quality_checks.sql 18 passenger/complaint/fleet checks
sql/97_people_demo.sql           pgAdmin demo: passengers, complaints, alerts
sql/98_sim_demo.sql              pgAdmin demo: flights, gates
run_simulation.py                Runs everything in order (7 steps)
api/main.py                      FastAPI with login and roles (no business logic)
tests/test_simulation.py         27 tests
```

### API
| Area | Endpoints | Access |
|---|---|---|
| Auth | `POST /auth/login`, `GET /auth/me` | Anyone |
| Public | `/airports`, `/flights`, `/flights/{id}` | Anyone |
| Operations | `/flights/{id}/delay`, `cancel`, `status`, `gate`, `events`; `/simulation/generate`, `tick`, `storm/{iata}` | OPERATOR, OWNER |
| Passengers | `/passengers`, `/flights/{id}/passengers` | OPERATOR, ANALYST, OWNER (full PII: OWNER only) |
| Complaints | `GET/POST /complaints`, `/complaints/{id}/status` | Read: ANALYST+ · Write: OPERATOR, OWNER |
| Alerts | `/alerts`, `/alerts/{id}/ack` | Read: ANALYST+ · Ack: OPERATOR, OWNER |
| Monitoring | `/ops/pipeline-health`, `/ops/audit-log` | ANALYST, OWNER · audit log: OWNER only |
| Streaming | `/events?after=...` | Used by Part 3 |

Responses: **401** login required, **403** role not allowed, **409** rejected by a database rule.

---

## 5) FAQ
**Are passengers real?** No, they are synthetic (publishing real passenger data is not allowed). Every row has `is_synthetic = true`, emails use the reserved `example.com` domain, and names match each passenger's nationality.

**How are complaints generated?** When a flight lands or is cancelled, each passenger may complain: 0.3% if on time, 5% if 1 hour late, 12% if 3+ hours late or cancelled; Gold/Platinum passengers complain 1.5× more. An agent picks it up after 2 hours, resolves it within 6–30 hours, and it closes a day later. Every step is logged in `complaint_updates`.

**How does anomaly detection work?** For each airport, the delayed-flight share (±2 hours) is compared to the BTS baseline (23.7%) with a z-test:
`z = (p − p0) / √(p0 (1 − p0) / n)` → `z ≥ 3` WARNING, `z ≥ 5` CRITICAL. Try `sim.storm('CAI')` to trigger it.

**Who sees what?** Permissions live in `roles.permissions`; the API asks PostgreSQL before every action. PII (full name, email, birth date) is OWNER-only; other roles see `v_passengers_masked` (e.g. `H.`, `o***@example.com`).

**Is anything lost?** Flight changes are in `flight_events`, complaint changes in `complaint_updates`, and every manual action (API or pgAdmin) in `audit_log` with the user who made it.
