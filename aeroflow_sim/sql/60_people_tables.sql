-- =====================================================================
-- AeroFlow · Part 2b · 60_people_tables.sql
-- ERD part 2: passengers, loyalty tiers, bookings, complaints, users & roles,
-- sessions, audit log, alerts - plus flight_weather (ERD part 1).
-- Passengers / bookings / complaints are SYNTHETIC (no real personal data):
-- every passenger row has is_synthetic = true and emails use example.com.
-- =====================================================================
CREATE EXTENSION IF NOT EXISTS pgcrypto;       -- password hashing + random tokens

-- ---------------------------------------------------------------- users & roles
CREATE TABLE IF NOT EXISTS core.roles (
    role_id     integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    role_name   text NOT NULL UNIQUE,
    description text NOT NULL,
    permissions jsonb NOT NULL                    -- e.g. ["flights:read", "complaints:write"]
);

CREATE TABLE IF NOT EXISTS core.users (
    user_id        integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    full_name      text NOT NULL,
    email          text NOT NULL UNIQUE CHECK (email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
    password_hash  text NOT NULL,                 -- bcrypt hash, never the plain password
    role_id        integer NOT NULL REFERENCES core.roles (role_id),
    is_active      boolean NOT NULL DEFAULT true,
    created_at_utc timestamptz NOT NULL DEFAULT now(),
    last_login_utc timestamptz
);

CREATE TABLE IF NOT EXISTS core.user_sessions (
    token_hash     text PRIMARY KEY,              -- sha256 of the token, the token itself is not stored
    user_id        integer NOT NULL REFERENCES core.users (user_id) ON DELETE CASCADE,
    created_at_utc timestamptz NOT NULL DEFAULT now(),
    expires_at_utc timestamptz NOT NULL
);

CREATE TABLE IF NOT EXISTS core.audit_log (
    audit_id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id        integer REFERENCES core.users (user_id),
    action         text NOT NULL,                 -- INSERT, UPDATE, DELETE, LOGIN, LOGIN_FAILED
    table_name     text,
    record_id      text,
    old_data       jsonb,
    new_data       jsonb,
    source         text NOT NULL,
    created_at_utc timestamptz NOT NULL DEFAULT now()
);

-- flight events can now point to the user who made the change
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'flight_events_user_fk') THEN
        ALTER TABLE core.flight_events ADD CONSTRAINT flight_events_user_fk
            FOREIGN KEY (user_id) REFERENCES core.users (user_id);
    END IF;
END $$;

-- ---------------------------------------------------------------- passengers
CREATE TABLE IF NOT EXISTS core.loyalty_tiers (
    tier_id           integer PRIMARY KEY,
    tier_name         text NOT NULL UNIQUE,
    min_points        integer NOT NULL UNIQUE CHECK (min_points >= 0),
    priority_boarding boolean NOT NULL,
    lounge_access     boolean NOT NULL
);
INSERT INTO core.loyalty_tiers VALUES
    (1, 'BASIC',         0, false, false),
    (2, 'SILVER',    10000, true,  false),
    (3, 'GOLD',      40000, true,  true),
    (4, 'PLATINUM', 100000, true,  true)
ON CONFLICT (tier_id) DO NOTHING;

