-- =====================================================================
-- AeroFlow · Part 2b · 61_people_rules.sql
-- Rules enforced by triggers (they apply to the simulator, the API and pgAdmin):
--   * loyalty tier always matches the points                (passengers)
--   * a cabin can never be overbooked; no booking on a closed flight
--   * a complaint about a flight needs a booking on that flight
--   * complaint status follows core.complaint_status_transitions,
--     and every status change is written to complaint_updates
--   * audit log for every manual change (API / SQL, not the bulk simulator)
--   * flight status drives the bookings (boarded, completed, cancelled),
--     loyalty points and complaints
--   * alerts: big delay, cancellation, diversion, no gate, pipeline failure
-- =====================================================================

-- ---------------------------------------------------------------- loyalty tier
CREATE OR REPLACE FUNCTION sim.trg_passenger_tier() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    SELECT tier_id INTO NEW.tier_id FROM core.loyalty_tiers
    WHERE min_points <= NEW.loyalty_points ORDER BY min_points DESC LIMIT 1;
    RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS passenger_tier ON core.passengers;
CREATE TRIGGER passenger_tier BEFORE INSERT OR UPDATE OF loyalty_points, tier_id ON core.passengers
    FOR EACH ROW EXECUTE FUNCTION sim.trg_passenger_tier();

-- ---------------------------------------------------------------- bookings
CREATE OR REPLACE FUNCTION sim.trg_booking_check() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_status text; v_sim boolean; v_capacity integer; v_used integer;
BEGIN
    NEW.updated_at_utc := now();
    IF NEW.status = 'CANCELLED' THEN RETURN NEW; END IF;
    IF TG_OP = 'UPDATE' AND OLD.status <> 'CANCELLED' AND NEW.cabin_class = OLD.cabin_class
       AND NEW.flight_id = OLD.flight_id THEN
        RETURN NEW;                                   -- status change on the same seat: no recount
    END IF;

    SELECT f.status_code, f.is_simulated,
           CASE NEW.cabin_class WHEN 'FIRST' THEN t.seats_first
                                WHEN 'BUSINESS' THEN t.seats_business ELSE t.seats_economy END
    INTO v_status, v_sim, v_capacity
    FROM core.flights f LEFT JOIN core.aircraft a USING (aircraft_id)
    LEFT JOIN core.aircraft_types t ON t.aircraft_type_id = a.aircraft_type_id
    WHERE f.flight_id = NEW.flight_id;

    IF NOT v_sim THEN
        RAISE EXCEPTION 'Bookings are only possible on simulated flights' USING ERRCODE = 'check_violation';
    END IF;
    IF v_capacity IS NULL OR v_capacity = 0 THEN
        RAISE EXCEPTION 'Flight has no % cabin (or no aircraft yet)', NEW.cabin_class
            USING ERRCODE = 'check_violation';
    END IF;
    IF TG_OP = 'INSERT' AND sim.source() <> 'SIMULATOR'
       AND v_status NOT IN ('SCHEDULED', 'DELAYED') THEN
        RAISE EXCEPTION 'Cannot book a flight that is %', v_status USING ERRCODE = 'check_violation';
    END IF;

    -- the bulk simulator builds seats from the aircraft capacity, so it can never overbook
    -- (verified by the quality check 'no cabin overbooked'); everyone else is counted here
    IF sim.source() = 'SIMULATOR' THEN RETURN NEW; END IF;
    SELECT count(*) INTO v_used FROM core.bookings
    WHERE flight_id = NEW.flight_id AND cabin_class = NEW.cabin_class AND status <> 'CANCELLED'
      AND booking_id <> NEW.booking_id;
    IF v_used >= v_capacity THEN
        RAISE EXCEPTION '% cabin is full (% seats)', NEW.cabin_class, v_capacity
            USING ERRCODE = 'check_violation';
    END IF;
    -- a passenger cannot be on two flights at the same time (2h buffer)
    IF EXISTS (SELECT 1 FROM core.bookings b2 JOIN core.flights f2 ON f2.flight_id = b2.flight_id
               JOIN core.flights f ON f.flight_id = NEW.flight_id
               WHERE b2.passenger_id = NEW.passenger_id AND b2.status <> 'CANCELLED'
                 AND b2.booking_id <> NEW.booking_id AND b2.flight_id <> NEW.flight_id
                 AND tstzrange(f2.sched_dep_utc - interval '2 hours', f2.sched_arr_utc + interval '2 hours')
                  && tstzrange(f.sched_dep_utc, f.sched_arr_utc)) THEN
        RAISE EXCEPTION 'Passenger already has a flight at that time' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS booking_check ON core.bookings;
