-- =====================================================================
-- AeroFlow · Part 2 · 50_sim_tables.sql
-- Tables of the ERD used by the simulation (needs Part 1 to be loaded first):
--   core.terminals, core.gates, core.gate_assignments, core.flight_events
-- plus sim.planned_disruptions (what will happen to each simulated flight).
-- Safe to run many times.
-- =====================================================================
CREATE EXTENSION IF NOT EXISTS btree_gist;      -- needed for the gate EXCLUDE constraint
CREATE SCHEMA IF NOT EXISTS sim;

CREATE TABLE IF NOT EXISTS core.terminals (
    terminal_id   integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    airport_id    text NOT NULL REFERENCES core.airports (airport_id),
    terminal_code text NOT NULL,                         -- T1, T2 ...
    UNIQUE (airport_id, terminal_code)
);

CREATE TABLE IF NOT EXISTS core.gates (
    gate_id     integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    terminal_id integer NOT NULL REFERENCES core.terminals (terminal_id),
    gate_code   text NOT NULL,                           -- A12
    gate_type   text NOT NULL CHECK (gate_type IN ('CONTACT', 'REMOTE')),
    is_active   boolean NOT NULL DEFAULT true,
    UNIQUE (terminal_id, gate_code)
);

-- Business rule 2: a gate can never hold two flights at the same time.
-- EXCLUDE = "no two ACTIVE rows with the same gate_id may have overlapping time ranges".
-- PostgreSQL itself refuses the second booking - no application code can bypass it.
CREATE TABLE IF NOT EXISTS core.gate_assignments (
    assignment_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    gate_id         integer NOT NULL REFERENCES core.gates (gate_id),
    flight_id       uuid NOT NULL REFERENCES core.flights (flight_id) ON DELETE CASCADE,
    start_utc       timestamptz NOT NULL,
    end_utc         timestamptz NOT NULL,
    is_active       boolean NOT NULL DEFAULT true,
    assigned_at_utc timestamptz NOT NULL DEFAULT now(),
    CHECK (end_utc > start_utc),
    CONSTRAINT no_gate_overlap EXCLUDE USING gist
        (gate_id WITH =, tstzrange(start_utc, end_utc) WITH &&) WHERE (is_active)
);
-- a flight has at most one active gate
CREATE UNIQUE INDEX IF NOT EXISTS ux_one_active_gate_per_flight
    ON core.gate_assignments (flight_id) WHERE is_active;

-- Business rule 5: every change is recorded with its time, source and an event id.
-- Rows are only ever INSERTED here (append-only history).
CREATE TABLE IF NOT EXISTS core.flight_events (
    event_id        uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    flight_id       uuid NOT NULL REFERENCES core.flights (flight_id) ON DELETE CASCADE,
    sequence_no     integer NOT NULL,                    -- 1, 2, 3 ... per flight
    event_type      text NOT NULL,                       -- CREATED, DELAYED, GATE_CHANGED ...
    old_value       jsonb,
    new_value       jsonb,
    event_time_utc  timestamptz NOT NULL,                -- when it happened (simulation clock)
    source          text NOT NULL,                       -- SIMULATOR, API, SQL ...
    user_id         integer,                             -- FK to users comes with the users part
    ingested_at_utc timestamptz NOT NULL DEFAULT now(),  -- when it was written (real clock)
    UNIQUE (flight_id, sequence_no)
);
CREATE INDEX IF NOT EXISTS ix_flight_events_ingested ON core.flight_events (ingested_at_utc);
CREATE INDEX IF NOT EXISTS ix_flights_sim_status ON core.flights (status_code, sched_dep_utc) WHERE is_simulated;

-- What will happen to each simulated flight, decided when the flight is created
-- (rates and delay sizes copied from the real BTS data) and applied by sim.tick().
CREATE TABLE IF NOT EXISTS sim.planned_disruptions (
    plan_id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    flight_id      uuid NOT NULL REFERENCES core.flights (flight_id) ON DELETE CASCADE,
    kind           text NOT NULL CHECK (kind IN ('DELAY', 'CANCEL', 'GATE_CHANGE', 'DIVERT')),
    minutes        integer,
    reason_code    text REFERENCES core.delay_reasons (reason_code),
    trigger_at_utc timestamptz NOT NULL,
    applied_at_utc timestamptz,
    outcome        text
);
CREATE INDEX IF NOT EXISTS ix_plans_due ON sim.planned_disruptions (trigger_at_utc) WHERE applied_at_utc IS NULL;

-- Foreign-key lookups (deleting/reloading flights stays fast)
CREATE INDEX IF NOT EXISTS ix_gate_assignments_flight ON core.gate_assignments (flight_id);
CREATE INDEX IF NOT EXISTS ix_planned_disruptions_flight ON sim.planned_disruptions (flight_id);
