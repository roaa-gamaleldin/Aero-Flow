-- =====================================================================
-- AeroFlow · Part 2 · 52_sim_engine.sql
-- The whole simulation is SQL functions you can call from pgAdmin:
--   SELECT sim.build_network();                    terminals, gates, routes, BTS profile
--   SELECT sim.generate_flights('2026-12-01', 3000);  create simulated flights
--   SELECT sim.tick();                             move the world to "now"
--   SELECT sim.fast_forward(from, to, '5 min');    run many ticks quickly
--   SELECT sim.delay_flight(id, 30, 'WEATHER');    manual operations
--   SELECT sim.cancel_flight(id, 'CARRIER');
--   SELECT sim.change_gate(id);
--   SELECT sim.set_status(id, 'BOARDING');
-- =====================================================================

-- Great-circle distance in km
CREATE OR REPLACE FUNCTION sim.haversine_km(lat1 float8, lon1 float8, lat2 float8, lon2 float8)
RETURNS float8 LANGUAGE sql IMMUTABLE AS $$
    SELECT 2 * 6371 * asin(sqrt(
        power(sin(radians(lat2 - lat1) / 2), 2) +
        cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lon2 - lon1) / 2), 2)))
$$;

-- =====================================================================
-- 1) Network: terminals + gates for every network airport, routes, BTS profile
-- =====================================================================
CREATE OR REPLACE FUNCTION sim.build_network() RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_terms int; v_gates int; v_routes int;
BEGIN
    -- Terminals: hubs 3, other airports 1-2 (deterministic from the airport id)
    INSERT INTO core.terminals (airport_id, terminal_code)
    SELECT a.airport_id, 'T' || n
    FROM core.airports a
    CROSS JOIN LATERAL generate_series(1, CASE WHEN a.is_hub THEN 3
                                               ELSE 1 + abs(hashtext(a.airport_id)) % 2 END) n
    WHERE a.is_network
    ON CONFLICT (airport_id, terminal_code) DO NOTHING;
    GET DIAGNOSTICS v_terms = ROW_COUNT;

    -- Gates: hubs 25 per terminal, others 6-20. Letter = terminal (A, B, C), ~85% contact gates
    INSERT INTO core.gates (terminal_id, gate_code, gate_type)
    SELECT t.terminal_id,
           chr(64 + substr(t.terminal_code, 2)::int) || g,
           CASE WHEN abs(hashtext(t.terminal_id || '-' || g)) % 100 < 85 THEN 'CONTACT' ELSE 'REMOTE' END
    FROM core.terminals t JOIN core.airports a USING (airport_id)
    CROSS JOIN LATERAL generate_series(1, CASE WHEN a.is_hub THEN 25
                                               ELSE 6 + abs(hashtext(a.airport_id || 'g')) % 15 END) g
    ON CONFLICT (terminal_id, gate_code) DO NOTHING;
    GET DIAGNOSTICS v_gates = ROW_COUNT;

    -- Routes between network airports (real BTS routes are kept as they are):
    --   each airport -> its 6 nearest airports and its 4 nearest hubs (min 150 km)
    --   every hub    -> every other hub
    WITH a AS (
        SELECT airport_id, latitude::float8 AS lat, longitude::float8 AS lon, is_hub
        FROM core.airports WHERE is_network
    ), d AS (
        SELECT x.airport_id AS o, y.airport_id AS dst, y.is_hub AS dst_hub, x.is_hub AS o_hub,
               sim.haversine_km(x.lat, x.lon, y.lat, y.lon) AS km
        FROM a x JOIN a y ON x.airport_id <> y.airport_id
    ), ranked AS (
        SELECT d.*, row_number() OVER (PARTITION BY o ORDER BY km) AS rn_all,
                    row_number() OVER (PARTITION BY o, dst_hub ORDER BY km) AS rn_hub
        FROM d WHERE km >= 150
    ), picked AS (
        SELECT o, dst, km FROM ranked
        WHERE rn_all <= 6 OR (dst_hub AND rn_hub <= 4) OR (o_hub AND dst_hub)
    ), both_ways AS (
        SELECT o, dst, km FROM picked UNION SELECT dst, o, km FROM picked
    )
    INSERT INTO core.routes (origin_airport_id, dest_airport_id, distance_km, typical_duration_min)
    SELECT o, dst, round(km)::int, round(km / 780.0 * 60 + 30)::int      -- ~780 km/h + 30 min taxi
    FROM both_ways
    ON CONFLICT (origin_airport_id, dest_airport_id) DO NOTHING;
    GET DIAGNOSTICS v_routes = ROW_COUNT;

    -- Real-world behaviour copied from BTS (used to decide delays / cancellations)
    DROP TABLE IF EXISTS sim.bts_profile;
    CREATE TABLE sim.bts_profile AS
    SELECT COALESCE(avg((status_code = 'CANCELLED')::int), 0.015)::float8                AS p_cancel,
           COALESCE(avg((status_code = 'DIVERTED')::int), 0.002)::float8                 AS p_divert,
           COALESCE(avg((dep_delay_min >= 15)::int) FILTER (WHERE status_code <> 'CANCELLED'), 0.2)::float8
                                                                                         AS p_delay,
           count(*)                                                                      AS bts_flights
    FROM core.flights WHERE data_source = 'BTS';

    DROP TABLE IF EXISTS sim.bts_delay_samples;
    CREATE TABLE sim.bts_delay_samples AS
    SELECT row_number() OVER () AS sample_id, f.dep_delay_min AS minutes,
           COALESCE(d.reason_code, 'CARRIER') AS reason_code
    FROM core.flights f
    LEFT JOIN LATERAL (SELECT reason_code FROM core.flight_delays fd
                       WHERE fd.flight_id = f.flight_id ORDER BY delay_minutes DESC LIMIT 1) d ON true
    WHERE f.data_source = 'BTS' AND f.dep_delay_min BETWEEN 15 AND 600;
    IF NOT EXISTS (SELECT 1 FROM sim.bts_delay_samples) THEN      -- no BTS data loaded
        INSERT INTO sim.bts_delay_samples VALUES (1, 30, 'CARRIER'), (2, 45, 'WEATHER'), (3, 20, 'NAS');
    END IF;

    DROP TABLE IF EXISTS sim.bts_cancel_samples;
    CREATE TABLE sim.bts_cancel_samples AS
    SELECT row_number() OVER () AS sample_id, cancellation_reason_code AS reason_code
    FROM core.flights WHERE data_source = 'BTS' AND cancellation_reason_code IS NOT NULL;
    IF NOT EXISTS (SELECT 1 FROM sim.bts_cancel_samples) THEN
        INSERT INTO sim.bts_cancel_samples VALUES (1, 'CARRIER'), (2, 'WEATHER');
    END IF;

    RETURN jsonb_build_object('terminals_added', v_terms, 'gates_added', v_gates,
                              'routes_added', v_routes,
                              'profile', (SELECT to_jsonb(p) FROM sim.bts_profile p));