CREATE TRIGGER booking_check BEFORE INSERT OR UPDATE ON core.bookings
    FOR EACH ROW EXECUTE FUNCTION sim.trg_booking_check();

-- ---------------------------------------------------------------- complaints
CREATE OR REPLACE FUNCTION sim.trg_complaint_before() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.flight_id IS NOT NULL THEN
            SELECT b.booking_id INTO NEW.booking_id FROM core.bookings b
            WHERE b.flight_id = NEW.flight_id AND b.passenger_id = NEW.passenger_id
            ORDER BY b.booked_at_utc DESC LIMIT 1;
            IF NEW.booking_id IS NULL THEN
                RAISE EXCEPTION 'Passenger % has no booking on flight %', NEW.passenger_id, NEW.flight_id
                    USING ERRCODE = 'check_violation';
            END IF;
        END IF;
        NEW.created_at_utc := COALESCE(NEW.created_at_utc, sim.clock());
        RETURN NEW;
    END IF;

    IF NEW.status IS DISTINCT FROM OLD.status THEN
        IF NOT EXISTS (SELECT 1 FROM core.complaint_status_transitions
                       WHERE from_status = OLD.status AND to_status = NEW.status) THEN
            RAISE EXCEPTION 'Invalid complaint status change % -> %', OLD.status, NEW.status
                USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.status = 'RESOLVED' THEN
            NEW.resolved_at_utc := GREATEST(sim.clock(), NEW.created_at_utc);
        ELSIF NEW.status IN ('OPEN', 'IN_PROGRESS') THEN
            NEW.resolved_at_utc := NULL;          -- re-opened
        END IF;
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION sim.trg_complaint_after() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' OR NEW.status IS DISTINCT FROM OLD.status THEN
        INSERT INTO core.complaint_updates (complaint_id, user_id, old_status, new_status, note, created_at_utc)
        VALUES (NEW.complaint_id,
                COALESCE(NULLIF(current_setting('aeroflow.user_id', true), '')::integer, NEW.assigned_to),
                CASE WHEN TG_OP = 'UPDATE' THEN OLD.status END, NEW.status,
                NULLIF(current_setting('aeroflow.note', true), ''),
                GREATEST(sim.clock(), NEW.created_at_utc));
    END IF;
    RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS complaint_before ON core.complaints;
CREATE TRIGGER complaint_before BEFORE INSERT OR UPDATE ON core.complaints
    FOR EACH ROW EXECUTE FUNCTION sim.trg_complaint_before();
DROP TRIGGER IF EXISTS complaint_after ON core.complaints;
CREATE TRIGGER complaint_after AFTER INSERT OR UPDATE ON core.complaints
    FOR EACH ROW EXECUTE FUNCTION sim.trg_complaint_after();

