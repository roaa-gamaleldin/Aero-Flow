-- AeroFlow · Part 5 · demo queries for pgAdmin (run block by block)

-- 1) The star schema: how many rows in each table
SELECT 'fct_flights' t, count(*) FROM analytics_marts.fct_flights
UNION ALL SELECT 'fct_bookings', count(*) FROM analytics_marts.fct_bookings
UNION ALL SELECT 'fct_flight_events', count(*) FROM analytics_marts.fct_flight_events
UNION ALL SELECT 'dim_airport', count(*) FROM analytics_marts.dim_airport
UNION ALL SELECT 'dim_airline', count(*) FROM analytics_marts.dim_airline
UNION ALL SELECT 'dim_route', count(*) FROM analytics_marts.dim_route
UNION ALL SELECT 'dim_passenger (SCD2)', count(*) FROM analytics_marts.dim_passenger
UNION ALL SELECT 'dim_date', count(*) FROM analytics_marts.dim_date;

-- 2) KPI: network on-time performance per day
SELECT * FROM analytics_marts.mart_daily_trend ORDER BY data_source, date_day;

-- 3) KPI: worst airports by on-time % (at least 500 departures, real data)
SELECT airport_iata, airport_name, sum(departures) AS departures,
       round(avg(on_time_pct), 1) AS on_time_pct, round(avg(cancel_pct), 2) AS cancel_pct
FROM analytics_marts.mart_airport_daily WHERE data_source = 'BTS'
GROUP BY 1, 2 HAVING sum(departures) >= 500 ORDER BY on_time_pct LIMIT 10;

-- 4) KPI: airlines ranking
SELECT * FROM analytics_marts.mart_airline_performance
WHERE data_source = 'BTS' ORDER BY flights DESC LIMIT 10;

-- 5) Cancellation causes (real vs simulated)
SELECT * FROM analytics_marts.mart_cancellation_causes ORDER BY data_source, cancellations DESC;

-- 6) SCD TYPE 2: full history of one flight that changed the most
SELECT flight_number, version_no, valid_from, valid_to, is_current,
       prev_status_code, status_code, prev_gate_code, gate_code, prev_dep_delay_min, dep_delay_min
FROM analytics_marts.fct_flight_changes
WHERE flight_id = (SELECT flight_id FROM analytics_marts.mart_flight_history ORDER BY versions DESC LIMIT 1)
ORDER BY version_no;

-- 7) SCD TYPE 2: passengers whose tier changed (old tier row closed, new row current)
SELECT passenger_id, tier_name, valid_from, valid_to, is_current
FROM analytics_marts.dim_passenger
WHERE passenger_id IN (SELECT passenger_id FROM analytics_marts.dim_passenger
                       GROUP BY passenger_id HAVING count(*) > 1 LIMIT 3)
ORDER BY passenger_id, valid_from;

-- 8) Tier AT BOOKING TIME vs tier today (why SCD2 matters)
SELECT b.tier_at_booking, p.tier_name AS tier_today, count(*) AS bookings
FROM analytics_marts.fct_bookings b
JOIN analytics_marts.dim_passenger p ON p.passenger_id = b.passenger_id AND p.is_current
GROUP BY 1, 2 ORDER BY 3 DESC;

-- 9) Complaints summary
SELECT * FROM analytics_marts.mart_complaints_summary ORDER BY complaints DESC LIMIT 10;