END $$;

-- =====================================================================
-- 2) Gates
-- =====================================================================
-- Give a flight a free departure gate at its origin airport.
-- Gate is reserved from 50 min before to 10 min after the (delayed) departure.
CREATE OR REPLACE FUNCTION sim.assign_gate(p_flight uuid, p_avoid_gate integer DEFAULT NULL)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE f record; v_start timestamptz; v_end timestamptz; v_gate integer;
BEGIN
    SELECT fl.flight_id, fl.sched_dep_utc, fl.dep_delay_min, fl.status_code, r.origin_airport_id
    INTO f FROM core.flights fl JOIN core.routes r USING (route_id)
    WHERE fl.flight_id = p_flight AND fl.is_simulated;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Simulated flight % not found', p_flight USING ERRCODE = 'no_data_found';
    END IF;
    IF f.status_code NOT IN ('SCHEDULED', 'DELAYED', 'BOARDING') THEN
        RAISE EXCEPTION 'Cannot assign a gate to a flight that is %', f.status_code
            USING ERRCODE = 'check_violation';
    END IF;

    v_start := f.sched_dep_utc + make_interval(mins => COALESCE(f.dep_delay_min, 0) - 50);
    v_end   := f.sched_dep_utc + make_interval(mins => COALESCE(f.dep_delay_min, 0) + 10);

    UPDATE core.gate_assignments SET is_active = false WHERE flight_id = p_flight AND is_active;

    SELECT g.gate_id INTO v_gate
    FROM core.gates g JOIN core.terminals t USING (terminal_id)
    WHERE t.airport_id = f.origin_airport_id AND g.is_active
      AND g.gate_id IS DISTINCT FROM p_avoid_gate
      AND NOT EXISTS (SELECT 1 FROM core.gate_assignments ga
                      WHERE ga.gate_id = g.gate_id AND ga.is_active
                        AND tstzrange(ga.start_utc, ga.end_utc) && tstzrange(v_start, v_end))
    ORDER BY random() LIMIT 1;

    IF v_gate IS NULL THEN
        PERFORM sim.log_event(p_flight, 'GATE_UNAVAILABLE', NULL,
                              jsonb_build_object('from_utc', v_start, 'to_utc', v_end));
        RETURN NULL;
    END IF;
    INSERT INTO core.gate_assignments (gate_id, flight_id, start_utc, end_utc)
    VALUES (v_gate, p_flight, v_start, v_end);      -- the EXCLUDE constraint double-checks
    RETURN v_gate;
