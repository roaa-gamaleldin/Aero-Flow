-- =====================================================================
-- AeroFlow · 99_explore_queries.sql
-- Ready-made queries to show the data in pgAdmin (Query Tool).
-- Select one query and press F5 (Execute) - nothing here changes data.
-- =====================================================================

-- 1) How big is the network?
SELECT count(*) FILTER (WHERE is_network)                          AS network_airports,
       count(DISTINCT country_code) FILTER (WHERE is_network)       AS countries,
       count(*) FILTER (WHERE is_hub)                               AS hubs
FROM core.airports;

-- 2) Network airports per continent
SELECT c.continent, count(*) AS airports
FROM core.airports a JOIN core.countries c USING (country_code)
WHERE a.is_network GROUP BY 1 ORDER BY 2 DESC;

-- 3) Egyptian airports in the network
SELECT iata_code, icao_code, airport_name, city, timezone, is_hub
FROM core.airports WHERE is_network AND country_code = 'EG' ORDER BY airport_name;

-- 4) The 30 hubs
SELECT hub_region, iata_code, airport_name, country_code, timezone
FROM core.airports WHERE is_hub ORDER BY hub_region, iata_code;

-- 5) Flights by final status
SELECT status_code, count(*) AS flights,
       round(100.0 * count(*) / sum(count(*)) OVER (), 2) AS pct
FROM core.flights GROUP BY 1 ORDER BY 2 DESC;

-- 6) On-time performance per airline
SELECT al.iata_code, al.airline_name, count(*) AS flights,
       round(100.0 * avg((NOT f.is_delayed AND f.status_code = 'ARRIVED')::int), 1) AS on_time_pct,
       round(avg(f.arr_delay_min), 1) AS avg_arrival_delay_min
FROM core.flights f JOIN core.airlines al USING (airline_id)
GROUP BY 1, 2 ORDER BY on_time_pct DESC;

-- 7) Why are flights delayed? (minutes per cause)
SELECT dr.reason_code, dr.description, count(*) AS flights,
       sum(fd.delay_minutes) AS total_minutes, round(avg(fd.delay_minutes)) AS avg_minutes
FROM core.flight_delays fd JOIN core.delay_reasons dr USING (reason_code)
GROUP BY 1, 2 ORDER BY total_minutes DESC;

-- 8) Busiest routes and their delays
SELECT o.iata_code || ' -> ' || d.iata_code AS route, r.distance_km, count(*) AS flights,
       round(avg(f.arr_delay_min), 1) AS avg_arrival_delay_min
FROM core.flights f JOIN core.routes r USING (route_id)
JOIN core.airports o ON o.airport_id = r.origin_airport_id
JOIN core.airports d ON d.airport_id = r.dest_airport_id
GROUP BY 1, 2 ORDER BY flights DESC LIMIT 20;

-- 9) One flight: scheduled vs actual, local and UTC
SELECT f.flight_number, o.iata_code AS origin, d.iata_code AS dest,
       f.sched_dep_local, f.sched_dep_utc, f.actual_dep_utc, f.dep_delay_min,
       f.sched_arr_local, f.sched_arr_utc, f.arr_delay_min, f.status_code
FROM core.flights f JOIN core.routes r USING (route_id)
JOIN core.airports o ON o.airport_id = r.origin_airport_id
JOIN core.airports d ON d.airport_id = r.dest_airport_id
WHERE f.dep_delay_min > 60 LIMIT 10;

-- 10) Latest weather at Cairo
SELECT obs_time_utc, obs_time_utc AT TIME ZONE 'Africa/Cairo' AS cairo_local_time,
       temp_c, wind_speed_kt, wind_variable, visibility_sm, flight_category, raw_metar
FROM core.weather_observations WHERE icao_code = 'HECA'
ORDER BY obs_time_utc DESC LIMIT 10;

-- 11) Airports with bad flying weather right now (IFR / LIFR)
SELECT DISTINCT ON (w.airport_id) a.iata_code, a.airport_name, a.country_code,
       w.flight_category, w.visibility_sm, w.obs_time_utc
FROM core.weather_observations w JOIN core.airports a USING (airport_id)
ORDER BY w.airport_id, w.obs_time_utc DESC;

-- 12) Data quality: latest results
SELECT * FROM ops.latest_quality_checks;

-- 13) Observability: every pipeline step, how long it took, did it fail?
SELECT task_name, status, started_at_utc, latency_ms / 1000.0 AS seconds,
       rows_in, rows_out, error_message
FROM ops.pipeline_runs ORDER BY run_id DESC LIMIT 20;

-- 14) Allowed flight status changes (business rule 3)
SELECT from_status, to_status FROM core.status_transitions ORDER BY 1, 2;
