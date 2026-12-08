# Aero-Flow

**End-to-End Multi-Airport Data Engineering Platform** — DEPI graduation project (Microsoft Data Engineer track).

![AeroFlow](docs/AeroFlow_Infographic.png)

## Architecture

| Part | Folder | What it does | Owner |
|---|---|---|---|
| 1 | `aeroflow_elt` | Batch ELT: BTS flights, OurAirports, METAR weather → `raw` → `staging` → `core` in PostgreSQL | Roaa |
| 2 | `aeroflow_sim` | Airport simulation (flights, gates, passengers, bookings) + business rules in the DB + FastAPI with role-based access | Mohamed Nader |
| 3 | `aeroflow_stream` | Transactional outbox → Kafka (KRaft) → Spark Structured Streaming → Bronze Parquet | Shaza |
| 4 | `aeroflow_lake` | Spark SQL lakehouse: raw / processed / curated (Apache Iceberg, MERGE, time travel) → publish to PostgreSQL | Mohamed Mortada |
| 5 | `aeroflow_analytics` | dbt: staging, star schema (dims/facts), SCD Type 2 snapshots, KPI marts, tests | Mohamed Hazem |
| 6 | `aeroflow_dashboard`, `aeroflow_web` | Streamlit dashboard + bilingual (EN/AR) web portal | Omar |

Flow: **Sources → PostgreSQL (ELT) → Simulation & API → Kafka → Spark Streaming → Lakehouse (Iceberg) → dbt → Dashboard & Website**

## Tech stack
Python · PostgreSQL · SQL · Apache Kafka · Apache Spark · Apache Iceberg · Docker · dbt · FastAPI · Streamlit · Chart.js / D3

## Running
Each part has its own `README.md` with setup and run steps. In short:

1. Copy `.env.example` to `.env` in each folder and set your PostgreSQL password.
2. `pip install -r requirements.txt` in each folder.
3. Run in order: `aeroflow_elt` → `aeroflow_sim` → `aeroflow_stream` → `aeroflow_lake` → `aeroflow_analytics` → `aeroflow_web` / `aeroflow_dashboard`.

Kafka and Spark run in Docker (`docker compose` inside `aeroflow_stream` and `aeroflow_lake`).

## Documentation
- [Project documentation (PDF)](docs/AeroFlow_Documentation.pdf)

## Team
Roaa · Mohamed Nader · Shaza · Mohamed Mortada · Mohamed Hazem · Omar