-- ---------------------------------------------------------------- audit log
-- Logs manual changes (API, pgAdmin). The bulk simulator is skipped: its changes
-- are already in flight_events / complaint_updates, and logging millions of
-- generated rows would only fill the disk.
CREATE OR REPLACE FUNCTION sim.trg_audit() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_old jsonb; v_new jsonb; v_pk text := TG_ARGV[0];
BEGIN
    IF sim.source() = 'SIMULATOR' THEN RETURN NULL; END IF;
    v_old := CASE WHEN TG_OP IN ('UPDATE', 'DELETE') THEN to_jsonb(OLD) - 'password_hash' - 'last_login_utc' END;
    v_new := CASE WHEN TG_OP IN ('INSERT', 'UPDATE') THEN to_jsonb(NEW) - 'password_hash' - 'last_login_utc' END;
    IF TG_OP = 'UPDATE' AND v_old = v_new THEN RETURN NULL; END IF;   -- e.g. only the last login time changed
    INSERT INTO core.audit_log (user_id, action, table_name, record_id, old_data, new_data, source)
    VALUES (NULLIF(current_setting('aeroflow.user_id', true), '')::integer, TG_OP,
            TG_TABLE_SCHEMA || '.' || TG_TABLE_NAME, COALESCE(v_new, v_old) ->> v_pk,
            v_old, v_new, sim.source());
    RETURN NULL;
END $$;

