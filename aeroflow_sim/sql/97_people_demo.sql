-- =====================================================================
-- AeroFlow · Part 2b · 97_people_demo.sql   (open in pgAdmin Query Tool)
-- Select ONE block and press F5.  [CHANGES DATA] = edits the simulation,
-- [EXPECTED ERROR] = a rule refusing bad data.
-- =====================================================================

-- 1) Passengers by loyalty tier (GOLD, PLATINUM ...)
SELECT t.tier_name, count(*) AS passengers, round(avg(p.loyalty_points)) AS avg_points,
       t.priority_boarding, t.lounge_access
FROM core.passengers p JOIN core.loyalty_tiers t USING (tier_id)
GROUP BY t.tier_id, t.tier_name, t.priority_boarding, t.lounge_access ORDER BY t.tier_id;

-- 2) Passenger segments: age group x cabin class
SELECT CASE WHEN age < 18 THEN '0-17' WHEN age < 30 THEN '18-29' WHEN age < 45 THEN '30-44'
            WHEN age < 60 THEN '45-59' ELSE '60+' END AS age_group,
       count(*) FILTER (WHERE b.cabin_class = 'ECONOMY')  AS economy,
       count(*) FILTER (WHERE b.cabin_class = 'BUSINESS') AS business,
       count(*) FILTER (WHERE b.cabin_class = 'FIRST')    AS first
FROM core.bookings b
JOIN (SELECT passenger_id, date_part('year', age(birth_date)) AS age FROM core.passengers) p USING (passenger_id)
GROUP BY 1 ORDER BY 1;

-- 3) Top nationalities among passengers
SELECT c.country_name, count(*) AS passengers
FROM core.passengers p JOIN core.countries c ON c.country_code = p.nationality
GROUP BY 1 ORDER BY 2 DESC LIMIT 15;

-- 4) Passenger list of one delayed flight (who was affected by the delay?)
SELECT al.iata_code || f.flight_number AS flight, f.dep_delay_min, b.seat_no, b.cabin_class,
       p.first_name || ' ' || p.last_name AS passenger, t.tier_name, b.status
FROM core.flights f
JOIN core.airlines al USING (airline_id)
JOIN core.bookings b USING (flight_id)
JOIN core.passengers p USING (passenger_id)
JOIN core.loyalty_tiers t USING (tier_id)
WHERE f.flight_id = (SELECT flight_id FROM core.flights WHERE is_simulated AND dep_delay_min >= 60 LIMIT 1)
ORDER BY b.cabin_class, b.seat_no;

-- 5) Fleet: aircraft types in use, seats and range
SELECT t.type_code, t.manufacturer || ' ' || t.model AS aircraft, t.seats_first + t.seats_business + t.seats_economy AS seats,
       t.range_km, count(DISTINCT a.aircraft_id) AS aircraft, count(f.*) AS flights
FROM core.aircraft_types t
LEFT JOIN core.aircraft a ON a.aircraft_type_id = t.aircraft_type_id AND a.registration LIKE 'SIM-%'
LEFT JOIN core.flights f ON f.aircraft_id = a.aircraft_id
GROUP BY t.aircraft_type_id ORDER BY flights DESC;

-- 6) Complaints by category and status
SELECT cc.category_name, count(*) AS total,
       count(*) FILTER (WHERE c.status = 'OPEN') AS open,
       count(*) FILTER (WHERE c.status = 'IN_PROGRESS') AS in_progress,
       count(*) FILTER (WHERE c.status IN ('RESOLVED', 'CLOSED')) AS solved,
       round(avg(c.sentiment_score), 2) AS avg_sentiment
FROM core.complaints c JOIN core.complaint_categories cc USING (category_id)
GROUP BY 1 ORDER BY 2 DESC;