CREATE SEQUENCE IF NOT EXISTS sim.passenger_seq;
CREATE TABLE IF NOT EXISTS core.passengers (
    passenger_id   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    passenger_no   bigint NOT NULL UNIQUE DEFAULT nextval('sim.passenger_seq'),
    first_name     text NOT NULL,
    last_name      text NOT NULL,
    gender         char(1) NOT NULL CHECK (gender IN ('F', 'M')),
    birth_date     date NOT NULL CHECK (birth_date BETWEEN DATE '1900-01-01' AND current_date),
    nationality    char(2) NOT NULL REFERENCES core.countries (country_code),
    tier_id        integer NOT NULL REFERENCES core.loyalty_tiers (tier_id),
    loyalty_points integer NOT NULL DEFAULT 0 CHECK (loyalty_points >= 0),
    email          text NOT NULL UNIQUE,
    phone          text,
    is_synthetic   boolean NOT NULL DEFAULT true CHECK (is_synthetic),
    created_at_utc timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS ix_passengers_tier ON core.passengers (tier_id);
CREATE INDEX IF NOT EXISTS ix_passengers_nationality ON core.passengers (nationality);

CREATE TABLE IF NOT EXISTS core.bookings (
    booking_id      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    passenger_id    uuid NOT NULL REFERENCES core.passengers (passenger_id),
    flight_id       uuid NOT NULL REFERENCES core.flights (flight_id) ON DELETE CASCADE,
    cabin_class     text NOT NULL CHECK (cabin_class IN ('FIRST', 'BUSINESS', 'ECONOMY')),
    seat_no         text NOT NULL CHECK (seat_no ~ '^[0-9]{1,2}[A-K]$'),
    fare_usd        numeric(10,2) NOT NULL CHECK (fare_usd > 0),
    booking_channel text NOT NULL CHECK (booking_channel IN ('WEB', 'APP', 'AGENT', 'AIRPORT')),
    status          text NOT NULL DEFAULT 'CONFIRMED'
                    CHECK (status IN ('CONFIRMED', 'BOARDED', 'NO_SHOW', 'COMPLETED', 'CANCELLED')),
    booked_at_utc   timestamptz NOT NULL,
    updated_at_utc  timestamptz NOT NULL DEFAULT now()
);
-- a seat can be taken by only one active booking, and a passenger books a flight once
CREATE UNIQUE INDEX IF NOT EXISTS ux_bookings_seat ON core.bookings (flight_id, seat_no) WHERE status <> 'CANCELLED';
CREATE UNIQUE INDEX IF NOT EXISTS ux_bookings_passenger ON core.bookings (flight_id, passenger_id) WHERE status <> 'CANCELLED';
CREATE INDEX IF NOT EXISTS ix_bookings_passenger ON core.bookings (passenger_id);
CREATE INDEX IF NOT EXISTS ix_bookings_flight ON core.bookings (flight_id, cabin_class);

-- ---------------------------------------------------------------- complaints
CREATE TABLE IF NOT EXISTS core.complaint_categories (
    category_id   integer PRIMARY KEY,
    category_name text NOT NULL UNIQUE,
    description   text NOT NULL
);
INSERT INTO core.complaint_categories VALUES
    (1, 'DELAY',        'Flight left or arrived late'),
    (2, 'CANCELLATION', 'Flight was cancelled'),
    (3, 'BAGGAGE',      'Lost, late or damaged baggage'),
    (4, 'STAFF',        'Staff behaviour or service'),
    (5, 'REFUND',       'Refund or compensation request'),
    (6, 'SEAT',         'Seat problems or downgrade'),
    (7, 'FOOD',         'Food and drinks on board'),
    (8, 'OTHER',        'Anything else')
ON CONFLICT (category_id) DO NOTHING;

CREATE TABLE IF NOT EXISTS core.complaint_status_transitions (     -- same idea as flight statuses
    from_status text NOT NULL,
    to_status   text NOT NULL,
    PRIMARY KEY (from_status, to_status)
);
INSERT INTO core.complaint_status_transitions VALUES
    ('OPEN', 'IN_PROGRESS'), ('OPEN', 'RESOLVED'), ('IN_PROGRESS', 'RESOLVED'),
    ('IN_PROGRESS', 'OPEN'), ('RESOLVED', 'CLOSED'), ('RESOLVED', 'IN_PROGRESS')
ON CONFLICT DO NOTHING;

CREATE TABLE IF NOT EXISTS core.complaints (
    complaint_id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    passenger_id          uuid NOT NULL REFERENCES core.passengers (passenger_id),
    flight_id             uuid REFERENCES core.flights (flight_id) ON DELETE CASCADE,
    booking_id            uuid REFERENCES core.bookings (booking_id) ON DELETE CASCADE,
    category_id           integer NOT NULL REFERENCES core.complaint_categories (category_id),
    predicted_category_id integer REFERENCES core.complaint_categories (category_id),  -- ML (later)
    model_id              integer,                                                   -- ML (later)
    complaint_text        text NOT NULL CHECK (length(complaint_text) >= 10),
    sentiment_score       numeric(4,3) CHECK (sentiment_score BETWEEN -1 AND 1),
    priority              text NOT NULL CHECK (priority IN ('LOW', 'MEDIUM', 'HIGH', 'URGENT')),
    status                text NOT NULL DEFAULT 'OPEN'
                          CHECK (status IN ('OPEN', 'IN_PROGRESS', 'RESOLVED', 'CLOSED')),
    assigned_to           integer REFERENCES core.users (user_id),
    channel               text NOT NULL DEFAULT 'WEB' CHECK (channel IN ('WEB', 'APP', 'EMAIL', 'AIRPORT')),
    created_at_utc        timestamptz NOT NULL,
    resolved_at_utc       timestamptz,
    CHECK (resolved_at_utc IS NULL OR resolved_at_utc >= created_at_utc),
    CHECK ((status IN ('RESOLVED', 'CLOSED')) = (resolved_at_utc IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS ix_complaints_status ON core.complaints (status);
CREATE INDEX IF NOT EXISTS ix_complaints_flight ON core.complaints (flight_id);
CREATE INDEX IF NOT EXISTS ix_complaints_booking ON core.complaints (booking_id);

CREATE TABLE IF NOT EXISTS core.complaint_updates (
    update_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    complaint_id   uuid NOT NULL REFERENCES core.complaints (complaint_id) ON DELETE CASCADE,
    user_id        integer REFERENCES core.users (user_id),
    old_status     text,
    new_status     text NOT NULL,
    note           text,
    created_at_utc timestamptz NOT NULL
);

-- ---------------------------------------------------------------- alerts
CREATE TABLE IF NOT EXISTS core.alerts (
    alert_id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    alert_type          text NOT NULL CHECK (alert_type IN ('BIG_DELAY', 'CANCELLATION', 'DIVERSION',
                         'BAD_WEATHER', 'DELAY_ANOMALY', 'GATE_UNAVAILABLE', 'PIPELINE_FAILURE')),
    severity            text NOT NULL CHECK (severity IN ('INFO', 'WARNING', 'CRITICAL')),
    flight_id           uuid REFERENCES core.flights (flight_id) ON DELETE CASCADE,
    airport_id          text REFERENCES core.airports (airport_id),
    run_id              bigint REFERENCES ops.pipeline_runs (run_id),
    message             text NOT NULL,
    details             jsonb,
    dedupe_key          text NOT NULL UNIQUE,      -- the same problem raises one alert only
    created_at_utc      timestamptz NOT NULL,
    acknowledged_by     integer REFERENCES core.users (user_id),
    acknowledged_at_utc timestamptz
);
CREATE INDEX IF NOT EXISTS ix_alerts_open ON core.alerts (created_at_utc) WHERE acknowledged_at_utc IS NULL;

-- ---------------------------------------------------------------- weather <-> flight
CREATE TABLE IF NOT EXISTS core.flight_weather (
    flight_id      uuid NOT NULL REFERENCES core.flights (flight_id) ON DELETE CASCADE,
    phase          text NOT NULL CHECK (phase IN ('DEPARTURE', 'ARRIVAL')),
    observation_id bigint NOT NULL REFERENCES core.weather_observations (observation_id) ON DELETE CASCADE,
    minutes_before integer NOT NULL CHECK (minutes_before BETWEEN 0 AND 60),
    PRIMARY KEY (flight_id, phase)
);

-- indexes for foreign-key lookups (created after their tables)
CREATE INDEX IF NOT EXISTS ix_complaint_updates_complaint ON core.complaint_updates (complaint_id);
CREATE INDEX IF NOT EXISTS ix_alerts_flight ON core.alerts (flight_id);
