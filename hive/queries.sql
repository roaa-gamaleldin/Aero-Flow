USE aeroflow;
MSCK REPAIR TABLE flight_events;
MSCK REPAIR TABLE bookings;
MSCK REPAIR TABLE complaints;


-- most delayed airports (batch)
SELECT airport_iata, SUM(flights) AS flights, SUM(delayed) AS delayed,
       ROUND(100 * SUM(delayed) / SUM(flights), 1) AS delayed_pct
FROM airport_daily
GROUP BY airport_iata
HAVING SUM(flights) > 1000
ORDER BY delayed_pct DESC
LIMIT 10;

-- live events (streaming)
SELECT event_type, COUNT(*) AS events
FROM flight_events
GROUP BY event_type;

-- batch + streaming together in one query
SELECT a.airport_name, s.window_start, s.departures, s.delayed
FROM airport_delay_15m s
JOIN airports a ON a.airport_iata = s.airport_iata
ORDER BY s.window_start DESC
LIMIT 20;