END $$;

CREATE OR REPLACE FUNCTION sim.change_gate(p_flight uuid) RETURNS integer LANGUAGE plpgsql AS $$
DECLARE v_current integer;
BEGIN
    SELECT gate_id INTO v_current FROM core.gate_assignments WHERE flight_id = p_flight AND is_active;
    RETURN sim.assign_gate(p_flight, v_current);
END $$;

-- =====================================================================
-- 3) Operations on one flight
-- =====================================================================
CREATE OR REPLACE FUNCTION sim.set_status(p_flight uuid, p_status text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE core.flights SET status_code = p_status WHERE flight_id = p_flight AND is_simulated;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Simulated flight % not found', p_flight USING ERRCODE = 'no_data_found';
    END IF;      -- the trigger refuses invalid transitions
END $$;

CREATE OR REPLACE FUNCTION sim.delay_flight(p_flight uuid, p_minutes integer, p_reason text DEFAULT 'CARRIER')
RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_status text; v_gate integer;
BEGIN
    IF p_minutes IS NULL OR p_minutes <= 0 THEN
        RAISE EXCEPTION 'Delay must be a positive number of minutes' USING ERRCODE = 'check_violation';
    END IF;
    SELECT status_code INTO v_status FROM core.flights
    WHERE flight_id = p_flight AND is_simulated FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Simulated flight % not found', p_flight USING ERRCODE = 'no_data_found';
    END IF;
    IF v_status NOT IN ('SCHEDULED', 'DELAYED', 'BOARDING') THEN
        RAISE EXCEPTION 'Cannot delay a flight that is %', v_status USING ERRCODE = 'check_violation';
    END IF;

    UPDATE core.flights
    SET dep_delay_min = COALESCE(dep_delay_min, 0) + p_minutes,
        status_code   = CASE WHEN status_code = 'SCHEDULED' THEN 'DELAYED' ELSE status_code END
    WHERE flight_id = p_flight;

    INSERT INTO core.flight_delays (flight_id, reason_code, delay_minutes)
    VALUES (p_flight, p_reason, p_minutes)
    ON CONFLICT (flight_id, reason_code)
    DO UPDATE SET delay_minutes = core.flight_delays.delay_minutes + EXCLUDED.delay_minutes;

    -- move the gate booking with the new time; if that gate is taken then, find another one
    SELECT gate_id INTO v_gate FROM core.gate_assignments WHERE flight_id = p_flight AND is_active;
    IF v_gate IS NOT NULL THEN
        BEGIN
            UPDATE core.gate_assignments
            SET start_utc = start_utc + make_interval(mins => p_minutes),
                end_utc   = end_utc   + make_interval(mins => p_minutes)
            WHERE flight_id = p_flight AND is_active;
        EXCEPTION WHEN exclusion_violation THEN
            PERFORM sim.assign_gate(p_flight, v_gate);
        END;
    END IF;
END $$;

CREATE OR REPLACE FUNCTION sim.cancel_flight(p_flight uuid, p_reason text DEFAULT 'CARRIER')
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    UPDATE core.flights SET status_code = 'CANCELLED', cancellation_reason_code = p_reason
    WHERE flight_id = p_flight AND is_simulated;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Simulated flight % not found', p_flight USING ERRCODE = 'no_data_found';
    END IF;
END $$;

-- =====================================================================
-- 4) Generate simulated flights for one day
-- =====================================================================
CREATE OR REPLACE FUNCTION sim.generate_flights(p_date date, p_count integer DEFAULT 3000,
                                                p_seed float8 DEFAULT NULL)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE prof record; v_n integer; v_samples bigint; v_cancels bigint; v_rec record;
