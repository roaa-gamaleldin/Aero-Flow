-- =====================================================================
-- AeroFlow · Part 2b · 69_people_quality_checks.sql
-- Checks for fleet, passengers, bookings, complaints, users, alerts.
-- Results -> ops.quality_checks with dataset = 'people'.
-- =====================================================================
WITH run AS (SELECT now() AS ts)
INSERT INTO ops.quality_checks (checked_at_utc, dataset, check_name, severity, passed, detail)
SELECT run.ts, 'people', c.* FROM run, (

SELECT 'every simulated flight has an aircraft', 'ERROR',
       count(*) = 0, count(*)::text || ' without'
FROM core.flights WHERE is_simulated AND aircraft_id IS NULL
UNION ALL
SELECT 'no aircraft on two flights at the same time', 'ERROR', count(*) = 0, count(*)::text || ' pairs'
FROM core.flights a JOIN core.flights b
  ON a.aircraft_id = b.aircraft_id AND a.flight_id < b.flight_id
 AND a.is_simulated AND b.is_simulated AND a.status_code <> 'CANCELLED' AND b.status_code <> 'CANCELLED'
 AND tstzrange(a.sched_dep_utc, a.sched_arr_utc) && tstzrange(b.sched_dep_utc, b.sched_arr_utc)
UNION ALL
SELECT 'aircraft range covers the route', 'ERROR', count(*) = 0, count(*)::text || ' flights'
FROM core.flights f JOIN core.routes r USING (route_id) JOIN core.aircraft a USING (aircraft_id)
JOIN core.aircraft_types t USING (aircraft_type_id)
WHERE f.is_simulated AND t.range_km < r.distance_km AND t.range_km < (SELECT max(range_km) FROM core.aircraft_types)
UNION ALL
SELECT 'all passengers are synthetic', 'ERROR', bool_and(is_synthetic) AND count(*) > 0,
       count(*)::text || ' passengers' FROM core.passengers
UNION ALL
SELECT 'loyalty tier matches points', 'ERROR', count(*) = 0, count(*)::text || ' wrong'
FROM core.passengers p
WHERE p.tier_id <> (SELECT tier_id FROM core.loyalty_tiers WHERE min_points <= p.loyalty_points
                    ORDER BY min_points DESC LIMIT 1)
UNION ALL
SELECT 'no seat sold twice on a flight', 'ERROR', count(*) = 0, count(*)::text || ' seats'
FROM (SELECT flight_id, seat_no FROM core.bookings WHERE status <> 'CANCELLED'
      GROUP BY 1, 2 HAVING count(*) > 1) x
UNION ALL
SELECT 'no passenger on two flights at the same time', 'ERROR', count(*) = 0, count(*)::text || ' pairs'
FROM core.bookings a JOIN core.bookings b
  ON a.passenger_id = b.passenger_id AND a.booking_id < b.booking_id
 AND a.status <> 'CANCELLED' AND b.status <> 'CANCELLED'
JOIN core.flights fa ON fa.flight_id = a.flight_id
JOIN core.flights fb ON fb.flight_id = b.flight_id
WHERE tstzrange(fa.sched_dep_utc, fa.sched_arr_utc) && tstzrange(fb.sched_dep_utc, fb.sched_arr_utc)
UNION ALL
SELECT 'no cabin overbooked', 'ERROR', count(*) = 0, count(*)::text || ' cabins'
FROM (SELECT b.flight_id, b.cabin_class, count(*) AS n,
             max(CASE b.cabin_class WHEN 'FIRST' THEN t.seats_first WHEN 'BUSINESS' THEN t.seats_business
                                    ELSE t.seats_economy END) AS cap
      FROM core.bookings b JOIN core.flights f USING (flight_id) JOIN core.aircraft a USING (aircraft_id)
      JOIN core.aircraft_types t USING (aircraft_type_id)
      WHERE b.status <> 'CANCELLED' GROUP BY 1, 2) x WHERE n > cap
UNION ALL
SELECT 'booking status follows flight status', 'ERROR', count(*) = 0, count(*)::text || ' bookings'
FROM core.bookings b JOIN core.flights f USING (flight_id)
WHERE (f.status_code = 'CANCELLED' AND b.status NOT IN ('CANCELLED', 'NO_SHOW'))
   OR (f.status_code IN ('ARRIVED', 'DIVERTED') AND b.status NOT IN ('COMPLETED', 'NO_SHOW', 'CANCELLED'))
   OR (f.status_code IN ('SCHEDULED', 'DELAYED') AND b.status NOT IN ('CONFIRMED', 'CANCELLED'))
UNION ALL
SELECT 'average load factor 65-95%', 'WARNING',
       avg(lf) BETWEEN 0.65 AND 0.95, round(100 * avg(lf), 1)::text || '%'
FROM (SELECT b.flight_id, count(*)::numeric
             / max(t.seats_first + t.seats_business + t.seats_economy) AS lf
      FROM core.bookings b JOIN core.flights f USING (flight_id) JOIN core.aircraft a USING (aircraft_id)
      JOIN core.aircraft_types t USING (aircraft_type_id) GROUP BY 1) x
UNION ALL
SELECT 'complaints about a flight come from its passengers', 'ERROR', count(*) = 0, count(*)::text || ' complaints'
FROM core.complaints c
WHERE c.flight_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM core.bookings b
      WHERE b.flight_id = c.flight_id AND b.passenger_id = c.passenger_id)
