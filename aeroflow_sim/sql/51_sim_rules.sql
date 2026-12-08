-- =====================================================================
-- AeroFlow · Part 2 · 51_sim_rules.sql
-- Business rules enforced INSIDE PostgreSQL with triggers, so they hold no
-- matter who changes the data (simulator, API, pgAdmin, another script):
--   * rule 3: a status change must exist in core.status_transitions
--   * rule 5: every change of a simulated flight / gate -> core.flight_events
--   * real BTS flights are read-only (the simulation may never edit real data)
-- Session settings used (all optional):
--   aeroflow.source   -> who made the change   (default 'SQL')
--   aeroflow.sim_time -> simulation clock time  (default now())
--   aeroflow.user_id  -> logged-in user id
-- =====================================================================
CREATE OR REPLACE FUNCTION sim.clock() RETURNS timestamptz LANGUAGE sql STABLE AS $$
    SELECT COALESCE(NULLIF(current_setting('aeroflow.sim_time', true), '')::timestamptz, now())
$$;

CREATE OR REPLACE FUNCTION sim.source() RETURNS text LANGUAGE sql STABLE AS $$
    SELECT COALESCE(NULLIF(current_setting('aeroflow.source', true), ''), 'SQL')
$$;

-- Append one event. sequence_no is 1, 2, 3 ... per flight (advisory lock = no gaps/clashes).
CREATE OR REPLACE FUNCTION sim.log_event(p_flight uuid, p_type text, p_old jsonb, p_new jsonb)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v_seq integer; v_id uuid;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext(p_flight::text));
    SELECT COALESCE(max(sequence_no), 0) + 1 INTO v_seq
    FROM core.flight_events WHERE flight_id = p_flight;
    INSERT INTO core.flight_events (flight_id, sequence_no, event_type, old_value, new_value,
                                    event_time_utc, source, user_id)
    VALUES (p_flight, v_seq, p_type, p_old, p_new, sim.clock(), sim.source(),
            NULLIF(current_setting('aeroflow.user_id', true), '')::integer)
    RETURNING event_id INTO v_id;
    RETURN v_id;
END $$;

-- ------------------------------------------------------------ BEFORE UPDATE on flights
CREATE OR REPLACE FUNCTION sim.trg_flights_before_update() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_eff_dep timestamptz;
BEGIN
    -- real data is read-only
    IF NOT OLD.is_simulated THEN
        IF COALESCE(current_setting('aeroflow.allow_real_update', true), '') <> 'on' THEN
            RAISE EXCEPTION 'Real BTS flights are read-only (flight %)', OLD.flight_id
                USING ERRCODE = 'insufficient_privilege';
        END IF;
        RETURN NEW;
    END IF;

    IF NEW.status_code IS DISTINCT FROM OLD.status_code THEN
        -- Business rule 3
        IF NOT EXISTS (SELECT 1 FROM core.status_transitions
                       WHERE from_status = OLD.status_code AND to_status = NEW.status_code) THEN
            RAISE EXCEPTION 'Invalid status transition % -> % (flight %)',
                OLD.status_code, NEW.status_code, OLD.flight_id USING ERRCODE = 'check_violation';
        END IF;
        -- fill actual times consistently, whoever made the change
        v_eff_dep := NEW.sched_dep_utc + make_interval(mins => COALESCE(NEW.dep_delay_min, 0));
        IF NEW.status_code = 'DEPARTED' THEN
            NEW.actual_dep_utc := COALESCE(NEW.actual_dep_utc, v_eff_dep);
        ELSIF NEW.status_code = 'LANDED' THEN
            -- in the air a flight gains or loses a few minutes (-10 .. +15)
            NEW.arr_delay_min := COALESCE(NEW.arr_delay_min,
                                          COALESCE(NEW.dep_delay_min, 0) + floor(random() * 26)::int - 10);
        ELSIF NEW.status_code = 'ARRIVED' THEN
            NEW.arr_delay_min  := COALESCE(NEW.arr_delay_min, COALESCE(NEW.dep_delay_min, 0));
            NEW.actual_arr_utc := COALESCE(NEW.actual_arr_utc,
                                           NEW.sched_arr_utc + make_interval(mins => NEW.arr_delay_min));
            NEW.is_delayed     := NEW.arr_delay_min >= 15;
        ELSIF NEW.status_code = 'CANCELLED' THEN
            NEW.actual_dep_utc := NULL;
            NEW.actual_arr_utc := NULL;
            NEW.is_delayed     := false;
        END IF;
    END IF;
    RETURN NEW;
