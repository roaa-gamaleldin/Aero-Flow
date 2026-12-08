# AeroFlow · Part 1: Real Data Ingestion (ELT)
**Owner:** Roaa · **Tools:** PostgreSQL (SQL) + Python (loading only) · **Feeds:** Part 2 (Simulation)

---

## 1) What this part does
It pulls **real** aviation data from 4 public sources, loads it into PostgreSQL, cleans and validates it **in SQL**, and produces final tables that match the ERD.

| Source | Provides | Format |
|---|---|---|
| [OurAirports](https://ourairports.com/data/) | Airports and countries | CSV |
| [OpenFlights](https://github.com/jpatokal/openflights) + [BTS Carriers](https://www.transtats.bts.gov) | Airlines | CSV |
| [BTS On-Time Performance](https://www.transtats.bts.gov/Tables.asp?QO_VQ=EFD) | Real flights with delays, delay causes and cancellations (US only) | Monthly ZIP |
| [Aviation Weather Center API](https://aviationweather.gov/data/api/) | Weather observations (METAR) | REST API (JSON) |

### Results (latest run)
| Table | Count |
|---|---|
| `core.airports` (network) | **1,150 airports in 216 countries** (30 hubs, 14 Egyptian airports) |
| `core.countries` | 249 countries |
| `core.airlines` | 983 airlines (12 present in BTS data) |
| `core.flights` | **456,492 real flights** (09/2026, between 97 airports) |
| `core.routes` | 3,559 routes |
| `core.aircraft` | 5,659 aircraft (by tail number) |
| `core.flight_delays` | 173,276 delay causes |
| `core.weather_observations` | ~37,000 observations for 1,042 airports (last 24 hours) |

---

## 2) Why ELT, and why mostly SQL?
| Step | Meaning | Tool | Files |
|---|---|---|---|
| **E**xtract | Fetch data from the source | Python | `extract/e01..e03` |
| **L**oad | Load it into PostgreSQL as-is (`COPY`) | Python | same files |
| **T**ransform | Cleaning, validation, joins, time-zone conversion | **SQL** | `sql/10..40` |

- PostgreSQL cannot call APIs or download files, so Python does **only** that.
- All logic (rules, cleaning, quality checks) lives in SQL so it is visible and reviewable in pgAdmin.

### Database schemas
| Schema | Contents |
|---|---|
| `raw` | Data **exactly as downloaded**, all columns `text`, never modified |
| `staging` | Intermediate cleaned/typed tables, rebuilt on every run |
| `core` | **Final ERD tables** with all constraints (PK, FK, CHECK, UNIQUE) |
| `ops` | Monitoring: `pipeline_runs`, `quality_checks`, `rejected_rows` (with rejection reason) |

---

## 3) Running (Windows)
1. **Create the database:** in pgAdmin, right-click **Databases → Create → Database...**, name it `aeroflow`.
2. **Password file:** copy `.env.example` to `.env` and set `PGPASSWORD=`. `.env` is git-ignored and must never be committed.
3. **Install dependencies:**
   ```powershell
   python -m pip install -r requirements.txt
   ```
4. **Full run** (~8 minutes; prints a quality report at the end):
   ```powershell
   python run_pipeline.py
   ```
5. **Tests** (expected: `18 passed`):
   ```powershell
   python -m pytest -q tests/
   ```
6. **Explore:** open `sql/99_explore_queries.sql` in pgAdmin's Query Tool and run any query.

Refresh weather only (the API returns the last 24 hours):
```powershell
python run_pipeline.py weather
```
Start from scratch:
```powershell
python run_pipeline.py --reset
```

---

## 4) Files
```
config.py                     Settings: source URLs, BTS month, weather batch size
db.py                         PostgreSQL connection, SQL runner, COPY, retry, step logging
run_pipeline.py               Runs everything in order
extract/e01_reference.py      E+L: airports, countries, airlines, seeds
extract/e02_bts.py            E+L: latest BTS month (all flights)
extract/e03_weather.py        E+L: weather for all network airports
sql/00_setup.sql              Schemas, tables, constraints, reference values
sql/10_countries_airports.sql T: countries, airports, network selection (1,150)
sql/20_flights.sql            T: airlines, routes, aircraft, flights, delay causes
sql/30_weather.sql            T: weather JSON to table
sql/40_quality_checks.sql     Data quality checks
sql/99_explore_queries.sql    Ready-made queries for pgAdmin
seeds/hub_airports.csv        The 30 hubs and their expected time zones
seeds/airport_timezones.csv   IANA time zone per major airport
tests/test_pipeline.py        18 tests (including intentionally broken data)
```

---

## 5) Business rules and where they are enforced
| Rule | Enforcement |
|---|---|
| **Network:** large airport + scheduled service + IATA + ICAO + valid time zone | `sql/10` |
| Origin ≠ destination | `CHECK (origin_airport_id <> dest_airport_id)` on `core.routes`, plus rejection in `sql/20` |
| Unique internal ID per flight | `flight_id uuid` + `UNIQUE (airline_id, flight_number, sched_dep_utc)` (flight numbers repeat daily) |
| Valid status sequence | `core.status_transitions` lists allowed transitions only |
| All times in UTC | `timestamptz`, converted with `AT TIME ZONE` per airport |
| Real data separated from simulated | `data_source` + `is_simulated` with a linking `CHECK` |
| No data loss | `raw` is immutable, rejected rows kept in `ops.rejected_rows`, all loads are UPSERTs |

---

## 6) FAQ
**Why 1,150 airports?** All `large_airport` entries with scheduled service, IATA and ICAO codes and a known time zone, across 216 countries and 6 continents. The rule is written in SQL, not a hand-picked list.

**Why are real flights US-only?** BTS is the only public source with real flights and delay causes, and it covers the US. We load flights where both endpoints are in the network (97 airports); the rest of the world is covered by the simulation (Part 2).

**How were times validated?** Actual departure (scheduled + delay) matches BTS `DepTime` for 100% of flights. Arrival is computed as UTC departure + scheduled duration, which stays correct across the International Date Line, and matches `CRSArrTime` for 99.998% of flights.

**Why is weather missing for some airports?** 108 airports (mostly in Africa) do not publish METAR to this source. This is a source limitation and is reported as a WARNING in the quality report.

**Hardest problems:**
- The weather API silently caps responses at 400 rows; the code detects the cap and splits the request.
- Flights crossing the International Date Line.
- Outdated OpenFlights data (e.g. `YX`); the official BTS name is used instead.

---

## 7) Hand-off to Part 2
- `core.airports WHERE is_network` — 1,150 airports with coordinates and time zones
- `core.airlines`, `core.routes`
- `core.flight_statuses`, `core.status_transitions`
- `core.delay_reasons`

Simulated flights are written to the same `core.flights` table with `data_source = 'SIMULATOR'`; this pipeline only updates BTS rows and never deletes them.
