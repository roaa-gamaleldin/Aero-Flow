# AeroFlow · Part 6 · Website

A **dark premium** bilingual (English / Arabic) web portal connected to the project's live data. It complements the Streamlit dashboard (`aeroflow_dashboard`).

## Pages
| Page | Contents |
|---|---|
| **Home** | Project overview: live figures, the 6 stages and who built each |
| **Flight Board** | Real airport departures/arrivals board for any hub, refreshed every 30 seconds |
| **Airport Network** | Interactive world map (zoom, hover, click) of the 1,150 airports |
| **Weather** | Weather per airport, temperature chart, flight-conditions map |
| **Analytics** | KPIs, trend, cancellation causes, airline ranking, SCD2 |
| **Data Quality** | All 76 checks, pipeline status, streaming backlog, alerts |
| **Operations Center** | After login: alerts (acknowledge), passengers (masked by role), complaints, storm trigger |

## How it works
- `server.py` (FastAPI) serves the site and mounts **Part 2's API** at `/api`, so login and permissions are exactly the same (enforced in PostgreSQL).
- Read-only `/data/*` endpoints; all their SQL is in `sql/web_queries.sql`.
- Front-end in `static/` (plain HTML, CSS, JS, no build step). Chart.js, D3 and the map data are **bundled locally**, so the site works offline.
- Uses the `.env` file of `aeroflow_sim`, so both folders must sit side by side.

## Running
```powershell
python -m pip install -r requirements.txt
python server.py              # http://localhost:8050
python -m pytest -v tests     # 18 tests
```
Demo accounts: `owner@aeroflow.local`, `ops1@aeroflow.local`, `analyst@aeroflow.local` (passwords in Part 2's README). ⚠️ Change them before any public showing.