END $$;

-- ------------------------------------------------------------ AFTER INSERT/UPDATE on flights
CREATE OR REPLACE FUNCTION sim.trg_flights_after() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_old jsonb; v_new jsonb; v_type text;
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM sim.log_event(NEW.flight_id, 'CREATED', NULL, to_jsonb(NEW) - 'created_at_utc');
        RETURN NEW;
    END IF;

    -- keep only the columns that changed
    SELECT jsonb_object_agg(n.key, o.value), jsonb_object_agg(n.key, n.value)
    INTO v_old, v_new
    FROM jsonb_each(to_jsonb(NEW)) n JOIN jsonb_each(to_jsonb(OLD)) o USING (key)
    WHERE n.value IS DISTINCT FROM o.value;
    IF v_new IS NULL THEN RETURN NEW; END IF;

    v_type := CASE
        WHEN NEW.status_code IS DISTINCT FROM OLD.status_code THEN
             CASE NEW.status_code WHEN 'CANCELLED' THEN 'CANCELLED' WHEN 'DELAYED' THEN 'DELAYED'
                                  WHEN 'DIVERTED' THEN 'DIVERTED' ELSE 'STATUS_CHANGED' END
        WHEN NEW.dep_delay_min IS DISTINCT FROM OLD.dep_delay_min THEN 'DELAY_UPDATED'
        WHEN NEW.aircraft_id IS DISTINCT FROM OLD.aircraft_id THEN 'AIRCRAFT_ASSIGNED'
        WHEN NEW.sched_dep_utc IS DISTINCT FROM OLD.sched_dep_utc THEN 'RESCHEDULED'
        ELSE 'UPDATED' END;
    PERFORM sim.log_event(NEW.flight_id, v_type, v_old, v_new);

    -- a cancelled flight frees its gate
    IF NEW.status_code = 'CANCELLED' AND OLD.status_code <> 'CANCELLED' THEN
        UPDATE core.gate_assignments SET is_active = false
        WHERE flight_id = NEW.flight_id AND is_active;
    END IF;
    RETURN NEW;
END $$;

-- ------------------------------------------------------------ AFTER INSERT on gate_assignments
CREATE OR REPLACE FUNCTION sim.trg_gate_assigned() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_new text; v_prev text;
BEGIN
    SELECT t.terminal_code || '-' || g.gate_code INTO v_new
    FROM core.gates g JOIN core.terminals t USING (terminal_id) WHERE g.gate_id = NEW.gate_id;

    SELECT t.terminal_code || '-' || g.gate_code INTO v_prev
    FROM core.gate_assignments ga JOIN core.gates g USING (gate_id) JOIN core.terminals t USING (terminal_id)
    WHERE ga.flight_id = NEW.flight_id AND ga.assignment_id <> NEW.assignment_id
    ORDER BY ga.assignment_id DESC LIMIT 1;

    PERFORM sim.log_event(NEW.flight_id,
        CASE WHEN v_prev IS NULL THEN 'GATE_ASSIGNED' ELSE 'GATE_CHANGED' END,
        CASE WHEN v_prev IS NULL THEN NULL ELSE jsonb_build_object('gate', v_prev) END,
        jsonb_build_object('gate', v_new, 'gate_id', NEW.gate_id,
                           'from_utc', NEW.start_utc, 'to_utc', NEW.end_utc));
    RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS flights_before_update ON core.flights;
CREATE TRIGGER flights_before_update BEFORE UPDATE ON core.flights
    FOR EACH ROW EXECUTE FUNCTION sim.trg_flights_before_update();

DROP TRIGGER IF EXISTS flights_after_insert ON core.flights;
CREATE TRIGGER flights_after_insert AFTER INSERT ON core.flights
    FOR EACH ROW WHEN (NEW.is_simulated) EXECUTE FUNCTION sim.trg_flights_after();

DROP TRIGGER IF EXISTS flights_after_update ON core.flights;
CREATE TRIGGER flights_after_update AFTER UPDATE ON core.flights
    FOR EACH ROW WHEN (NEW.is_simulated) EXECUTE FUNCTION sim.trg_flights_after();

DROP TRIGGER IF EXISTS gate_assigned ON core.gate_assignments;
CREATE TRIGGER gate_assigned AFTER INSERT ON core.gate_assignments
    FOR EACH ROW EXECUTE FUNCTION sim.trg_gate_assigned();