DO $$ DECLARE t record; BEGIN
    FOR t IN SELECT * FROM (VALUES ('passengers', 'passenger_id'), ('bookings', 'booking_id'),
                                   ('complaints', 'complaint_id'), ('users', 'user_id'),
                                   ('roles', 'role_id'), ('alerts', 'alert_id')) v(tbl, pk) LOOP
        EXECUTE format('DROP TRIGGER IF EXISTS audit ON core.%I', t.tbl);
        EXECUTE format('CREATE TRIGGER audit AFTER INSERT OR UPDATE OR DELETE ON core.%I
                        FOR EACH ROW EXECUTE FUNCTION sim.trg_audit(%L)', t.tbl, t.pk);
    END LOOP;
END $$;

-- ---------------------------------------------------------------- alerts helper
CREATE OR REPLACE FUNCTION sim.raise_alert(p_type text, p_severity text, p_key text, p_message text,
                                           p_flight uuid DEFAULT NULL, p_airport text DEFAULT NULL,
                                           p_details jsonb DEFAULT NULL, p_run bigint DEFAULT NULL)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO core.alerts (alert_type, severity, flight_id, airport_id, run_id, message, details,
                             dedupe_key, created_at_utc)
    VALUES (p_type, p_severity, p_flight, p_airport, p_run, p_message, p_details, p_key, sim.clock())
    ON CONFLICT (dedupe_key) DO UPDATE
    SET severity = EXCLUDED.severity, message = EXCLUDED.message, details = EXCLUDED.details
    WHERE core.alerts.severity <> EXCLUDED.severity;          -- e.g. a delay that keeps growing
$$;

-- ---------------------------------------------------------------- flight -> people & alerts
CREATE OR REPLACE FUNCTION sim.trg_flight_people() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_flight text; v_route text;
BEGIN
    SELECT al.iata_code || NEW.flight_number, o.iata_code || '->' || d.iata_code
    INTO v_flight, v_route
    FROM core.airlines al, core.routes r
    JOIN core.airports o ON o.airport_id = r.origin_airport_id
    JOIN core.airports d ON d.airport_id = r.dest_airport_id
    WHERE al.airline_id = NEW.airline_id AND r.route_id = NEW.route_id;

    -- alerts
    IF COALESCE(NEW.dep_delay_min, 0) >= 60 AND COALESCE(OLD.dep_delay_min, 0) < 60
       OR (COALESCE(NEW.dep_delay_min, 0) >= 180 AND COALESCE(OLD.dep_delay_min, 0) < 180) THEN
        PERFORM sim.raise_alert('BIG_DELAY',
            CASE WHEN NEW.dep_delay_min >= 180 THEN 'CRITICAL' ELSE 'WARNING' END,
            'BIG_DELAY:' || NEW.flight_id,
            format('Flight %s (%s) delayed %s min', v_flight, v_route, NEW.dep_delay_min),
            NEW.flight_id, NULL, jsonb_build_object('delay_min', NEW.dep_delay_min));
    END IF;

    IF NEW.status_code IS NOT DISTINCT FROM OLD.status_code THEN RETURN NULL; END IF;

    IF NEW.status_code = 'CANCELLED' THEN
        PERFORM sim.raise_alert('CANCELLATION', 'WARNING', 'CANCEL:' || NEW.flight_id,
            format('Flight %s (%s) cancelled: %s', v_flight, v_route, COALESCE(NEW.cancellation_reason_code, '?')),
            NEW.flight_id);
    ELSIF NEW.status_code = 'DIVERTED' THEN
        PERFORM sim.raise_alert('DIVERSION', 'CRITICAL', 'DIVERT:' || NEW.flight_id,
            format('Flight %s (%s) diverted', v_flight, v_route), NEW.flight_id);
    END IF;

    -- bookings follow the flight
    IF NEW.status_code = 'BOARDING' THEN          -- about 3% of passengers do not show up
        UPDATE core.bookings SET status = CASE WHEN random() < 0.03 THEN 'NO_SHOW' ELSE 'BOARDED' END
        WHERE flight_id = NEW.flight_id AND status = 'CONFIRMED';
    ELSIF NEW.status_code IN ('ARRIVED', 'DIVERTED') THEN
        UPDATE core.bookings SET status = 'COMPLETED'
        WHERE flight_id = NEW.flight_id AND status IN ('BOARDED', 'CONFIRMED');
        -- loyalty points: 1 point per 4 km flown (business x2, first x3)
        UPDATE core.passengers p
        SET loyalty_points = p.loyalty_points + x.points
        FROM (SELECT b.passenger_id,
                     (r.distance_km / 4.0 * CASE b.cabin_class WHEN 'FIRST' THEN 3 WHEN 'BUSINESS' THEN 2 ELSE 1 END)::int AS points
              FROM core.bookings b JOIN core.routes r ON r.route_id = NEW.route_id
              WHERE b.flight_id = NEW.flight_id AND b.status = 'COMPLETED') x
        WHERE p.passenger_id = x.passenger_id;
        PERFORM sim.generate_complaints(NEW.flight_id);
    ELSIF NEW.status_code = 'CANCELLED' THEN
        UPDATE core.bookings SET status = 'CANCELLED'
        WHERE flight_id = NEW.flight_id AND status IN ('CONFIRMED', 'BOARDED');
        PERFORM sim.generate_complaints(NEW.flight_id);
    END IF;
    RETURN NULL;
END $$;

DROP TRIGGER IF EXISTS flight_people ON core.flights;
CREATE TRIGGER flight_people AFTER UPDATE ON core.flights
    FOR EACH ROW WHEN (NEW.is_simulated AND (NEW.status_code IS DISTINCT FROM OLD.status_code
                                             OR NEW.dep_delay_min IS DISTINCT FROM OLD.dep_delay_min))
    EXECUTE FUNCTION sim.trg_flight_people();

-- no gate available -> alert
CREATE OR REPLACE FUNCTION sim.trg_event_alert() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM sim.raise_alert('GATE_UNAVAILABLE', 'WARNING', 'NOGATE:' || NEW.flight_id,
                            'No free gate for flight ' || NEW.flight_id, NEW.flight_id, NULL, NEW.new_value);
    RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS event_alert ON core.flight_events;
CREATE TRIGGER event_alert AFTER INSERT ON core.flight_events
    FOR EACH ROW WHEN (NEW.event_type = 'GATE_UNAVAILABLE') EXECUTE FUNCTION sim.trg_event_alert();

-- a failed pipeline step (Part 1 or Part 2) -> critical alert
CREATE OR REPLACE FUNCTION sim.trg_pipeline_alert() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM sim.raise_alert('PIPELINE_FAILURE', 'CRITICAL', 'PIPELINE:' || NEW.run_id,
                            format('Pipeline step %s / %s failed', NEW.pipeline_name, NEW.task_name),
                            NULL, NULL, jsonb_build_object('error', NEW.error_message), NEW.run_id);
    RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS pipeline_alert ON ops.pipeline_runs;
CREATE TRIGGER pipeline_alert AFTER INSERT ON ops.pipeline_runs
    FOR EACH ROW WHEN (NEW.status = 'FAILED') EXECUTE FUNCTION sim.trg_pipeline_alert();
