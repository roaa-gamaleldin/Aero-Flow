-- =====================================================================
-- AeroFlow · Part 2 · 59_sim_quality_checks.sql
-- Checks that the simulation respects every business rule. Results are
-- written to ops.quality_checks with dataset = 'simulation'.
-- =====================================================================
WITH run AS (SELECT now() AS ts)
INSERT INTO ops.quality_checks (checked_at_utc, dataset, check_name, severity, passed, detail)
SELECT run.ts, 'simulation', c.* FROM run, (

SELECT 'every network airport has terminals and gates', 'ERROR',
       count(*) = 0, count(*)::text || ' airports without gates'
FROM core.airports a WHERE a.is_network
  AND NOT EXISTS (SELECT 1 FROM core.terminals t JOIN core.gates g USING (terminal_id)
                  WHERE t.airport_id = a.airport_id)
UNION ALL
SELECT 'simulated flights exist', 'ERROR',
       count(*) > 0, count(*)::text || ' flights' FROM core.flights WHERE is_simulated
UNION ALL
SELECT 'rule 1: origin differs from destination', 'ERROR',
       count(*) = 0, count(*)::text || ' bad flights'
FROM core.flights f JOIN core.routes r USING (route_id)
WHERE f.is_simulated AND r.origin_airport_id = r.dest_airport_id
UNION ALL
SELECT 'simulated flights use network airports only', 'ERROR',
       count(*) = 0, count(*)::text || ' flights'
FROM core.flights f JOIN core.routes r USING (route_id)
JOIN core.airports o ON o.airport_id = r.origin_airport_id
JOIN core.airports d ON d.airport_id = r.dest_airport_id
WHERE f.is_simulated AND NOT (o.is_network AND d.is_network)
UNION ALL
SELECT 'rule 2: no gate holds two flights at the same time', 'ERROR',
       count(*) = 0, count(*)::text || ' overlapping pairs'
FROM core.gate_assignments a JOIN core.gate_assignments b
  ON a.gate_id = b.gate_id AND a.assignment_id < b.assignment_id
 AND a.is_active AND b.is_active
 AND tstzrange(a.start_utc, a.end_utc) && tstzrange(b.start_utc, b.end_utc)
UNION ALL
SELECT 'gate is at the departure airport', 'ERROR',
       count(*) = 0, count(*)::text || ' wrong gates'
FROM core.gate_assignments ga JOIN core.gates g USING (gate_id) JOIN core.terminals t USING (terminal_id)
JOIN core.flights f USING (flight_id) JOIN core.routes r USING (route_id)
WHERE ga.is_active AND t.airport_id <> r.origin_airport_id
UNION ALL
SELECT 'rule 3: every recorded status change is an allowed transition', 'ERROR',
       count(*) = 0, COALESCE(string_agg(DISTINCT (old_value ->> 'status_code') || '->' || (new_value ->> 'status_code'), ', '), 'all valid')
FROM core.flight_events e
WHERE e.old_value ? 'status_code'
  AND NOT EXISTS (SELECT 1 FROM core.status_transitions st
                  WHERE st.from_status = e.old_value ->> 'status_code'
                    AND st.to_status = e.new_value ->> 'status_code')
UNION ALL
SELECT 'rule 4: flight_id unique, flight number repeats are allowed', 'ERROR',
       count(*) = count(DISTINCT flight_id),
       count(*)::text || ' flights, ' || count(DISTINCT flight_number) || ' distinct numbers'
FROM core.flights WHERE is_simulated
UNION ALL
SELECT 'rule 5: every simulated flight has a CREATED event', 'ERROR',
       count(*) = 0, count(*)::text || ' flights without'
FROM core.flights f WHERE f.is_simulated
  AND NOT EXISTS (SELECT 1 FROM core.flight_events e WHERE e.flight_id = f.flight_id AND e.event_type = 'CREATED')
UNION ALL
SELECT 'rule 5: event numbers per flight are 1..n without gaps', 'ERROR',
       count(*) = 0, count(*)::text || ' flights with gaps'
FROM (SELECT flight_id FROM core.flight_events GROUP BY flight_id
      HAVING max(sequence_no) <> count(*) OR min(sequence_no) <> 1) x
UNION ALL
SELECT 'rule 5: every event has time, source and id', 'ERROR',
       count(*) = 0, count(*)::text || ' incomplete events'
FROM core.flight_events WHERE event_time_utc IS NULL OR source IS NULL OR event_id IS NULL
UNION ALL
SELECT 'real BTS flights were never changed by the simulation', 'ERROR',
       count(*) = 0, count(*)::text || ' events on real flights'
FROM core.flight_events e JOIN core.flights f USING (flight_id) WHERE NOT f.is_simulated
UNION ALL
SELECT 'arrived flights have actual times and delay', 'ERROR',
       count(*) = 0, count(*)::text || ' rows'
FROM core.flights WHERE is_simulated AND status_code = 'ARRIVED'
  AND (actual_dep_utc IS NULL OR actual_arr_utc IS NULL OR arr_delay_min IS NULL)
UNION ALL
SELECT 'cancelled flights have no gate and no actual times', 'ERROR',
       count(*) = 0, count(*)::text || ' rows'
FROM core.flights f WHERE f.is_simulated AND f.status_code = 'CANCELLED'
  AND (f.actual_dep_utc IS NOT NULL OR EXISTS (SELECT 1 FROM core.gate_assignments ga
                                               WHERE ga.flight_id = f.flight_id AND ga.is_active))
UNION ALL
SELECT 'delayed share close to real BTS data (+-10 points)', 'WARNING',
       COALESCE(abs(sim_pct - bts_pct) <= 10, true),
       'simulation ' || round(sim_pct::numeric, 1) || '% vs BTS ' || round(bts_pct::numeric, 1) || '%'
FROM (SELECT 100.0 * avg((COALESCE(dep_delay_min, 0) >= 15)::int) FILTER (WHERE status_code NOT IN ('CANCELLED'))
             AS sim_pct FROM core.flights WHERE is_simulated AND status_code IN ('ARRIVED', 'DIVERTED')) s,
     (SELECT 100.0 * p_delay AS bts_pct FROM sim.bts_profile) b
UNION ALL
SELECT 'flights that could not get a gate', 'WARNING',
       count(*) = 0, count(*)::text || ' events'
FROM core.flight_events WHERE event_type = 'GATE_UNAVAILABLE'
) AS c(check_name, severity, passed, detail);
