# AeroFlow · Part 3 · Real-time Streaming (Shaza)

## In one line
Every flight event in PostgreSQL → Kafka → Spark computes live metrics → results go back to PostgreSQL, and a raw copy is stored as Parquet in `lake/` (the Bronze layer of the data lake).

```
core.flight_events ──trigger──▶ stream.outbox ──run_stream.py──▶ Kafka "flight-events"
                                                                     │
                                                         Spark Structured Streaming
                                              ┌──────────────────────┼──────────────────────┐
                                     lake/bronze (Parquet)  agg.airport-delay-15m   agg.event-counts-1m
                                                                     │
                                         run_stream.py (sink) ──▶ stream.airport_delay_15m / event_counts_1m
core.alerts ──trigger──▶ outbox ──▶ Kafka "alerts" ──▶ stream.live_alerts
```

## Files
| File | Purpose |
|---|---|
| `docker-compose.yml` | Runs Kafka (port 9094), Kafka UI (http://localhost:8080) and Spark (http://localhost:4040) |
| `spark/stream_job.py` | Spark job: reads Kafka, writes Parquet, computes 15-minute windows per airport and 1-minute windows per event type |
| `sql/70_stream_tables.sql` | `stream` schema: outbox, triggers, views that build the JSON messages in SQL, result tables |
| `sql/79_stream_quality_checks.sql` | 6 checks, including Spark totals = PostgreSQL totals |
| `sql/98_stream_demo.sql` | Demo queries for pgAdmin |
| `run_stream.py` | Bridge: `setup` / continuous run / `status` / `check` |
| `tests/test_stream.py` | 8 tests |
| `lake/` | Created automatically: Parquet files and Spark checkpoints |

## Why a transactional outbox?
If Python read events and sent them directly, an event could be lost when Kafka is down. The trigger writes each event to `stream.outbox` **in the same transaction**, and the bridge only removes it after Kafka acknowledges it (`acks=all`). Result: no lost events (at-least-once). Messages are keyed by `flight_id`, so events of the same flight stay in order.

## What Spark does
- **Event-time windows:** computed on when the event happened, not when it arrived.
- **2-hour watermark:** late events are accepted for up to 2 hours, then the window closes.
- **Checkpoints:** if Spark stops and restarts, it resumes without duplicating Parquet output.

## Commands
```powershell
docker compose up -d                  # start Kafka + Spark
python run_stream.py setup            # once
python run_stream.py                  # bridge (keep running)
python run_stream.py status           # pending vs delivered
python run_stream.py check            # quality checks
python -m pytest -v tests             # tests
docker compose down                   # stop (data is kept)
```
