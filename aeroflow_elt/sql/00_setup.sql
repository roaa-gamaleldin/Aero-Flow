-- =====================================================================
-- AeroFlow · 00_setup.sql
-- Creates the 4 schemas and every table used by the ingestion part.
--   raw     : data exactly as it came from the source (all TEXT)
--   staging : cleaned / typed intermediate tables (rebuilt every run)
--   core    : final tables that follow the ERD, with all constraints
--   ops     : observability - pipeline runs, quality checks, rejected rows
-- Safe to run many times (IF NOT EXISTS).
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS raw;
CREATE SCHEMA IF NOT EXISTS staging;
CREATE SCHEMA IF NOT EXISTS core;
CREATE SCHEMA IF NOT EXISTS ops;

-- ---------------------------------------------------------------------
-- RAW: one table per source file. Everything is TEXT on purpose:
-- the raw layer must never change or reject source values.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS raw.ourairports_airports (
    id text, ident text, type text, name text, latitude_deg text, longitude_deg text,
    elevation_ft text, continent text, iso_country text, iso_region text,
    municipality text, scheduled_service text, icao_code text, iata_code text,
    gps_code text, local_code text, home_link text, wikipedia_link text, keywords text
);
CREATE TABLE IF NOT EXISTS raw.ourairports_countries (
    id text, code text, name text, continent text, wikipedia_link text, keywords text
);
CREATE TABLE IF NOT EXISTS raw.ourairports_regions (
    id text, code text, local_code text, name text, continent text, iso_country text,
    wikipedia_link text, keywords text
);
CREATE TABLE IF NOT EXISTS raw.openflights_airlines (
    airline_id text, name text, alias text, iata text, icao text, callsign text,
    country text, active text
);
CREATE TABLE IF NOT EXISTS raw.bts_carriers (code text, description text);
CREATE TABLE IF NOT EXISTS raw.airport_timezones (
    airport_id text, icao_code text, iata_code text, latitude text, longitude text, timezone text
);
CREATE TABLE IF NOT EXISTS raw.hub_airports (
    icao_code text, iata_code text, region text, expected_timezone text
);
CREATE TABLE IF NOT EXISTS raw.bts_ontime (
    flight_date text, reporting_airline text, flight_number text, tail_number text,
    origin text, dest text, crs_dep_time text, dep_time text, dep_delay text,
    crs_arr_time text, arr_time text, arr_delay text, cancelled text,
    cancellation_code text, diverted text, crs_elapsed_time text,
    actual_elapsed_time text, distance text, carrier_delay text, weather_delay text,
    nas_delay text, security_delay text, late_aircraft_delay text,
    source_file text
);
-- Weather is kept as the original JSON object (one row per observation)
CREATE TABLE IF NOT EXISTS raw.metar_records (
    raw_id bigserial PRIMARY KEY,
    fetched_at_utc timestamptz NOT NULL,
    source_file text NOT NULL,
    payload jsonb NOT NULL
);

-- ---------------------------------------------------------------------
-- OPS: observability (ERD: PIPELINE_RUNS) + quality + rejected rows
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS ops.pipeline_runs (
    run_id bigserial PRIMARY KEY,
    pipeline_name text NOT NULL,
    task_name text NOT NULL,
    status text NOT NULL CHECK (status IN ('SUCCESS', 'FAILED')),
    started_at_utc timestamptz NOT NULL,
    finished_at_utc timestamptz NOT NULL,
    rows_in bigint, rows_out bigint, rows_rejected bigint,
    latency_ms bigint,
    error_message text
);
CREATE TABLE IF NOT EXISTS ops.quality_checks (
    check_id bigserial PRIMARY KEY,
    checked_at_utc timestamptz NOT NULL DEFAULT now(),
    dataset text NOT NULL,
    check_name text NOT NULL,
    severity text NOT NULL CHECK (severity IN ('ERROR', 'WARNING')),
    passed boolean NOT NULL,
    detail text
);
CREATE TABLE IF NOT EXISTS ops.rejected_rows (
    rejected_id bigserial PRIMARY KEY,
    rejected_at_utc timestamptz NOT NULL DEFAULT now(),
    dataset text NOT NULL,
    reason text NOT NULL,
    row_data jsonb NOT NULL
);

