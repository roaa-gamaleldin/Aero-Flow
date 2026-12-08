-- =====================================================================
-- AeroFlow · 40_quality_checks.sql
-- Every check is one SQL query. Results go to ops.quality_checks
-- (history kept) and the latest run is in the view ops.latest_quality_checks.
-- severity ERROR  -> the pipeline stops (data must not be used)
-- severity WARNING-> recorded for review, pipeline continues
-- =====================================================================
WITH run AS (SELECT now() AS ts)
INSERT INTO ops.quality_checks (checked_at_utc, dataset, check_name, severity, passed, detail)
SELECT run.ts, c.* FROM run, (

-- ------------------------------------------------------------- countries / airports
SELECT 'countries', 'at least 240 countries loaded', 'ERROR',
       count(*) >= 240, count(*)::text || ' countries' FROM core.countries
UNION ALL
SELECT 'airports', 'network has at least 1,000 airports', 'ERROR',
       count(*) >= 1000, count(*)::text || ' network airports in '
       || count(DISTINCT country_code) || ' countries'
FROM core.airports WHERE is_network
UNION ALL
SELECT 'airports', 'network covers all 6 inhabited continents', 'ERROR',
       count(DISTINCT c.continent) = 6, string_agg(DISTINCT c.continent, ',')
FROM core.airports a JOIN core.countries c USING (country_code) WHERE a.is_network
UNION ALL
SELECT 'airports', 'all 30 hubs present and in the network', 'ERROR',
       count(*) = 30, count(*)::text || '/30'
FROM raw.hub_airports h JOIN core.airports a
  ON a.icao_code = upper(trim(h.icao_code)) AND a.is_network AND a.is_hub
 AND a.iata_code = upper(trim(h.iata_code))
UNION ALL
SELECT 'airports', 'hub time zones match the expected values', 'ERROR',
       count(*) = 0, COALESCE(string_agg(a.icao_code || ':' || a.timezone, ', '), 'all 30 match')
FROM raw.hub_airports h JOIN core.airports a ON a.icao_code = upper(trim(h.icao_code))
WHERE a.timezone IS DISTINCT FROM h.expected_timezone
UNION ALL
SELECT 'airports', 'every network airport has a valid IANA time zone', 'ERROR',
       count(*) = 0, count(*)::text || ' without'
FROM core.airports a WHERE a.is_network
  AND NOT EXISTS (SELECT 1 FROM pg_timezone_names z WHERE z.name = a.timezone)
UNION ALL
SELECT 'airports', 'rejected airport rows', 'WARNING',
       count(*) = 0, count(*)::text || ' rows' FROM ops.rejected_rows WHERE dataset = 'airports'
UNION ALL
SELECT 'airports', 'large scheduled airports left out of network', 'WARNING',
       count(*) = 0, count(*)::text || ' (missing code, time zone or duplicate code)'
FROM staging.airports_final
WHERE airport_type = 'large_airport' AND scheduled_service AND NOT is_network

-- ------------------------------------------------------------- airlines
UNION ALL
SELECT 'airlines', 'official name present for every BTS carrier', 'ERROR',
       count(*) FILTER (WHERE airline_name LIKE 'Unknown (%') = 0,
       count(*)::text || ' BTS carriers'
FROM core.airlines WHERE in_bts_data
UNION ALL
SELECT 'airlines', 'OpenFlights records agree with BTS names', 'WARNING',
       count(*) = 0, COALESCE(string_agg(iata_code, ', '), 'none')
FROM core.airlines WHERE quality_flags LIKE 'openflights_outdated%'

-- ------------------------------------------------------------- flights
UNION ALL
SELECT 'flights', 'BTS flights loaded', 'ERROR',
       count(*) > 0, count(*)::text || ' flights' FROM core.flights WHERE data_source = 'BTS'
UNION ALL
SELECT 'flights', 'every flight in scope was loaded or rejected', 'ERROR',
       (SELECT count(*) FROM staging.bts_scope)
       = (SELECT count(*) FROM core.flights WHERE data_source = 'BTS')
         + (SELECT count(*) FROM ops.rejected_rows WHERE dataset = 'flights'),
       (SELECT count(*) FROM staging.bts_scope)::text || ' in scope'
UNION ALL
SELECT 'flights', 'actual departure equals BTS DepTime (100%)', 'ERROR',
       bool_and(to_char(actual_dep_local, 'HH24MI') = replace(dep_time_hhmm, '2400', '0000')),
       round(100.0 * avg((to_char(actual_dep_local, 'HH24MI')
                          = replace(dep_time_hhmm, '2400', '0000'))::int), 4)::text || '%'
FROM staging.bts_flights WHERE dep_delay_min IS NOT NULL AND dep_time_hhmm IS NOT NULL
UNION ALL
SELECT 'flights', 'local scheduled arrival equals BTS CRSArrTime (>= 99.9%)', 'ERROR',
       avg((to_char(sched_arr_local, 'HH24MI')
            = lpad(((arr_min % 1440) / 60 * 100 + arr_min % 60)::text, 4, '0'))::int) >= 0.999,
       round(100.0 * avg((to_char(sched_arr_local, 'HH24MI')
            = lpad(((arr_min % 1440) / 60 * 100 + arr_min % 60)::text, 4, '0'))::int), 4)::text || '%'
FROM staging.bts_flights
UNION ALL
SELECT 'flights', 'cancelled flights have no actual times', 'ERROR',
       count(*) = 0, count(*)::text || ' rows'
FROM core.flights WHERE status_code = 'CANCELLED' AND (actual_dep_utc IS NOT NULL OR actual_arr_utc IS NOT NULL)
UNION ALL
SELECT 'flights', 'cancelled flights have a cancellation reason', 'WARNING',
       count(*) = 0, count(*)::text || ' without reason'
FROM core.flights WHERE status_code = 'CANCELLED' AND cancellation_reason_code IS NULL
UNION ALL
SELECT 'flights', 'completed flights have an arrival delay value', 'WARNING',
       count(*) = 0, count(*)::text || ' rows'
FROM core.flights WHERE status_code = 'ARRIVED' AND arr_delay_min IS NULL
UNION ALL
SELECT 'flights', 'rejected flight rows', 'WARNING',
       count(*) = 0, count(*)::text || ' rows' FROM ops.rejected_rows WHERE dataset = 'flights'
UNION ALL
SELECT 'flights', 'delay causes do not exceed the arrival delay', 'WARNING',
       count(*) = 0, count(*)::text || ' flights'
FROM (SELECT f.flight_id FROM core.flights f JOIN core.flight_delays d USING (flight_id)
      GROUP BY f.flight_id, f.arr_delay_min HAVING sum(d.delay_minutes) > f.arr_delay_min + 1) x

-- ------------------------------------------------------------- weather
UNION ALL
SELECT 'weather', 'weather observations loaded', 'ERROR',
       count(*) > 0, count(*)::text || ' observations' FROM core.weather_observations
UNION ALL
SELECT 'weather', 'at least 85% of network airports have weather', 'WARNING',
       avg((EXISTS (SELECT 1 FROM core.weather_observations w WHERE w.airport_id = a.airport_id))::int) >= 0.85,
       sum((EXISTS (SELECT 1 FROM core.weather_observations w WHERE w.airport_id = a.airport_id))::int)::text
       || '/' || count(*) || ' airports'
FROM core.airports a WHERE a.is_network
UNION ALL
SELECT 'weather', 'all 30 hubs have weather', 'WARNING',
       count(*) = 0, COALESCE(string_agg(a.icao_code, ', '), 'all hubs covered')
FROM core.airports a WHERE a.is_hub
  AND NOT EXISTS (SELECT 1 FROM core.weather_observations w WHERE w.airport_id = a.airport_id)
UNION ALL
SELECT 'weather', 'no observation in the future', 'ERROR',
       count(*) = 0, count(*)::text || ' rows'
FROM core.weather_observations WHERE obs_time_utc > now() + interval '1 hour'
UNION ALL
SELECT 'weather', 'rejected weather rows', 'WARNING',
       count(*) = 0, count(*)::text || ' rows' FROM ops.rejected_rows WHERE dataset = 'weather'
) AS c(dataset, check_name, severity, passed, detail);
