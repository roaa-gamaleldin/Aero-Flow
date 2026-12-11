# AeroFlow

An aviation data platform built on two independent Spark pipelines that write into one Data Lake on HDFS.
Everything runs in Docker.

![Architecture](docs/AeroFlow_Architecture.png)

## Architecture

- **Batch pipeline:** source files → Python ingest → HDFS raw layer → Spark batch → HDFS processed layer
- **Streaming pipeline:** flight operations app → Kafka producer → Kafka → Spark Structured Streaming → HDFS processed layer
- **Serving:** Spark quality checks, Hive external tables on the lake, dbt models on Hive, a Streamlit dashboard, a web portal and CSV exports

## Project structure

| Path | Content |
|---|---|
| `source_files/` | BTS on-time flights (Sep 2026), OurAirports, METAR weather |
| `batch/ingest.py` | Python ingest: source files → `/datalake/raw` |
| `batch/spark_batch.py` | Spark batch: `/datalake/raw` → `/datalake/processed` |
| `streaming/producer.py` | Flight operations app: flight events, bookings and complaints → Kafka |
| `streaming/spark_streaming.py` | Spark Structured Streaming: Kafka → `/datalake/processed` |
| `checks/quality_checks.py` | 21 data quality checks on batch and streaming data |
| `hive/` | Hive external tables on the processed layer and sample queries |
| `analytics/` | dbt project on Hive: staging, dimensions, facts and marts |
| `dashboard/` | Streamlit dashboard |
| `website/` | Web portal (English / Arabic) with an operations center |
| `docker-compose.yml` | HDFS, Kafka, Spark, Hive, dbt, dashboard and website |

## Data Lake layout

| Layer | Written by | Datasets |
|---|---|---|
| `raw` | Python ingest | flights, airports, weather |
| `processed` | Spark batch | flights, airports, weather, airport_daily, quality_checks |
| `processed` | Spark Streaming | flight_events, bookings, complaints, airport_delay_15m |

## Run

Requirements: Docker Desktop.

```
run_stream.bat      streaming pipeline
run_batch.bat       batch pipeline + quality checks
run_hive.bat        Hive tables + sample queries
run_analytics.bat   dbt build, dashboard and website
```

| UI | URL |
|---|---|
| HDFS | http://localhost:9870 |
| Kafka UI | http://localhost:8080 |
| Spark Streaming | http://localhost:4040 |
| Dashboard | http://localhost:8501 |
| Website | http://localhost:8050 |

Operations center demo users: `owner@aeroflow.local`, `ops1@aeroflow.local`, `analyst@aeroflow.local` (password `aeroflow`).

## Team

| Member | Part |
|---|---|
| Roaa Taher Abubakr Mohamed | Batch pipeline |
| Mohamed Nader Mohamady Saleh | Flight operations app and Kafka producer |
| Shaza Ahmed Moawad Abdelawad | Streaming pipeline |
| Mohamed Mortada Ibrahim Youssef | Data Lake on HDFS and Hive |
| Mohamed Hazem Fahmy Salem | dbt models and data quality (team leader) |
| Omar Ahmed Mostafa Abdelhalim | Dashboard and website |
