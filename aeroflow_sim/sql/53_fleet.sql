-- =====================================================================
-- AeroFlow · Part 2 · 53_fleet.sql
-- Aircraft types (seats per cabin = capacity for bookings) and a simulated
-- fleet. New rule: one aircraft can never be scheduled on two flights that
-- overlap in time (EXCLUDE constraint, like the gates).
-- Seat numbers are typical configurations (they vary by airline).
-- =====================================================================
ALTER TABLE core.aircraft_types ADD COLUMN IF NOT EXISTS body_type text;
ALTER TABLE core.aircraft_types ADD COLUMN IF NOT EXISTS economy_seats_per_row integer;

INSERT INTO core.aircraft_types (type_code, manufacturer, model, seats_first, seats_business,
                                 seats_economy, range_km, body_type, economy_seats_per_row)
VALUES ('AT76', 'ATR',     '72-600',     0,  0,  70,  1500, 'NARROW', 4),
       ('E190', 'Embraer', 'E190',       0, 12,  88,  4500, 'NARROW', 4),
       ('BCS3', 'Airbus',  'A220-300',   0, 12, 118,  6300, 'NARROW', 5),
       ('A20N', 'Airbus',  'A320neo',    0, 12, 150,  6300, 'NARROW', 6),
       ('B738', 'Boeing',  '737-800',    0, 12, 150,  5400, 'NARROW', 6),
       ('A21N', 'Airbus',  'A321neo',    0, 16, 178,  7400, 'NARROW', 6),
       ('B38M', 'Boeing',  '737 MAX 8',  0, 16, 156,  6500, 'NARROW', 6),
       ('A333', 'Airbus',  'A330-300',   0, 36, 250, 11700, 'WIDE',   8),
       ('B789', 'Boeing',  '787-9',      0, 30, 260, 14000, 'WIDE',   9),
       ('A359', 'Airbus',  'A350-900',   0, 40, 260, 15000, 'WIDE',   9),
       ('B77W', 'Boeing',  '777-300ER',  8, 42, 300, 13600, 'WIDE',  10),
       ('A388', 'Airbus',  'A380-800',  14, 76, 400, 15000, 'WIDE',  10)
ON CONFLICT (type_code) DO UPDATE SET
    seats_first = EXCLUDED.seats_first, seats_business = EXCLUDED.seats_business,
    seats_economy = EXCLUDED.seats_economy, range_km = EXCLUDED.range_km,
    body_type = EXCLUDED.body_type, economy_seats_per_row = EXCLUDED.economy_seats_per_row;

CREATE SEQUENCE IF NOT EXISTS sim.aircraft_seq;
CREATE INDEX IF NOT EXISTS ix_aircraft_airline_type ON core.aircraft (airline_id, aircraft_type_id);
CREATE INDEX IF NOT EXISTS ix_flights_aircraft ON core.flights (aircraft_id) WHERE aircraft_id IS NOT NULL;

-- Rule: an aircraft cannot fly two simulated flights at the same time
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'no_aircraft_overlap') THEN
        ALTER TABLE core.flights ADD CONSTRAINT no_aircraft_overlap EXCLUDE USING gist
            (aircraft_id WITH =, tstzrange(sched_dep_utc, sched_arr_utc) WITH &&)
            WHERE (is_simulated AND aircraft_id IS NOT NULL AND status_code <> 'CANCELLED');
    END IF;
END $$;

-- Pick a suitable aircraft type for the distance, then a free aircraft of the
-- airline (45 min turnaround before and after), or add a new one to the fleet.
CREATE OR REPLACE FUNCTION sim.assign_aircraft(p_flight uuid) RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE f record; v_type integer; v_aircraft integer;
BEGIN
    SELECT fl.flight_id, fl.airline_id, fl.sched_dep_utc, fl.sched_arr_utc, fl.aircraft_id,
           r.distance_km, al.iata_code, (o.is_hub OR d.is_hub) AS hub_route
    INTO f
    FROM core.flights fl JOIN core.routes r USING (route_id) JOIN core.airlines al USING (airline_id)
    JOIN core.airports o ON o.airport_id = r.origin_airport_id
    JOIN core.airports d ON d.airport_id = r.dest_airport_id
    WHERE fl.flight_id = p_flight AND fl.is_simulated;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Simulated flight % not found', p_flight USING ERRCODE = 'no_data_found';
    END IF;
    IF f.aircraft_id IS NOT NULL THEN RETURN f.aircraft_id; END IF;

    SELECT aircraft_type_id INTO v_type FROM core.aircraft_types
    WHERE range_km >= f.distance_km * 1.1
      AND CASE WHEN f.distance_km < 500  THEN type_code IN ('AT76', 'E190', 'BCS3')
               WHEN f.distance_km < 2500 THEN type_code IN ('BCS3', 'A20N', 'B738', 'A21N', 'B38M', 'E190')
               WHEN f.distance_km < 6000 THEN type_code IN ('A21N', 'B38M', 'A333', 'B789')
               ELSE type_code IN ('B789', 'A359', 'B77W') OR (f.hub_route AND type_code = 'A388') END
    ORDER BY random() LIMIT 1;
    IF v_type IS NULL THEN       -- very long route: the longest-range type
        SELECT aircraft_type_id INTO v_type FROM core.aircraft_types ORDER BY range_km DESC, seats_economy DESC LIMIT 1;
    END IF;

    SELECT a.aircraft_id INTO v_aircraft
    FROM core.aircraft a
    WHERE a.airline_id = f.airline_id AND a.aircraft_type_id = v_type AND a.registration LIKE 'SIM-%'
      AND NOT EXISTS (SELECT 1 FROM core.flights x
                      WHERE x.aircraft_id = a.aircraft_id AND x.is_simulated AND x.status_code <> 'CANCELLED'
                        AND tstzrange(x.sched_dep_utc - interval '45 minutes', x.sched_arr_utc + interval '45 minutes')
                         && tstzrange(f.sched_dep_utc - interval '45 minutes', f.sched_arr_utc + interval '45 minutes'))
    LIMIT 1;

    IF v_aircraft IS NULL THEN
        INSERT INTO core.aircraft (registration, airline_id, aircraft_type_id)
        VALUES ('SIM-' || f.iata_code || '-' || lpad(nextval('sim.aircraft_seq')::text, 5, '0'),
                f.airline_id, v_type)
        RETURNING aircraft_id INTO v_aircraft;
    END IF;

    UPDATE core.flights SET aircraft_id = v_aircraft WHERE flight_id = p_flight;
    RETURN v_aircraft;
END $$;