-- ---------------------------------------------------------------------
-- CORE: tables from the ERD (part 1) filled by the ingestion part
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS core.countries (
    country_code  char(2) PRIMARY KEY,
    country_name  text NOT NULL,
    continent     char(2) NOT NULL CHECK (continent IN ('AF','AN','AS','EU','NA','OC','SA'))
);

CREATE TABLE IF NOT EXISTS core.airports (
    airport_id    text PRIMARY KEY,                       -- OurAirports ident, e.g. HECA
    iata_code     char(3),
    icao_code     char(4),
    airport_name  text NOT NULL,
    city          text,
    country_code  char(2) NOT NULL REFERENCES core.countries (country_code),
    latitude      numeric(9,6) NOT NULL CHECK (latitude  BETWEEN -90  AND 90),
    longitude     numeric(9,6) NOT NULL CHECK (longitude BETWEEN -180 AND 180),
    elevation_ft  integer,
    timezone      text,                                   -- IANA, e.g. Africa/Cairo
    airport_type  text NOT NULL,
    is_network    boolean NOT NULL,                       -- part of the 1,150-airport network
    is_hub        boolean NOT NULL DEFAULT false,         -- one of the 30 featured hubs
    hub_region    text,
    data_source   text NOT NULL DEFAULT 'OurAirports',
    loaded_at_utc timestamptz NOT NULL DEFAULT now(),
    CHECK (iata_code ~ '^[A-Z0-9]{3}$'),
    CHECK (icao_code ~ '^[A-Z0-9]{4}$'),
    CHECK (NOT is_network OR (iata_code IS NOT NULL AND icao_code IS NOT NULL AND timezone IS NOT NULL))
);
-- IATA / ICAO must be unique inside the network (used as join keys)
CREATE UNIQUE INDEX IF NOT EXISTS ux_airports_network_iata ON core.airports (iata_code) WHERE is_network;
CREATE UNIQUE INDEX IF NOT EXISTS ux_airports_network_icao ON core.airports (icao_code) WHERE is_network;