BEGIN
    IF p_seed IS NOT NULL THEN PERFORM setseed(p_seed); END IF;
    PERFORM set_config('aeroflow.source', 'SIMULATOR', true);
    SELECT * INTO prof FROM sim.bts_profile;
    IF NOT FOUND THEN RAISE EXCEPTION 'Run SELECT sim.build_network() first'; END IF;
    SELECT count(*) INTO v_samples FROM sim.bts_delay_samples;
    SELECT count(*) INTO v_cancels FROM sim.bts_cancel_samples;

    DROP TABLE IF EXISTS pg_temp.sim_new;
    CREATE TEMP TABLE sim_new AS
    WITH pick AS (           -- random routes, hub routes 4x more likely
        SELECT r.route_id, r.typical_duration_min, o.timezone AS otz, d.timezone AS dtz,
               c.country_name
        FROM core.routes r
        JOIN core.airports o ON o.airport_id = r.origin_airport_id AND o.is_network
        JOIN core.airports d ON d.airport_id = r.dest_airport_id AND d.is_network
        JOIN core.countries c ON c.country_code = o.country_code
        WHERE r.typical_duration_min > 0
        ORDER BY random() * CASE WHEN o.is_hub OR d.is_hub THEN 0.25 ELSE 1 END
        LIMIT p_count
    ), times AS (            -- local departure 05:00 .. 23:30 in 5-minute steps
        SELECT p.*, p_date + make_interval(mins => 300 + 5 * floor(random() * 223)::int) AS dep_local,
               (10 + floor(random() * 9980))::int::text AS flight_number
        FROM pick p
    )
    SELECT t.*, COALESCE(loc.airline_id, anyal.airline_id) AS airline_id,
           t.dep_local AT TIME ZONE t.otz AS dep_utc
    FROM times t
    -- an airline from the origin country when possible, otherwise any active airline
    LEFT JOIN LATERAL (SELECT a.airline_id FROM core.airlines a
                       WHERE a.is_active AND a.icao_code IS NOT NULL AND a.country_name = t.country_name
                       ORDER BY random() LIMIT 1) loc ON true
    LEFT JOIN LATERAL (SELECT a.airline_id FROM core.airlines a
                       WHERE a.is_active AND a.icao_code IS NOT NULL AND t.route_id IS NOT NULL
                       ORDER BY random() LIMIT 1) anyal ON true;

    DROP TABLE IF EXISTS pg_temp.sim_ins;
    CREATE TEMP TABLE sim_ins (flight_id uuid, sched_dep_utc timestamptz, sched_arr_utc timestamptz);
    WITH ins AS (
        INSERT INTO core.flights (flight_id, flight_number, flight_date, airline_id, route_id,
                                  status_code, sched_dep_utc, sched_arr_utc, sched_dep_local,
                                  sched_arr_local, is_delayed, data_source, is_simulated)
        SELECT gen_random_uuid(), n.flight_number, p_date, n.airline_id, n.route_id, 'SCHEDULED',
               n.dep_utc, n.dep_utc + make_interval(mins => n.typical_duration_min),
               n.dep_local, (n.dep_utc + make_interval(mins => n.typical_duration_min)) AT TIME ZONE n.dtz,
               false, 'SIMULATOR', true
        FROM sim_new n
        ON CONFLICT (airline_id, flight_number, sched_dep_utc) DO NOTHING
        RETURNING flight_id, sched_dep_utc, sched_arr_utc
    )
    INSERT INTO sim_ins SELECT * FROM ins;
    GET DIAGNOSTICS v_n = ROW_COUNT;

    -- departure gate, aircraft and passengers for every new flight
    FOR v_rec IN SELECT flight_id FROM sim_ins LOOP
        PERFORM sim.assign_gate(v_rec.flight_id);
        PERFORM sim.assign_aircraft(v_rec.flight_id);     -- sql/53_fleet.sql
        PERFORM sim.book_flight(v_rec.flight_id);         -- sql/62 (0 if no passengers yet)
    END LOOP;

    -- what will happen to each flight (BTS rates; delay sizes/causes sampled from real delays)
    WITH roll AS (
        SELECT i.*, random() AS u, 1 + floor(random() * v_samples)::bigint AS sid,
               1 + floor(random() * v_cancels)::bigint AS cid,
               20 + floor(random() * 160)::int AS lead_min
        FROM sim_ins i
    )
    INSERT INTO sim.planned_disruptions (flight_id, kind, minutes, reason_code, trigger_at_utc)
    SELECT r.flight_id,
           CASE WHEN r.u < prof.p_cancel THEN 'CANCEL' ELSE 'DELAY' END,
           CASE WHEN r.u < prof.p_cancel THEN NULL ELSE s.minutes END,
           CASE WHEN r.u < prof.p_cancel THEN c.reason_code ELSE s.reason_code END,
           r.sched_dep_utc - make_interval(mins => r.lead_min)
    FROM roll r
    JOIN sim.bts_delay_samples s ON s.sample_id = r.sid
    JOIN sim.bts_cancel_samples c ON c.sample_id = r.cid
    WHERE r.u < prof.p_cancel + prof.p_delay;

    INSERT INTO sim.planned_disruptions (flight_id, kind, trigger_at_utc)      -- ~8% gate changes
    SELECT flight_id, 'GATE_CHANGE', sched_dep_utc - make_interval(mins => 30 + floor(random() * 120)::int)
    FROM sim_ins WHERE random() < 0.08;

    INSERT INTO sim.planned_disruptions (flight_id, kind, trigger_at_utc)      -- diversions, in the air
    SELECT flight_id, 'DIVERT', sched_dep_utc + (sched_arr_utc - sched_dep_utc) / 2
    FROM sim_ins WHERE random() < prof.p_divert;

    RETURN v_n;
