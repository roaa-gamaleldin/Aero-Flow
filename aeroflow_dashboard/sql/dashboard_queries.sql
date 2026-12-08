-- =====================================================================
-- AeroFlow · Part 6 · dashboard_queries.sql
-- Every number and chart on the dashboard comes from one query below.
-- The app only runs them (by name) and draws the result.
-- %(source)s is 'BTS' (real), 'SIMULATOR' or 'ALL'.
-- Most queries read Part 5's marts (analytics_marts); the live screens
-- read the operational tables (core / stream / ops).
-- =====================================================================

-- name: kpis
SELECT count(*)                                                           AS flights,
       count(*) FILTER (WHERE NOT is_cancelled AND NOT is_delayed_15)     AS on_time,
       count(*) FILTER (WHERE is_delayed_15)                              AS delayed,
       count(*) FILTER (WHERE is_cancelled)                               AS cancelled,
       count(DISTINCT origin_airport_id)                                  AS airports,
       round(avg(dep_delay_min) FILTER (WHERE NOT is_cancelled), 1)       AS avg_delay
FROM analytics_marts.fct_flights
WHERE %(source)s = 'ALL' OR data_source = %(source)s;

-- name: daily_trend
SELECT date_day, data_source, flights, delayed_15, cancelled, on_time_pct, avg_dep_delay_min
FROM analytics_marts.mart_daily_trend
WHERE %(source)s = 'ALL' OR data_source = %(source)s
ORDER BY date_day;

-- name: status_mix
SELECT CASE WHEN is_cancelled THEN 'Cancelled' WHEN is_delayed_15 THEN 'Delayed'
            ELSE 'On time' END AS status, count(*) AS flights
FROM analytics_marts.fct_flights
WHERE %(source)s = 'ALL' OR data_source = %(source)s
GROUP BY 1;

-- name: airports_map
SELECT a.airport_id, a.iata_code, a.airport_name, a.city, a.country_name, a.continent,
       a.latitude, a.longitude, a.is_hub, a.timezone,
       COALESCE(sum(d.departures), 0)                  AS departures,
       round(avg(d.on_time_pct), 1)                    AS on_time_pct
FROM analytics_marts.dim_airport a
LEFT JOIN analytics_marts.mart_airport_daily d
       ON d.airport_iata = a.iata_code AND (%(source)s = 'ALL' OR d.data_source = %(source)s)
GROUP BY a.airport_id, a.iata_code, a.airport_name, a.city, a.country_name, a.continent,
         a.latitude, a.longitude, a.is_hub, a.timezone;

-- name: network_summary
SELECT (SELECT count(*) FROM analytics_marts.dim_airport)                AS airports,
       (SELECT count(DISTINCT country_name) FROM analytics_marts.dim_airport) AS countries,
       (SELECT count(*) FROM analytics_marts.dim_airport WHERE is_hub)   AS hubs,
       (SELECT count(*) FROM analytics_marts.dim_route)                  AS routes;

-- name: top_routes
SELECT route_code, haul_type, flights, delayed_pct, avg_arr_delay_min
FROM analytics_marts.mart_route_performance
WHERE %(source)s = 'ALL' OR data_source = %(source)s
ORDER BY flights DESC LIMIT 15;

-- name: flight_board
-- Live simulated flights around "now" (the simulation clock), with the current gate.
SELECT al.iata_code || f.flight_number                          AS flight,
       o.iata_code                                              AS origin,
       d.iata_code                                              AS destination,
       to_char(f.sched_dep_utc AT TIME ZONE o.timezone, 'HH24:MI') AS departs_local,
       to_char(f.sched_arr_utc AT TIME ZONE d.timezone, 'HH24:MI') AS arrives_local,
       g.gate_code                                              AS gate,
       f.status_code                                            AS status,
       f.dep_delay_min                                          AS delay_min,
       f.sched_dep_utc
FROM core.flights f
JOIN core.routes r   ON r.route_id = f.route_id
JOIN core.airports o ON o.airport_id = r.origin_airport_id
JOIN core.airports d ON d.airport_id = r.dest_airport_id
LEFT JOIN core.airlines al ON al.airline_id = f.airline_id
LEFT JOIN analytics_staging.stg_flight_current_gate g ON g.flight_id = f.flight_id
WHERE f.is_simulated
  AND f.sched_dep_utc BETWEEN sim.clock() - interval '3 hours' AND sim.clock() + interval '6 hours'
  AND (%(airport)s = 'ALL' OR o.iata_code = %(airport)s OR d.iata_code = %(airport)s)
  AND (%(status)s = 'ALL' OR f.status_code = %(status)s)
ORDER BY f.sched_dep_utc
LIMIT 300;

-- name: board_airports
SELECT DISTINCT o.iata_code
FROM core.flights f JOIN core.routes r USING (route_id)
JOIN core.airports o ON o.airport_id = r.origin_airport_id
WHERE f.is_simulated AND o.is_hub
ORDER BY 1;