CREATE TABLE IF NOT EXISTS core.airlines (
    airline_id    integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    iata_code     char(2) NOT NULL UNIQUE CHECK (iata_code ~ '^[A-Z0-9]{2}$'),
    icao_code     char(3) CHECK (icao_code ~ '^[A-Z]{3}$'),
    airline_name  text NOT NULL,
    country_name  text,
    is_active     boolean NOT NULL DEFAULT true,
    in_bts_data   boolean NOT NULL DEFAULT false,
    name_source   text NOT NULL CHECK (name_source IN ('BTS', 'OpenFlights')),
    quality_flags text NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS core.aircraft_types (          -- filled later (no free source yet)
    aircraft_type_id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    type_code        text NOT NULL UNIQUE,
    manufacturer     text, model text,
    seats_first integer, seats_business integer, seats_economy integer, range_km integer
);

CREATE TABLE IF NOT EXISTS core.aircraft (
    aircraft_id      integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    registration     text NOT NULL UNIQUE,                 -- tail number, e.g. N123DL
    airline_id       integer NOT NULL REFERENCES core.airlines (airline_id),
    aircraft_type_id integer REFERENCES core.aircraft_types (aircraft_type_id),
    status           text NOT NULL DEFAULT 'ACTIVE'
);

CREATE TABLE IF NOT EXISTS core.routes (
    route_id             integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    origin_airport_id    text NOT NULL REFERENCES core.airports (airport_id),
    dest_airport_id      text NOT NULL REFERENCES core.airports (airport_id),
    distance_km          integer NOT NULL CHECK (distance_km > 0),
    typical_duration_min integer,
    UNIQUE (origin_airport_id, dest_airport_id),
    CHECK (origin_airport_id <> dest_airport_id)           -- Business rule 1
);

CREATE TABLE IF NOT EXISTS core.flight_statuses (
    status_code text PRIMARY KEY,
    description text NOT NULL,
    sort_order  integer NOT NULL,
    is_final    boolean NOT NULL
);
CREATE TABLE IF NOT EXISTS core.status_transitions (       -- Business rule 3
    from_status text REFERENCES core.flight_statuses (status_code),
    to_status   text REFERENCES core.flight_statuses (status_code),
    PRIMARY KEY (from_status, to_status),
    CHECK (from_status <> to_status)
);

CREATE TABLE IF NOT EXISTS core.delay_reasons (
    reason_code text PRIMARY KEY,
    category    text NOT NULL,
    description text NOT NULL,
    bts_cancellation_code char(1) UNIQUE
);

CREATE TABLE IF NOT EXISTS core.flights (
    flight_id        uuid PRIMARY KEY,                     -- Business rule 4
    flight_number    text NOT NULL,
    flight_date      date NOT NULL,
    airline_id       integer NOT NULL REFERENCES core.airlines (airline_id),
    route_id         integer NOT NULL REFERENCES core.routes (route_id),
    aircraft_id      integer REFERENCES core.aircraft (aircraft_id),
    status_code      text NOT NULL REFERENCES core.flight_statuses (status_code),
    sched_dep_utc    timestamptz NOT NULL,                 -- Business rule 6 (UTC)
    sched_arr_utc    timestamptz NOT NULL,
    actual_dep_utc   timestamptz,
    actual_arr_utc   timestamptz,
    sched_dep_local  timestamp NOT NULL,
    sched_arr_local  timestamp NOT NULL,
    dep_delay_min    integer,
    arr_delay_min    integer,
    is_delayed       boolean NOT NULL,                     -- arrival delay >= 15 min
    cancellation_reason_code text REFERENCES core.delay_reasons (reason_code),
    data_source      text NOT NULL CHECK (data_source IN ('BTS', 'SIMULATOR')),   -- rule 7
    is_simulated     boolean NOT NULL,
    created_at_utc   timestamptz NOT NULL DEFAULT now(),
    UNIQUE (airline_id, flight_number, sched_dep_utc),
    CHECK (sched_arr_utc > sched_dep_utc),
    CHECK (is_simulated = (data_source = 'SIMULATOR'))
);
CREATE INDEX IF NOT EXISTS ix_flights_date ON core.flights (flight_date);
CREATE INDEX IF NOT EXISTS ix_flights_route ON core.flights (route_id);

CREATE TABLE IF NOT EXISTS core.flight_delays (
    flight_delay_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    flight_id       uuid NOT NULL REFERENCES core.flights (flight_id) ON DELETE CASCADE,
    reason_code     text NOT NULL REFERENCES core.delay_reasons (reason_code),
    delay_minutes   integer NOT NULL CHECK (delay_minutes > 0),
    UNIQUE (flight_id, reason_code)
);

CREATE TABLE IF NOT EXISTS core.weather_observations (
    observation_id  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    airport_id      text NOT NULL REFERENCES core.airports (airport_id),
    icao_code       char(4) NOT NULL,
    obs_time_utc    timestamptz NOT NULL,
    metar_type      text NOT NULL CHECK (metar_type IN ('METAR', 'SPECI')),
    temp_c          numeric(5,1) CHECK (temp_c BETWEEN -90 AND 60),
    dewpoint_c      numeric(5,1),
    wind_dir_deg    integer CHECK (wind_dir_deg BETWEEN 0 AND 360),
    wind_variable   boolean NOT NULL DEFAULT false,
    wind_speed_kt   integer CHECK (wind_speed_kt BETWEEN 0 AND 250),
    wind_gust_kt    integer,
    visibility_sm   numeric(5,2),
    visibility_plus boolean NOT NULL DEFAULT false,
    pressure_hpa    numeric(6,1),
    cloud_cover     text,
    flight_category text CHECK (flight_category IN ('VFR', 'MVFR', 'IFR', 'LIFR')),
    raw_metar       text NOT NULL,
    data_source     text NOT NULL DEFAULT 'AviationWeatherCenter',
    UNIQUE (airport_id, obs_time_utc, metar_type)
);

-- ---------------------------------------------------------------------
-- Reference values (fixed lists)
-- ---------------------------------------------------------------------
INSERT INTO core.flight_statuses VALUES
    ('SCHEDULED', 'Flight planned',                   1, false),
    ('DELAYED',   'Departure later than scheduled',   2, false),
    ('BOARDING',  'Passengers boarding',              3, false),
    ('DEPARTED',  'Left the gate',                    4, false),
    ('IN_AIR',    'Airborne',                         5, false),
    ('LANDED',    'Touched down',                     6, false),
    ('ARRIVED',   'At the arrival gate (completed)',  7, true),
    ('CANCELLED', 'Flight cancelled',                 8, true),
    ('DIVERTED',  'Landed at another airport',        9, true)
ON CONFLICT (status_code) DO NOTHING;

INSERT INTO core.status_transitions VALUES
    ('SCHEDULED', 'DELAYED'), ('SCHEDULED', 'BOARDING'), ('SCHEDULED', 'CANCELLED'),
    ('DELAYED',   'BOARDING'), ('DELAYED',  'CANCELLED'),
    ('BOARDING',  'DEPARTED'), ('BOARDING', 'CANCELLED'),
    ('DEPARTED',  'IN_AIR'),
    ('IN_AIR',    'LANDED'),   ('IN_AIR',   'DIVERTED'),
    ('LANDED',    'ARRIVED')
ON CONFLICT DO NOTHING;

INSERT INTO core.delay_reasons VALUES
    ('CARRIER',       'Airline',  'Maintenance, crew, cleaning, baggage, fueling', 'A'),
    ('WEATHER',       'Weather',  'Significant weather conditions',                'B'),
    ('NAS',           'System',   'National Air System: traffic, airport operations', 'C'),
    ('SECURITY',      'Security', 'Evacuation, security breach, screening lines',   'D'),
    ('LATE_AIRCRAFT', 'Airline',  'Previous flight with same aircraft arrived late', NULL)
ON CONFLICT (reason_code) DO NOTHING;

-- ---------------------------------------------------------------------
-- Helper functions used by the transforms (safe conversions: bad text -> NULL)
-- CASE guarantees the regex test runs BEFORE the cast, so a bad value never errors.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION staging.to_num(t text) RETURNS numeric
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN trim(t) ~ '^[-+]?[0-9]*\.?[0-9]+$' THEN trim(t)::numeric END
$$;

-- 'HHMM' local clock time -> minutes after midnight ('0530' -> 330, '2400' -> 1440)
CREATE OR REPLACE FUNCTION staging.hhmm_to_min(t text) RETURNS integer
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN trim(t) ~ '^[0-9]{1,4}$' THEN (
        SELECT CASE WHEN h <= 24 AND m < 60 AND h * 60 + m <= 1440 THEN h * 60 + m END
        FROM (SELECT substr(lpad(trim(t), 4, '0'), 1, 2)::int AS h,
                     substr(lpad(trim(t), 4, '0'), 3, 2)::int AS m) s)
    END
$$;

-- Latest result of every quality check (what the dashboard / pgAdmin should show)
CREATE OR REPLACE VIEW ops.latest_quality_checks AS
SELECT dataset, check_name, severity, passed, detail, checked_at_utc
FROM ops.quality_checks
WHERE checked_at_utc = (SELECT max(checked_at_utc) FROM ops.quality_checks)
ORDER BY passed, severity, dataset, check_name;
