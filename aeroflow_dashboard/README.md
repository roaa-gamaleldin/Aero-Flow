# AeroFlow · Part 6 · Dashboard (Omar)

A **Streamlit** dashboard that presents all project outputs in **6 screens**, following the design in the project documentation (section 6.5).

| Screen | Shows | Reads from |
|---|---|---|
| 1. Overview | Total flights, on-time / delayed / cancelled, trend, status mix | `analytics_marts` |
| 2. Airport Network | World map of the 1,150 airports and hubs, airport details, busiest routes | `analytics_marts` |
| 3. Flight Board | Live flight board like an airport screen (gate, status, delay) | `core` (simulation) |
| 4. Aviation Weather | Current weather per airport, temperature chart, flight-category map | `core.weather_observations` |
| 5. Flight Analytics | Cancellation causes, delay by hour, airline ranking, complaints, **SCD2** | `analytics_marts` |
| 6. Pipeline & Data Quality | Pipeline status, quality checks, streaming backlog, alerts, row counts per layer | `ops`, `stream`, `lakehouse` |

- A **Real (BTS) / Simulated / All** selector in the sidebar keeps real data separate from simulated data.
- **All SQL** lives in `sql/dashboard_queries.sql` (named queries); `app.py` only runs and plots them.

## Running
```powershell
python -m pip install -r requirements.txt
streamlit run app.py          # opens http://localhost:8501
python -m pytest -v tests     # 41 tests: every screen loads, every query runs
```
Parts 1–5 must have been run first.