-- 7) The history of one complaint
SELECT u.update_id, u.old_status, u.new_status, us.full_name AS by_user, u.note, u.created_at_utc
FROM core.complaint_updates u LEFT JOIN core.users us USING (user_id)
WHERE u.complaint_id = (SELECT complaint_id FROM core.complaints WHERE status IN ('RESOLVED', 'CLOSED') LIMIT 1)
ORDER BY u.update_id;

-- 8) Open alerts (most serious first)
SELECT alert_type, severity, message, created_at_utc
FROM core.alerts WHERE acknowledged_at_utc IS NULL
ORDER BY CASE severity WHEN 'CRITICAL' THEN 1 WHEN 'WARNING' THEN 2 ELSE 3 END, created_at_utc DESC
LIMIT 30;

-- 9) Weather at departure for flights (flight_weather)
SELECT al.iata_code || f.flight_number AS flight, w.icao_code, w.flight_category, w.temp_c,
       w.wind_speed_kt, w.visibility_sm, fw.minutes_before, f.dep_delay_min
FROM core.flight_weather fw
JOIN core.flights f USING (flight_id) JOIN core.airlines al USING (airline_id)
JOIN core.weather_observations w USING (observation_id)
WHERE fw.phase = 'DEPARTURE' LIMIT 20;

-- 10) Users and what each role may do
SELECT u.email, r.role_name, r.permissions, u.last_login_utc
FROM core.users u JOIN core.roles r USING (role_id) ORDER BY r.role_id;

-- 11) Observability: health of every pipeline step (last 24h)
SELECT * FROM ops.v_pipeline_health;

-- 12) [CHANGES DATA] A storm at the busiest airport of the next 3 hours -> anomaly alert
SELECT sim.storm((SELECT a.iata_code FROM core.flights f JOIN core.routes r USING (route_id)
                  JOIN core.airports a ON a.airport_id = r.origin_airport_id
                  WHERE f.is_simulated AND f.status_code IN ('SCHEDULED', 'DELAYED')
                    AND f.sched_dep_utc BETWEEN now() AND now() + interval '3 hours'
                  GROUP BY 1 ORDER BY count(*) DESC LIMIT 1), 3, 90) AS flights_delayed;
-- then run block 8 again: a DELAY_ANOMALY alert appears

-- 13) [EXPECTED ERROR] A complaint from someone who was not on the flight
--     ERROR: Passenger ... has no booking on flight ...
INSERT INTO core.complaints (passenger_id, flight_id, category_id, complaint_text, priority)
SELECT (SELECT passenger_id FROM core.passengers p WHERE NOT EXISTS
          (SELECT 1 FROM core.bookings b WHERE b.passenger_id = p.passenger_id) LIMIT 1),
       (SELECT flight_id FROM core.flights WHERE is_simulated LIMIT 1),
       1, 'This flight was very late', 'LOW';

-- 14) [EXPECTED ERROR] A complaint cannot jump from OPEN straight to CLOSED
--     ERROR: Invalid complaint status change OPEN -> CLOSED
UPDATE core.complaints SET status = 'CLOSED'
WHERE complaint_id = (SELECT complaint_id FROM core.complaints WHERE status = 'OPEN' LIMIT 1);

-- 15) [EXPECTED ERROR] The same seat cannot be sold twice
--     ERROR: duplicate key value violates unique constraint "ux_bookings_seat"
INSERT INTO core.bookings (passenger_id, flight_id, cabin_class, seat_no, fare_usd, booking_channel, booked_at_utc)
SELECT (SELECT passenger_id FROM core.passengers p WHERE NOT EXISTS
          (SELECT 1 FROM core.bookings x WHERE x.passenger_id = p.passenger_id) LIMIT 1),
       b.flight_id, b.cabin_class, b.seat_no, 100, 'WEB', now()
FROM core.bookings b JOIN core.flights f USING (flight_id)
WHERE f.status_code = 'SCHEDULED' AND b.status = 'CONFIRMED' LIMIT 1;

-- 16) Passwords are never stored in plain text
SELECT email, left(password_hash, 20) || '...' AS stored_value FROM core.users;
