# AeroFlow · Part 5 · Analytics & Historical Modeling (Mohamed Hazem)

**dbt + SQL:** takes the **Lakehouse output** (Part 4) plus people data from `core` and turns it into a **star schema** and dashboard-ready **KPIs**, with **SCD Type 2** history and automated tests.

## Layers
```
lakehouse.*  (Part 4: Spark → Iceberg → published)   +   core.* (passengers, bookings, complaints)
  │
  ├─ staging   (analytics_staging, views)   ← cleaning, naming, PII masking
  ├─ snapshots (analytics_snapshots)        ← SCD Type 2: flights, passenger tier, airports
  ├─ dims + facts (analytics_marts)         ← star schema
  └─ marts (analytics_marts)                ← KPIs for the dashboard
```

| Type | Tables |
|---|---|
| Dimensions | `dim_date`, `dim_airport`, `dim_airline`, `dim_route`, `dim_flight_status`, `dim_passenger` (SCD2) |
| Facts | `fct_flights` (grain = flight), `fct_bookings`, `fct_complaints`, `fct_flight_events` (incremental), `fct_flight_changes` (from SCD2) |
| Marts | `mart_airport_daily`, `mart_airline_performance`, `mart_route_performance`, `mart_daily_trend`, `mart_cancellation_causes`, `mart_complaints_summary`, `mart_flight_history`, `mart_live_airport_status` |

## SCD Type 2
- `snap_flights`: whenever a flight's status, delay, gate or aircraft changes, the old row is closed (`dbt_valid_to`) and a new one opened.
- `snap_passenger_tier`: tier history per passenger, so `fct_bookings` knows the tier **at booking time**.
- Run `build` periodically while the simulation is running to capture history.

## Tests
- **Generic:** unique, not_null, **relationships** (referential integrity between facts and dims), accepted_values.
- **Singular:** no overlapping SCD2 periods, percentages between 0 and 100, marts reconcile with facts, facts match source, no negative measures.

## Run order
Part 4 must run first (`docker compose run --rm lake`) so the `lakehouse` tables exist.

## Commands
```powershell
python run_dbt.py debug     # connection test
python run_dbt.py build     # snapshots + models + tests
python run_dbt.py docs      # docs site + lineage graph at http://localhost:8081
```
`analyses/99_analytics_demo.sql` contains demo queries for pgAdmin.
