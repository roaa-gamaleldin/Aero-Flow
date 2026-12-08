-- =====================================================================
-- AeroFlow · Part 2 · 98_sim_demo.sql   (open in pgAdmin Query Tool)
-- Select ONE block and press F5. Blocks marked [CHANGES DATA] edit the
-- simulation, blocks marked [EXPECTED ERROR] show a rule refusing bad data.
-- =====================================================================

-- 1) Departures board for Cairo (like an airport website)
SELECT al.iata_code || f.flight_number AS flight, d.iata_code AS "to", d.city,
       to_char(f.sched_dep_local, 'HH24:MI') AS scheduled,
       to_char((f.sched_dep_utc + make_interval(mins => COALESCE(f.dep_delay_min, 0)))
               AT TIME ZONE 'Africa/Cairo', 'HH24:MI') AS expected,
       t.terminal_code || '-' || g.gate_code AS gate, f.status_code AS status
FROM core.flights f
JOIN core.airlines al USING (airline_id)
JOIN core.routes r USING (route_id)
JOIN core.airports o ON o.airport_id = r.origin_airport_id
JOIN core.airports d ON d.airport_id = r.dest_airport_id
LEFT JOIN core.gate_assignments ga ON ga.flight_id = f.flight_id AND ga.is_active
LEFT JOIN core.gates g ON g.gate_id = ga.gate_id
LEFT JOIN core.terminals t ON t.terminal_id = g.terminal_id
WHERE f.is_simulated AND o.iata_code = 'CAI'
ORDER BY f.sched_dep_utc;

-- 2) What is happening right now, worldwide
SELECT status_code, count(*) FROM core.flights WHERE is_simulated GROUP BY 1 ORDER BY 2 DESC;

-- 3) The full history of one delayed flight (business rule 5)
SELECT e.sequence_no, e.event_type, e.old_value, e.new_value, e.event_time_utc, e.source
FROM core.flight_events e
WHERE e.flight_id = (SELECT flight_id FROM core.flight_events WHERE event_type = 'DELAYED' LIMIT 1)
ORDER BY e.sequence_no;

-- 4) Gates of one hub and how busy they are today
SELECT t.terminal_code, g.gate_code, g.gate_type, count(ga.*) AS bookings
FROM core.gates g JOIN core.terminals t USING (terminal_id)
LEFT JOIN core.gate_assignments ga ON ga.gate_id = g.gate_id AND ga.is_active
WHERE t.airport_id = 'HECA'
GROUP BY 1, 2, 3 ORDER BY bookings DESC, 1, 2;

-- 5) Does the simulation behave like the real world? (BTS vs simulation)
SELECT 'BTS (real)' AS data, round(100.0 * avg((COALESCE(dep_delay_min, 0) >= 15)::int), 1) AS delayed_pct,
       round(100.0 * avg((status_code = 'CANCELLED')::int), 2) AS cancelled_pct
FROM core.flights WHERE data_source = 'BTS'
UNION ALL
SELECT 'Simulation', round(100.0 * avg((COALESCE(dep_delay_min, 0) >= 15)::int), 1),
       round(100.0 * avg((status_code = 'CANCELLED')::int), 2)
FROM core.flights WHERE is_simulated AND sched_dep_utc + make_interval(mins => COALESCE(dep_delay_min, 0)) < now();
-- (only flights whose departure time has passed - the share settles as the day goes on)

-- 6) [CHANGES DATA] Move the whole simulation (flights, complaints, alerts) to now
SELECT sim.tick_all();

-- 7) [CHANGES DATA] Delay a scheduled flight by 45 minutes because of weather
SELECT sim.delay_flight(
    (SELECT flight_id FROM core.flights WHERE is_simulated AND status_code = 'SCHEDULED'
     ORDER BY sched_dep_utc LIMIT 1), 45, 'WEATHER');

-- 8) [EXPECTED ERROR] Rule 3: LANDED -> BOARDING is refused
--    ERROR: Invalid status transition ... -> BOARDING
SELECT sim.set_status(
    (SELECT flight_id FROM core.flights WHERE is_simulated AND status_code IN ('LANDED', 'ARRIVED') LIMIT 1),
    'BOARDING');

-- 9) [EXPECTED ERROR] Rule 2: book a gate that is already taken at that time
--    ERROR: conflicting key value violates exclusion constraint "no_gate_overlap"
INSERT INTO core.gate_assignments (gate_id, flight_id, start_utc, end_utc)
SELECT a.gate_id,
       (SELECT flight_id FROM core.flights WHERE is_simulated AND flight_id <> a.flight_id LIMIT 1),
       a.start_utc, a.end_utc
FROM core.gate_assignments a WHERE a.is_active LIMIT 1;

-- 10) [EXPECTED ERROR] Real BTS data cannot be edited by the simulation
--    ERROR: Real BTS flights are read-only
UPDATE core.flights SET dep_delay_min = 999
WHERE flight_id = (SELECT flight_id FROM core.flights WHERE NOT is_simulated LIMIT 1);

-- 11) Latest simulation quality checks
SELECT check_name, severity, passed, detail FROM ops.quality_checks
WHERE dataset = 'simulation'
  AND checked_at_utc = (SELECT max(checked_at_utc) FROM ops.quality_checks WHERE dataset = 'simulation')
ORDER BY passed, check_name;