END $$;

-- =====================================================================
-- 5) The clock: move every simulated flight to the state it should have at p_now
-- =====================================================================
CREATE OR REPLACE FUNCTION sim.tick(p_now timestamptz DEFAULT now()) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE v_plan record; v_applied int := 0; v_skipped int := 0; v_moves int := 0; n int; i int;
BEGIN
    PERFORM set_config('aeroflow.sim_time', p_now::text, true);
    PERFORM set_config('aeroflow.source', 'SIMULATOR', true);

    -- (a) planned disruptions that are due
    FOR v_plan IN SELECT p.plan_id, p.flight_id, p.kind, p.minutes, p.reason_code, f.status_code
             FROM sim.planned_disruptions p JOIN core.flights f USING (flight_id)
             WHERE p.applied_at_utc IS NULL AND p.trigger_at_utc <= p_now
             ORDER BY p.trigger_at_utc
    LOOP
        -- a diversion waits until the flight is airborne
        CONTINUE WHEN v_plan.kind = 'DIVERT' AND v_plan.status_code IN ('SCHEDULED', 'DELAYED', 'BOARDING', 'DEPARTED');
        BEGIN
            IF v_plan.kind = 'DELAY' AND v_plan.status_code IN ('SCHEDULED', 'DELAYED', 'BOARDING') THEN
                PERFORM sim.delay_flight(v_plan.flight_id, v_plan.minutes, v_plan.reason_code);
            ELSIF v_plan.kind = 'CANCEL' AND v_plan.status_code IN ('SCHEDULED', 'DELAYED', 'BOARDING') THEN
                PERFORM sim.cancel_flight(v_plan.flight_id, v_plan.reason_code);
            ELSIF v_plan.kind = 'GATE_CHANGE' AND v_plan.status_code IN ('SCHEDULED', 'DELAYED') THEN
                PERFORM sim.change_gate(v_plan.flight_id);
            ELSIF v_plan.kind = 'DIVERT' AND v_plan.status_code = 'IN_AIR' THEN
                PERFORM sim.set_status(v_plan.flight_id, 'DIVERTED');
            ELSE
                RAISE EXCEPTION 'not applicable while %', v_plan.status_code;
            END IF;
            UPDATE sim.planned_disruptions SET applied_at_utc = p_now, outcome = 'APPLIED'
            WHERE plan_id = v_plan.plan_id;
            v_applied := v_applied + 1;
        EXCEPTION WHEN OTHERS THEN
            UPDATE sim.planned_disruptions SET applied_at_utc = p_now, outcome = 'SKIPPED: ' || SQLERRM
            WHERE plan_id = v_plan.plan_id;
            v_skipped := v_skipped + 1;
        END;
    END LOOP;

    -- (b) normal progress by time, one valid step at a time (repeat to catch up)
    FOR i IN 1..6 LOOP
        UPDATE core.flights f SET status_code = s.next_status
        FROM (
            SELECT x.flight_id,
                   CASE
                     WHEN x.status_code IN ('SCHEDULED', 'DELAYED') AND p_now >= x.eff_dep - interval '40 minutes' THEN 'BOARDING'
                     WHEN x.status_code = 'BOARDING' AND p_now >= x.eff_dep                       THEN 'DEPARTED'
                     WHEN x.status_code = 'DEPARTED' AND p_now >= x.eff_dep + interval '10 minutes' THEN 'IN_AIR'
                     WHEN x.status_code = 'IN_AIR'   AND p_now >= x.eff_arr - interval '10 minutes' THEN 'LANDED'
                     WHEN x.status_code = 'LANDED'   AND p_now >= x.eff_arr                       THEN 'ARRIVED'
                   END AS next_status
            FROM (SELECT fl.flight_id, fl.status_code,
                         fl.sched_dep_utc + make_interval(mins => COALESCE(fl.dep_delay_min, 0)) AS eff_dep,
                         fl.sched_arr_utc + make_interval(mins => COALESCE(fl.arr_delay_min, fl.dep_delay_min, 0)) AS eff_arr
                  FROM core.flights fl
                  WHERE fl.is_simulated
                    AND fl.status_code IN ('SCHEDULED', 'DELAYED', 'BOARDING', 'DEPARTED', 'IN_AIR', 'LANDED')
                    AND fl.sched_dep_utc <= p_now + interval '1 hour') x
        ) s
        WHERE f.flight_id = s.flight_id AND s.next_status IS NOT NULL;
        GET DIAGNOSTICS n = ROW_COUNT;
        v_moves := v_moves + n;
        EXIT WHEN n = 0;
    END LOOP;

    RETURN jsonb_build_object('sim_time', p_now, 'disruptions_applied', v_applied,
                              'disruptions_skipped', v_skipped, 'status_changes', v_moves);
END $$;

-- Run many ticks quickly, e.g. replay a whole day in seconds
CREATE OR REPLACE FUNCTION sim.fast_forward(p_from timestamptz, p_to timestamptz,
                                            p_step interval DEFAULT '5 minutes')
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE t timestamptz := p_from; res jsonb; v_ticks int := 0; v_moves bigint := 0; v_dis bigint := 0;
BEGIN
    WHILE t <= p_to LOOP
        res := sim.tick_all(t);          -- flights + complaints + weather links + alerts
        v_ticks := v_ticks + 1;
        v_moves := v_moves + (res ->> 'status_changes')::int;
        v_dis   := v_dis + (res ->> 'disruptions_applied')::int;
        t := t + p_step;
    END LOOP;
    RETURN jsonb_build_object('ticks', v_ticks, 'from', p_from, 'to', p_to,
                              'status_changes', v_moves, 'disruptions_applied', v_dis);
END $$;