-- name: weather_latest
-- Latest observation per airport.
SELECT DISTINCT ON (w.airport_id)
       a.iata_code, a.airport_name, a.city, a.country_code, a.latitude, a.longitude,
       w.obs_time_utc, w.temp_c, w.wind_speed_kt, w.wind_dir_deg, w.visibility_sm,
       w.pressure_hpa, w.cloud_cover, w.flight_category, w.raw_metar
FROM core.weather_observations w
JOIN core.airports a ON a.airport_id = w.airport_id
WHERE a.is_network
ORDER BY w.airport_id, w.obs_time_utc DESC;

-- name: weather_history
SELECT w.obs_time_utc, w.temp_c, w.wind_speed_kt, w.visibility_sm, w.flight_category
FROM core.weather_observations w
JOIN core.airports a ON a.airport_id = w.airport_id
WHERE a.iata_code = %(airport)s
ORDER BY w.obs_time_utc;

-- name: cancellation_causes
SELECT data_source, cause, cancellations, share_pct
FROM analytics_marts.mart_cancellation_causes
WHERE %(source)s = 'ALL' OR data_source = %(source)s
ORDER BY cancellations DESC;

-- name: airline_ranking
SELECT airline_iata, airline_name, flights, on_time_pct, cancel_pct, avg_arr_delay_min
FROM analytics_marts.mart_airline_performance
WHERE (%(source)s = 'ALL' OR data_source = %(source)s) AND flights >= 100
ORDER BY flights DESC LIMIT 15;

-- name: worst_airports
SELECT airport_iata, airport_name, sum(departures) AS departures,
       round(avg(on_time_pct), 1) AS on_time_pct, round(avg(cancel_pct), 2) AS cancel_pct
FROM analytics_marts.mart_airport_daily
WHERE %(source)s = 'ALL' OR data_source = %(source)s
GROUP BY airport_iata, airport_name
HAVING sum(departures) >= 300
ORDER BY on_time_pct ASC LIMIT 10;

-- name: delay_by_hour
SELECT extract(hour FROM sched_dep_utc)::int AS hour_utc,
       round(100.0 * avg(is_delayed_15::int), 1) AS delayed_pct, count(*) AS flights
FROM analytics_marts.fct_flights
WHERE (%(source)s = 'ALL' OR data_source = %(source)s) AND NOT is_cancelled
GROUP BY 1 ORDER BY 1;

-- name: flight_history
-- Historical changes (SCD Type 2, Part 5): flights that changed the most.
SELECT flight_number, versions, status_changes, gate_changes, delay_changes, current_status, status_path
FROM analytics_marts.mart_flight_history
ORDER BY versions DESC, gate_changes DESC LIMIT 15;

-- name: complaints
SELECT category_name, sum(complaints) AS complaints, round(avg(avg_sentiment), 3) AS avg_sentiment
FROM analytics_marts.mart_complaints_summary
GROUP BY category_name ORDER BY complaints DESC;

-- name: pipeline_status
-- Last run of every pipeline (all parts log into ops.pipeline_runs).
SELECT DISTINCT ON (pipeline_name)
       pipeline_name, task_name, status, started_at_utc, finished_at_utc,
       rows_in, rows_out, round(extract(epoch FROM finished_at_utc - started_at_utc)::numeric, 1) AS seconds
FROM ops.pipeline_runs
ORDER BY pipeline_name, started_at_utc DESC;

-- name: quality_summary
SELECT dataset, count(*) AS checks, count(*) FILTER (WHERE passed) AS passed,
       count(*) FILTER (WHERE NOT passed AND severity = 'ERROR') AS errors,
       count(*) FILTER (WHERE NOT passed AND severity <> 'ERROR') AS warnings,
       max(checked_at_utc) AS last_checked
FROM ops.latest_quality_checks
GROUP BY dataset ORDER BY dataset;

-- name: quality_failures
SELECT dataset, check_name, severity, detail, checked_at_utc
FROM ops.latest_quality_checks
WHERE NOT passed ORDER BY severity, dataset;

-- name: recent_alerts
SELECT a.created_at_utc, a.severity, a.alert_type, ap.iata_code AS airport, a.message
FROM core.alerts a LEFT JOIN core.airports ap ON ap.airport_id = a.airport_id
ORDER BY a.created_at_utc DESC LIMIT 20;

-- name: stream_lag
SELECT topic, waiting_in_outbox, oldest_age_seconds FROM stream.v_lag;

-- name: row_counts
SELECT 'Real BTS flights' AS dataset, count(*) AS rows FROM core.flights WHERE data_source = 'BTS'
UNION ALL SELECT 'Simulated flights', count(*) FROM core.flights WHERE is_simulated
UNION ALL SELECT 'Flight events', count(*) FROM core.flight_events
UNION ALL SELECT 'Weather observations', count(*) FROM core.weather_observations
UNION ALL SELECT 'Passengers', count(*) FROM core.passengers
UNION ALL SELECT 'Lakehouse flights (Part 4)', count(*) FROM lakehouse.fact_flights
UNION ALL SELECT 'Analytics flights (Part 5)', count(*) FROM analytics_marts.fct_flights;
