# AeroFlow · Part 4 · Data Lake & Lakehouse (Mohamed Mortada)

## Idea
All project data (historical BTS flights, weather, airports, simulated flights and streaming events) is collected into one **data lake** with 3 layers, built entirely with **Spark SQL**.

```
PostgreSQL (raw + core) ──JDBC──┐
Part 3 bronze (Parquet) ────────┤
                                ▼
   RAW  (Parquet, partitioned by ingest_date)   ← exact copy of each source
                                ▼  Spark SQL: types, UTC, cleaning, dedup
   PROCESSED  (Parquet)                         ← clean data
                                ▼  Spark SQL: MERGE INTO
   CURATED  (Apache Iceberg tables)             ← facts / dims / aggregates
                                ▼
   40_publish.sql ──JDBC──▶ PostgreSQL schema lakehouse  ──▶  Part 5 (dbt)
   90_lake_checks.sql ──JDBC──▶ ops.quality_checks + ops.pipeline_runs
```

## Files
| File | Purpose |
|---|---|
| `docker-compose.yml` | Runs Spark (same image as Part 3) with the PostgreSQL JDBC and Apache Iceberg packages. Optional `hdfs` profile (NameNode + DataNode). |
| `spark/lake_job.py` | Small runner: executes the SQL files in order; any query preceded by `-- target: zone/table` is saved as Parquet. |
| `sql/00_sources.sql` | Connects Spark to PostgreSQL over JDBC (`pg_*` views). |
| `sql/10_raw_zone.sql` | **RAW:** exact copy of each source, one new `ingest_date` partition per load. |
| `sql/20_processed_zone.sql` | **PROCESSED:** Part 1's rules re-implemented in Spark SQL (types, UTC conversion, network, dedup), METAR JSON parsing, Kafka event dedup by `event_id`. |
| `sql/30_curated_iceberg.sql` | **CURATED:** Iceberg tables (`dim_airport`, `fact_flights`, `fact_flight_events`, `agg_airport_daily`) built with `MERGE INTO`, so re-runs never duplicate rows. |
| `sql/40_publish.sql` | **Publish:** copies final Iceberg tables to the PostgreSQL `lakehouse` schema, read by Part 5 (dbt). |
| `sql/90_lake_checks.sql` | **12 reconciliation checks** comparing the lake with PostgreSQL, written to `ops.quality_checks`. |
| `sql/98_lake_demo.sql` | Demo: layers, reconciliation, KPIs, snapshots, time travel, rollback. |
| `tests/test_lake.py` | 19 tests. |
| `lake/` | The data lake itself (created automatically). |

## Commands
```powershell
docker compose run --rm lake                        # build the whole lake (~2 minutes)
docker compose run --rm lake 98_lake_demo.sql       # demo
python -m pytest -v tests                           # tests
# optional: real HDFS (~1.2 GB download)
docker compose --profile hdfs up -d namenode datanode
docker compose --profile hdfs run --rm lake-hdfs    # same job on hdfs://namenode:8020/aeroflow
```

## Verified results
- Spark rebuilt **456,492 BTS flights** from raw with exactly the same `flight_id`s as PostgreSQL, and total delay matches (6,379,156 minutes).
- Weather: 37,905 = 37,905.
- `fact_flights` has 462,492 = 456,492 (BTS) + 6,000 (simulated).
- Rollback: ATL flights deleted → recovered with time travel → rollback restored 21,248 flights.