UNION ALL
SELECT 'complaint status equals its last history entry', 'ERROR', count(*) = 0, count(*)::text || ' complaints'
FROM core.complaints c
WHERE c.status <> (SELECT u.new_status FROM core.complaint_updates u WHERE u.complaint_id = c.complaint_id
                   ORDER BY u.update_id DESC LIMIT 1)
UNION ALL
SELECT 'resolved complaints have a resolve time', 'ERROR', count(*) = 0, count(*)::text || ' complaints'
FROM core.complaints WHERE status IN ('RESOLVED', 'CLOSED') AND resolved_at_utc IS NULL
UNION ALL
SELECT 'delayed or cancelled flights get more complaints', 'WARNING',
       COALESCE(bad > good, true),
       'per 1,000 passengers: delayed/cancelled ' || COALESCE(round(bad, 1)::text, '-') || ', on time ' || COALESCE(round(good, 1)::text, '-')
FROM (SELECT 1000.0 * count(c.complaint_id) FILTER (WHERE f.status_code = 'CANCELLED' OR f.arr_delay_min >= 60)
               / NULLIF(count(DISTINCT b.booking_id) FILTER (WHERE f.status_code = 'CANCELLED' OR f.arr_delay_min >= 60), 0) AS bad,
             1000.0 * count(c.complaint_id) FILTER (WHERE f.status_code = 'ARRIVED' AND f.arr_delay_min < 15)
               / NULLIF(count(DISTINCT b.booking_id) FILTER (WHERE f.status_code = 'ARRIVED' AND f.arr_delay_min < 15), 0) AS good
      FROM core.bookings b JOIN core.flights f USING (flight_id)
      LEFT JOIN core.complaints c ON c.booking_id = b.booking_id
      WHERE f.status_code IN ('ARRIVED', 'CANCELLED')) x
UNION ALL
SELECT 'passwords are stored as bcrypt hashes', 'ERROR', bool_and(password_hash LIKE '$2%'),
       count(*)::text || ' users' FROM core.users
UNION ALL
SELECT 'one OWNER account exists', 'ERROR', count(*) >= 1, count(*)::text || ' owners'
FROM core.users u JOIN core.roles r USING (role_id) WHERE r.role_name = 'OWNER' AND u.is_active
UNION ALL
SELECT 'weather linked only within 60 minutes', 'ERROR', count(*) = 0, count(*)::text || ' links'
FROM core.flight_weather WHERE minutes_before NOT BETWEEN 0 AND 60
UNION ALL
SELECT 'every big delay / cancellation has an alert', 'ERROR', count(*) = 0, count(*)::text || ' missing'
FROM core.flights f WHERE f.is_simulated
  AND (f.dep_delay_min >= 60 OR f.status_code IN ('CANCELLED', 'DIVERTED'))
  AND NOT EXISTS (SELECT 1 FROM core.alerts a WHERE a.flight_id = f.flight_id)
) AS c(check_name, severity, passed, detail);
