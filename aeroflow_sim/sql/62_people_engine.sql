-- =====================================================================
-- AeroFlow · Part 2b · 62_people_engine.sql
--   SELECT sim.generate_passengers(200000);     synthetic passengers
--   SELECT sim.book_flight(flight_id);          fill one flight with bookings
--   SELECT sim.backfill();                      aircraft + bookings for existing flights
--   sim.generate_complaints(flight)             called by the flight trigger
--   sim.process_complaints(now)                 staff handle complaints over time
--   sim.link_weather(now)                       weather at departure / arrival
--   sim.detect_alerts(now)                      bad weather + delay anomalies (z-score)
--   SELECT sim.storm('CAI', 3, 90);             demo: a storm delays an airport
--   SELECT sim.tick_all();                      everything above, once
-- =====================================================================

-- ---------------------------------------------------------------- passengers
-- Name pools per region, so names fit the nationality (synthetic people only)
CREATE TABLE IF NOT EXISTS sim.name_pools (region text, kind text, names text[], PRIMARY KEY (region, kind));
INSERT INTO sim.name_pools VALUES
 ('ARAB','F','{Aisha,Amira,Fatma,Hana,Laila,Mariam,Mona,Nadia,Nour,Rania,Salma,Sara,Yasmin,Zeinab,Huda,Dina,Reem,Farah}'),
 ('ARAB','M','{Ahmed,Ali,Hassan,Ibrahim,Karim,Mahmoud,Mohamed,Mustafa,Omar,Tarek,Youssef,Ziad,Khaled,Amr,Hamza,Sami,Fares,Nabil}'),
 ('ARAB','L','{Abdelrahman,El-Sayed,Farouk,Hassan,Hussein,Ibrahim,Mahmoud,Mostafa,Osman,Saleh,Zaki,Khalil,Haddad,Nasser,Mansour,Fathy,Gamal,Rashid}'),
 ('EASTASIA','F','{Mei,Yuki,Hana,Li,Ying,Sakura,Ji-woo,Min-ji,Xin,Aiko,Lan,Hui}'),
 ('EASTASIA','M','{Wei,Kenji,Hiroshi,Jun,Min-jun,Hao,Takeshi,Chen,Ryu,Jian,Seo-jun,Tao}'),
 ('EASTASIA','L','{Chen,Wang,Li,Zhang,Liu,Kim,Lee,Park,Tanaka,Suzuki,Nakamura,Sato,Nguyen,Tran,Huang,Lin}'),
 ('SOUTHASIA','F','{Priya,Ananya,Aisha,Fatima,Kavya,Meera,Riya,Sana,Nisha,Divya}'),
 ('SOUTHASIA','M','{Rahul,Arjun,Amit,Vikram,Rohan,Imran,Bilal,Sanjay,Karan,Ravi}'),
 ('SOUTHASIA','L','{Patel,Singh,Sharma,Banerjee,Khan,Rahman,Gupta,Reddy,Iyer,Chowdhury,Perera,Shrestha}'),
 ('LATIN','F','{Ana,Maria,Lucia,Sofia,Camila,Valentina,Isabella,Gabriela,Julia,Beatriz,Carmen,Elena}'),
 ('LATIN','M','{Carlos,Mateo,Lucas,Paulo,Diego,Javier,Miguel,Santiago,Rafael,Joao,Luis,Pedro}'),
 ('LATIN','L','{Garcia,Gomez,Fernandez,Silva,Santos,Costa,Rodriguez,Lopez,Martinez,Pereira,Rossi,Ferrari,Moreno,Ruiz}'),
 ('AFRICA','F','{Amara,Nia,Zola,Ayana,Chiamaka,Folake,Thandiwe,Wanjiru,Abena,Imani}'),
 ('AFRICA','M','{Kwame,Chidi,Tunde,Sipho,Kofi,Jabari,Emeka,Thabo,Moses,Daniel}'),
 ('AFRICA','L','{Okafor,Mensah,Adeyemi,Nkosi,Mwangi,Diallo,Traore,Banda,Okoro,Kamau,Mbeki,Owusu}'),
 ('OTHER','F','{Emma,Olivia,Chloe,Ingrid,Julia,Grace,Anna,Sophie,Laura,Elena,Hannah,Nina}'),
 ('OTHER','M','{James,Liam,Noah,Daniel,David,Samuel,Adam,Ivan,Lukas,Thomas,Erik,Jan}'),
 ('OTHER','L','{Smith,Johnson,Brown,Williams,Anderson,Muller,Schmidt,Martin,Dubois,Kowalski,Novak,Jensen,Ivanova,Yilmaz,Moreau,Taylor}')
ON CONFLICT (region, kind) DO UPDATE SET names = EXCLUDED.names;

CREATE OR REPLACE FUNCTION sim.name_region(p_country text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
      WHEN p_country IN ('EG','SA','AE','QA','KW','BH','OM','JO','LB','SY','IQ','YE','LY','TN','DZ','MA','SD','PS','MR') THEN 'ARAB'
      WHEN p_country IN ('CN','JP','KR','KP','TW','HK','MO','VN','MN','SG') THEN 'EASTASIA'
      WHEN p_country IN ('IN','PK','BD','LK','NP','BT','MV','AF') THEN 'SOUTHASIA'
      WHEN p_country IN ('ES','PT','IT','BR','MX','AR','CO','CL','PE','VE','EC','BO','PY','UY','CU','DO','GT','HN','SV','NI','CR','PA','PR') THEN 'LATIN'
      WHEN p_country IN ('NG','GH','KE','ZA','ET','TZ','UG','SN','CI','CM','AO','MZ','ZM','ZW','RW','ML','BF','NE','TD','CD','CG','GA','BJ','TG','SL','LR','GN','MW','NA','BW','MG') THEN 'AFRICA'
      ELSE 'OTHER' END
$$;

CREATE OR REPLACE FUNCTION sim.generate_passengers(p_count integer, p_seed float8 DEFAULT NULL)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE v_n integer; v_countries text[];
BEGIN
    IF p_seed IS NOT NULL THEN PERFORM setseed(p_seed); END IF;
    PERFORM set_config('aeroflow.source', 'SIMULATOR', true);
    -- nationality weighted by how many network airports a country has
    SELECT array_agg(country_code) INTO v_countries FROM core.airports WHERE is_network;

    WITH base AS (
        SELECT nextval('sim.passenger_seq') AS no,
               CASE WHEN random() < 0.5 THEN 'F' ELSE 'M' END AS gender,
               v_countries[1 + floor(random() * array_length(v_countries, 1))::int] AS nationality,
               random() AS r1, random() AS r2, random() AS u,
               CASE WHEN random() < 0.08 THEN 2 + floor(random() * 16)::int        -- children 2-17
                    ELSE 18 + floor(random() * 62)::int END AS age_years           -- adults 18-79
        FROM generate_series(1, p_count)
    ), named AS (
        SELECT b.*, fp.names[1 + floor(b.r1 * array_length(fp.names, 1))::int] AS first_name,
                    lp.names[1 + floor(b.r2 * array_length(lp.names, 1))::int] AS last_name
        FROM base b
        JOIN sim.name_pools fp ON fp.region = sim.name_region(b.nationality) AND fp.kind = b.gender
        JOIN sim.name_pools lp ON lp.region = sim.name_region(b.nationality) AND lp.kind = 'L'
    )
    INSERT INTO core.passengers (passenger_no, first_name, last_name, gender, birth_date, nationality,
                                 loyalty_points, tier_id, email)
    SELECT no, first_name, last_name, gender,
           current_date - (age_years * 365 + floor(random() * 365)::int), nationality,
           CASE WHEN u < 0.70 THEN floor(random() * 10000)::int                    -- ~70% BASIC
                WHEN u < 0.88 THEN 10000 + floor(random() * 30000)::int            -- ~18% SILVER
                WHEN u < 0.97 THEN 40000 + floor(random() * 60000)::int            -- ~9%  GOLD
                ELSE 100000 + floor(random() * 150000)::int END,                   -- ~3%  PLATINUM
           1,
           lower(regexp_replace(first_name || '.' || last_name, '[^A-Za-z.]', '', 'g')) || '.' || no || '@example.com'
    FROM named;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN v_n;
END $$;

-- ---------------------------------------------------------------- bookings
-- Seat map from the aircraft type, load factor 70-95%, fares from distance.
CREATE OR REPLACE FUNCTION sim.book_flight(p_flight uuid, p_load float8 DEFAULT NULL)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE f record; v_load float8; v_max bigint; v_n integer; v_status text;
BEGIN
    SELECT fl.flight_id, fl.status_code, fl.sched_dep_utc, fl.sched_arr_utc, r.distance_km,
           t.seats_first, t.seats_business, t.seats_economy, t.economy_seats_per_row, t.body_type
    INTO f
    FROM core.flights fl JOIN core.routes r USING (route_id)
    JOIN core.aircraft a USING (aircraft_id) JOIN core.aircraft_types t USING (aircraft_type_id)
    WHERE fl.flight_id = p_flight AND fl.is_simulated;
    IF NOT FOUND THEN RETURN 0; END IF;                 -- no aircraft yet
    IF EXISTS (SELECT 1 FROM core.bookings WHERE flight_id = p_flight) THEN RETURN 0; END IF;

    SELECT max(passenger_no) INTO v_max FROM core.passengers;
    IF v_max IS NULL THEN RETURN 0; END IF;
    PERFORM set_config('aeroflow.source', 'SIMULATOR', true);
    v_load := COALESCE(p_load, 0.70 + random() * 0.25);
    v_status := CASE WHEN f.status_code IN ('BOARDING', 'DEPARTED', 'IN_AIR', 'LANDED') THEN 'BOARDED'
                     WHEN f.status_code IN ('ARRIVED', 'DIVERTED') THEN 'COMPLETED'
                     WHEN f.status_code = 'CANCELLED' THEN 'CANCELLED' ELSE 'CONFIRMED' END;

    WITH cabins AS (     -- cabin, seats, seats per row, first row number, load factor
        SELECT * FROM (VALUES
            ('FIRST',    f.seats_first,    4, 1, v_load - 0.25),
            ('BUSINESS', f.seats_business, CASE WHEN f.body_type = 'WIDE' THEN 6 ELSE 4 END,
                         1 + ceil(f.seats_first / 4.0)::int, v_load - 0.15),
            ('ECONOMY',  f.seats_economy,  f.economy_seats_per_row,
                         1 + ceil(f.seats_first / 4.0)::int
                           + ceil(f.seats_business / (CASE WHEN f.body_type = 'WIDE' THEN 6 ELSE 4 END)::numeric)::int,
                         v_load)) c(cabin, seats, per_row, first_row, lf)
        WHERE seats > 0
    ), seats AS (
        SELECT c.cabin, c.lf, c.seats, (c.first_row + (s - 1) / c.per_row) || substr(
                   CASE c.per_row WHEN 4 THEN 'ACDF' WHEN 5 THEN 'ACDEF' WHEN 6 THEN 'ABCDEF'
                                  WHEN 8 THEN 'ACDEFGHK' WHEN 9 THEN 'ABCDEFGHK' ELSE 'ABCDEFGHJK' END,
                   1 + (s - 1) % c.per_row, 1) AS seat_no,
               row_number() OVER (PARTITION BY c.cabin ORDER BY random()) AS pick
        FROM cabins c CROSS JOIN LATERAL generate_series(1, c.seats) s
    ), chosen AS (
        SELECT s.*, 1 + floor(random() * v_max)::bigint AS pno FROM seats s
        WHERE s.pick <= round(s.seats * GREATEST(s.lf, 0.2))
    ), free AS (         -- rule: a passenger is never on two flights at the same time (+2h buffer)
        SELECT ch.*, p.passenger_id FROM chosen ch JOIN core.passengers p ON p.passenger_no = ch.pno
        WHERE NOT EXISTS (SELECT 1 FROM core.bookings b2 JOIN core.flights f2 ON f2.flight_id = b2.flight_id
                          WHERE b2.passenger_id = p.passenger_id AND b2.status <> 'CANCELLED'
                            AND tstzrange(f2.sched_dep_utc - interval '2 hours', f2.sched_arr_utc + interval '2 hours')
                             && tstzrange(f.sched_dep_utc, f.sched_arr_utc))
    )
    INSERT INTO core.bookings (passenger_id, flight_id, cabin_class, seat_no, fare_usd, booking_channel,
                               status, booked_at_utc)
    SELECT DISTINCT ON (ch.passenger_id) ch.passenger_id, p_flight, ch.cabin, ch.seat_no,
           round(((40 + f.distance_km * 0.09)
                  * CASE ch.cabin WHEN 'FIRST' THEN 6 WHEN 'BUSINESS' THEN 3.2 ELSE 1 END
                  * (0.7 + random() * 0.7))::numeric, 2),
           (ARRAY['WEB', 'WEB', 'APP', 'APP', 'APP', 'AGENT', 'AIRPORT'])[1 + floor(random() * 7)::int],
           v_status,
           f.sched_dep_utc - make_interval(days => 1 + floor(random() * 120)::int)
    FROM free ch
    ORDER BY ch.passenger_id
    ON CONFLICT DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN v_n;
END $$;

-- aircraft + bookings for simulated flights created before this part existed.
-- Works in batches (p_limit flights per call): the runner COMMITs and ANALYZEs between
-- batches, otherwise PostgreSQL keeps planning for an empty bookings table (very slow).
CREATE TABLE IF NOT EXISTS sim.backfill_done (flight_id uuid PRIMARY KEY REFERENCES core.flights (flight_id) ON DELETE CASCADE);
DROP FUNCTION IF EXISTS sim.backfill();
CREATE OR REPLACE FUNCTION sim.backfill(p_limit integer DEFAULT 300) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_rec record; v_air int := 0; v_bk bigint := 0; v_done int := 0; v_left bigint;
BEGIN
    PERFORM set_config('aeroflow.source', 'SIMULATOR', true);
    FOR v_rec IN SELECT flight_id FROM core.flights WHERE is_simulated AND aircraft_id IS NULL
                 ORDER BY sched_dep_utc LIMIT p_limit LOOP
        PERFORM sim.assign_aircraft(v_rec.flight_id);
        v_air := v_air + 1;
    END LOOP;
    FOR v_rec IN SELECT f.flight_id FROM core.flights f
                 WHERE f.is_simulated AND f.aircraft_id IS NOT NULL
                   AND NOT EXISTS (SELECT 1 FROM core.bookings b WHERE b.flight_id = f.flight_id)
                   AND NOT EXISTS (SELECT 1 FROM sim.backfill_done d WHERE d.flight_id = f.flight_id)
                 ORDER BY f.sched_dep_utc LIMIT p_limit
    LOOP
        v_bk := v_bk + sim.book_flight(v_rec.flight_id);
        INSERT INTO sim.backfill_done VALUES (v_rec.flight_id) ON CONFLICT DO NOTHING;
        v_done := v_done + 1;
    END LOOP;
    SELECT count(*) INTO v_left FROM core.flights f
    WHERE f.is_simulated
      AND (f.aircraft_id IS NULL
           OR (NOT EXISTS (SELECT 1 FROM core.bookings b WHERE b.flight_id = f.flight_id)
               AND NOT EXISTS (SELECT 1 FROM sim.backfill_done d WHERE d.flight_id = f.flight_id)));
    RETURN jsonb_build_object('aircraft_assigned', v_air, 'flights_booked', v_done,
                              'bookings_created', v_bk, 'remaining', v_left);
END $$;

-- alerts for flights that were delayed / cancelled / diverted before the alert rules existed
CREATE OR REPLACE FUNCTION sim.backfill_alerts() RETURNS integer LANGUAGE plpgsql AS $$
DECLARE v_n integer;
BEGIN
    INSERT INTO core.alerts (alert_type, severity, flight_id, message, details, dedupe_key, created_at_utc)
    SELECT CASE WHEN f.status_code = 'CANCELLED' THEN 'CANCELLATION'
                WHEN f.status_code = 'DIVERTED' THEN 'DIVERSION' ELSE 'BIG_DELAY' END,
           CASE WHEN f.status_code = 'DIVERTED' OR f.dep_delay_min >= 180 THEN 'CRITICAL' ELSE 'WARNING' END,
           f.flight_id,
           format('Flight %s (%s->%s) %s', al.iata_code || f.flight_number, o.iata_code, d.iata_code,
                  CASE WHEN f.status_code = 'CANCELLED' THEN 'cancelled'
                       WHEN f.status_code = 'DIVERTED' THEN 'diverted'
                       ELSE 'delayed ' || f.dep_delay_min || ' min' END),
           jsonb_build_object('delay_min', f.dep_delay_min, 'backfilled', true),
           CASE WHEN f.status_code = 'CANCELLED' THEN 'CANCEL:' WHEN f.status_code = 'DIVERTED' THEN 'DIVERT:'
                ELSE 'BIG_DELAY:' END || f.flight_id,
           now()
    FROM core.flights f JOIN core.airlines al USING (airline_id) JOIN core.routes r USING (route_id)
    JOIN core.airports o ON o.airport_id = r.origin_airport_id
    JOIN core.airports d ON d.airport_id = r.dest_airport_id
    WHERE f.is_simulated
      AND (f.dep_delay_min >= 60 OR f.status_code IN ('CANCELLED', 'DIVERTED'))
      AND NOT EXISTS (SELECT 1 FROM core.alerts a WHERE a.flight_id = f.flight_id)
    ON CONFLICT (dedupe_key) DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN v_n;
END $$;

-- ---------------------------------------------------------------- complaints
-- Probability rises with the delay; GOLD/PLATINUM complain a bit more often.
CREATE OR REPLACE FUNCTION sim.generate_complaints(p_flight uuid) RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE f record; v_n integer;
BEGIN
    SELECT fl.flight_id, fl.status_code, COALESCE(fl.arr_delay_min, fl.dep_delay_min, 0) AS delay,
           al.iata_code || fl.flight_number AS flight_no
    INTO f FROM core.flights fl JOIN core.airlines al USING (airline_id) WHERE fl.flight_id = p_flight;

    WITH cand AS (
        SELECT b.passenger_id, p.tier_id, random() AS u, random() AS c
        FROM core.bookings b JOIN core.passengers p USING (passenger_id)
        WHERE b.flight_id = p_flight AND b.status IN ('COMPLETED', 'CANCELLED')
    ), picked AS (
        SELECT cand.*,
               CASE WHEN f.status_code = 'CANCELLED' THEN
                        CASE WHEN c < 0.70 THEN 2 WHEN c < 0.90 THEN 5 ELSE 4 END
                    WHEN f.delay >= 15 THEN
                        CASE WHEN c < 0.65 THEN 1 WHEN c < 0.80 THEN 5 WHEN c < 0.90 THEN 4 ELSE 3 END
                    ELSE CASE WHEN c < 0.40 THEN 3 WHEN c < 0.60 THEN 6 WHEN c < 0.80 THEN 7
                              WHEN c < 0.95 THEN 4 ELSE 8 END
               END AS category_id
        FROM cand
        WHERE u < (CASE WHEN f.status_code = 'CANCELLED' THEN 0.12
                        WHEN f.delay >= 180 THEN 0.12
                        WHEN f.delay >= 60  THEN 0.05
                        WHEN f.delay >= 15  THEN 0.015
                        ELSE 0.003 END) * CASE WHEN tier_id >= 3 THEN 1.5 ELSE 1 END
    )
    INSERT INTO core.complaints (passenger_id, flight_id, category_id, complaint_text, sentiment_score,
                                 priority, channel, created_at_utc)
    SELECT pk.passenger_id, p_flight, pk.category_id,
           CASE pk.category_id
             WHEN 1 THEN (ARRAY['Flight %s was %s minutes late and nobody explained why.',
                                'I missed my connection because %s arrived %s minutes late.',
                                'Waited at the gate for hours, %s left %s minutes after schedule.'])[1 + floor(random() * 3)::int]
             WHEN 2 THEN (ARRAY['My flight %s was cancelled at the last minute (%s).',
                                'Flight %s got cancelled and I had to find a hotel myself. %s',
                                'Cancellation of %s ruined my trip, no alternative was offered. %s'])[1 + floor(random() * 3)::int]
             WHEN 3 THEN (ARRAY['My suitcase did not arrive with flight %s. %s',
                                'Baggage was damaged on %s, the handle is broken. %s',
                                'Waited a long time at the belt after %s for my bags. %s'])[1 + floor(random() * 3)::int]
             WHEN 4 THEN (ARRAY['The crew on %s was rude when I asked for help. %s',
                                'Check-in staff for %s were very unhelpful. %s'])[1 + floor(random() * 2)::int]
             WHEN 5 THEN (ARRAY['I want a refund for flight %s. %s',
                                'Please compensate me for the problems with %s. %s'])[1 + floor(random() * 2)::int]
             WHEN 6 THEN (ARRAY['My seat on %s was broken and would not recline. %s',
                                'I paid for a window seat on %s but got a middle seat. %s'])[1 + floor(random() * 2)::int]
             WHEN 7 THEN (ARRAY['The food on %s was cold and tasteless. %s',
                                'No vegetarian meal on %s even though I ordered one. %s'])[1 + floor(random() * 2)::int]
             ELSE 'General feedback about flight %s. %s'
           END,
           LEAST(0.2, GREATEST(-1, -0.25 - f.delay / 400.0 + (random() - 0.5) * 0.4
                                   - CASE WHEN f.status_code = 'CANCELLED' THEN 0.4 ELSE 0 END)),
           CASE WHEN f.delay >= 180 OR (f.status_code = 'CANCELLED' AND pk.tier_id >= 3) THEN 'URGENT'
                WHEN pk.tier_id >= 3 OR f.delay >= 60 OR f.status_code = 'CANCELLED' THEN 'HIGH'
                WHEN f.delay >= 15 THEN 'MEDIUM' ELSE 'LOW' END,
           (ARRAY['WEB', 'APP', 'APP', 'EMAIL', 'AIRPORT'])[1 + floor(random() * 5)::int],
           sim.clock()
    FROM picked pk;
    GET DIAGNOSTICS v_n = ROW_COUNT;

    -- put the real flight number / delay into the text
    UPDATE core.complaints c
    SET complaint_text = format(c.complaint_text, f.flight_no,
                                CASE WHEN c.category_id = 1 THEN f.delay::text
                                     WHEN c.category_id = 2 THEN COALESCE((SELECT cancellation_reason_code
                                          FROM core.flights WHERE flight_id = p_flight), '') ELSE '' END)
    WHERE c.flight_id = p_flight AND c.complaint_text LIKE '%\%s%';
    RETURN v_n;
END $$;

-- staff take complaints IN_PROGRESS after ~2h, resolve them after 6-30h, close 24h later
CREATE OR REPLACE FUNCTION sim.process_complaints(p_now timestamptz DEFAULT now()) RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE v_ops integer[]; n1 int; n2 int; n3 int;
BEGIN
    SELECT array_agg(u.user_id) INTO v_ops FROM core.users u JOIN core.roles r USING (role_id)
    WHERE r.role_name = 'OPERATOR' AND u.is_active;
    PERFORM set_config('aeroflow.sim_time', p_now::text, true);
    PERFORM set_config('aeroflow.source', 'SIMULATOR', true);

    UPDATE core.complaints
    SET status = 'IN_PROGRESS',
        assigned_to = CASE WHEN v_ops IS NULL THEN NULL
                           ELSE v_ops[1 + abs(hashtext(complaint_id::text)) % array_length(v_ops, 1)] END
    WHERE status = 'OPEN' AND created_at_utc <= p_now - interval '2 hours';
    GET DIAGNOSTICS n1 = ROW_COUNT;

    UPDATE core.complaints SET status = 'RESOLVED'
    WHERE status = 'IN_PROGRESS'
      AND created_at_utc <= p_now - make_interval(hours => 6 + abs(hashtext(complaint_id::text)) % 25);
    GET DIAGNOSTICS n2 = ROW_COUNT;

    UPDATE core.complaints SET status = 'CLOSED'
    WHERE status = 'RESOLVED' AND resolved_at_utc <= p_now - interval '24 hours';
    GET DIAGNOSTICS n3 = ROW_COUNT;
    RETURN n1 + n2 + n3;
END $$;

-- ---------------------------------------------------------------- weather <-> flights
-- latest METAR at the airport, at most 60 minutes before departure / arrival
CREATE OR REPLACE FUNCTION sim.link_weather(p_now timestamptz DEFAULT now()) RETURNS integer LANGUAGE plpgsql AS $$
DECLARE n1 int; n2 int;
BEGIN
    INSERT INTO core.flight_weather (flight_id, phase, observation_id, minutes_before)
    SELECT f.flight_id, 'DEPARTURE', w.observation_id,
           floor(extract(epoch FROM f.sched_dep_utc - w.obs_time_utc) / 60)::int
    FROM core.flights f JOIN core.routes r USING (route_id)
    CROSS JOIN LATERAL (SELECT observation_id, obs_time_utc FROM core.weather_observations w
                        WHERE w.airport_id = r.origin_airport_id
                          AND w.obs_time_utc BETWEEN f.sched_dep_utc - interval '60 minutes' AND f.sched_dep_utc
                        ORDER BY w.obs_time_utc DESC LIMIT 1) w
    WHERE f.is_simulated AND f.sched_dep_utc BETWEEN p_now - interval '2 days' AND p_now
      AND NOT EXISTS (SELECT 1 FROM core.flight_weather fw WHERE fw.flight_id = f.flight_id AND fw.phase = 'DEPARTURE')
    ON CONFLICT DO NOTHING;
    GET DIAGNOSTICS n1 = ROW_COUNT;

    INSERT INTO core.flight_weather (flight_id, phase, observation_id, minutes_before)
    SELECT f.flight_id, 'ARRIVAL', w.observation_id,
           floor(extract(epoch FROM f.sched_arr_utc - w.obs_time_utc) / 60)::int
    FROM core.flights f JOIN core.routes r USING (route_id)
    CROSS JOIN LATERAL (SELECT observation_id, obs_time_utc FROM core.weather_observations w
                        WHERE w.airport_id = r.dest_airport_id
                          AND w.obs_time_utc BETWEEN f.sched_arr_utc - interval '60 minutes' AND f.sched_arr_utc
                        ORDER BY w.obs_time_utc DESC LIMIT 1) w
    WHERE f.is_simulated AND f.sched_arr_utc BETWEEN p_now - interval '2 days' AND p_now
      AND NOT EXISTS (SELECT 1 FROM core.flight_weather fw WHERE fw.flight_id = f.flight_id AND fw.phase = 'ARRIVAL')
    ON CONFLICT DO NOTHING;
    GET DIAGNOSTICS n2 = ROW_COUNT;
    RETURN n1 + n2;
END $$;

-- ---------------------------------------------------------------- alerts + anomaly detection
-- BAD_WEATHER  : IFR/LIFR at an airport with departures in the next 3 hours
-- DELAY_ANOMALY: share of delayed departures (from 2h ago to 2h ahead) at one airport is
--                far above the normal BTS rate. z = (p - p0) / sqrt(p0 (1 - p0) / n)
--                z >= 3 -> WARNING, z >= 5 -> CRITICAL  (needs at least 5 flights)
CREATE OR REPLACE FUNCTION sim.detect_alerts(p_now timestamptz DEFAULT now()) RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE v_p0 float8; v_before bigint; v_after bigint; r record;
BEGIN
    PERFORM set_config('aeroflow.sim_time', p_now::text, true);
    SELECT count(*) INTO v_before FROM core.alerts;
    SELECT p_delay INTO v_p0 FROM sim.bts_profile;
    v_p0 := COALESCE(v_p0, 0.2);

    FOR r IN
        SELECT DISTINCT ON (w.airport_id) w.airport_id, a.iata_code, w.flight_category, w.obs_time_utc,
               w.visibility_sm, w.wind_speed_kt
        FROM core.weather_observations w JOIN core.airports a USING (airport_id)
        WHERE w.obs_time_utc BETWEEN p_now - interval '2 hours' AND p_now
          AND EXISTS (SELECT 1 FROM core.flights f JOIN core.routes rt USING (route_id)
                      WHERE f.is_simulated AND rt.origin_airport_id = w.airport_id
                        AND f.sched_dep_utc BETWEEN p_now AND p_now + interval '3 hours')
        ORDER BY w.airport_id, w.obs_time_utc DESC
    LOOP
        IF r.flight_category IN ('IFR', 'LIFR') THEN
            PERFORM sim.raise_alert('BAD_WEATHER',
                CASE WHEN r.flight_category = 'LIFR' THEN 'CRITICAL' ELSE 'WARNING' END,
                'WX:' || r.airport_id || ':' || r.obs_time_utc,
                format('%s weather at %s (visibility %s sm, wind %s kt)', r.flight_category, r.iata_code,
                       COALESCE(r.visibility_sm::text, '?'), COALESCE(r.wind_speed_kt::text, '?')),
                NULL, r.airport_id,
                jsonb_build_object('flight_category', r.flight_category, 'obs_time_utc', r.obs_time_utc));
        END IF;
    END LOOP;

    FOR r IN
        SELECT x.*, (x.p - v_p0) / sqrt(v_p0 * (1 - v_p0) / x.n) AS z
        FROM (SELECT rt.origin_airport_id AS airport_id, a.iata_code, count(*) AS n,
                     count(*) FILTER (WHERE COALESCE(f.dep_delay_min, 0) >= 15) AS delayed,
                     avg((COALESCE(f.dep_delay_min, 0) >= 15)::int)::float8 AS p,
                     round(avg(f.dep_delay_min) FILTER (WHERE f.dep_delay_min >= 15)) AS avg_delay
              FROM core.flights f JOIN core.routes rt USING (route_id)
              JOIN core.airports a ON a.airport_id = rt.origin_airport_id
              WHERE f.is_simulated AND f.status_code <> 'CANCELLED'
                AND f.sched_dep_utc BETWEEN p_now - interval '2 hours' AND p_now + interval '2 hours'
              GROUP BY 1, 2 HAVING count(*) >= 5) x
    LOOP
        IF r.z >= 3 THEN
            PERFORM sim.raise_alert('DELAY_ANOMALY', CASE WHEN r.z >= 5 THEN 'CRITICAL' ELSE 'WARNING' END,
                'ANOMALY:' || r.airport_id || ':' || date_trunc('hour', p_now),
                format('Unusual delays at %s: %s of %s departures delayed (normal %s%%)',
                       r.iata_code, r.delayed, r.n, round(v_p0::numeric * 100)),
                NULL, r.airport_id,
                jsonb_build_object('flights', r.n, 'delayed', r.delayed, 'delayed_share', round(r.p::numeric, 3),
                                   'normal_share', round(v_p0::numeric, 3), 'z_score', round(r.z::numeric, 2),
                                   'avg_delay_min', r.avg_delay));
        END IF;
    END LOOP;

    SELECT count(*) INTO v_after FROM core.alerts;
    RETURN v_after - v_before;
END $$;

-- Demo: a storm hits one airport - every departure in the next hours is delayed
CREATE OR REPLACE FUNCTION sim.storm(p_iata text, p_hours integer DEFAULT 3, p_minutes integer DEFAULT 90)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE v_rec record; v_n integer := 0;
BEGIN
    FOR v_rec IN SELECT f.flight_id FROM core.flights f JOIN core.routes r USING (route_id)
                 JOIN core.airports a ON a.airport_id = r.origin_airport_id
                 WHERE f.is_simulated AND a.iata_code = upper(p_iata)
                   AND f.status_code IN ('SCHEDULED', 'DELAYED', 'BOARDING')
                   AND f.sched_dep_utc BETWEEN sim.clock() - interval '1 hour'
                                           AND sim.clock() + make_interval(hours => p_hours)
    LOOP
        PERFORM sim.delay_flight(v_rec.flight_id, GREATEST(20, (p_minutes * (0.5 + random()))::int), 'WEATHER');
        v_n := v_n + 1;
    END LOOP;
    PERFORM sim.detect_alerts(sim.clock());
    RETURN v_n;
END $$;

-- ---------------------------------------------------------------- one full step of the world
CREATE OR REPLACE FUNCTION sim.tick_all(p_now timestamptz DEFAULT now()) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE res jsonb;
BEGIN
    res := sim.tick(p_now);
    RETURN res || jsonb_build_object(
        'complaints_processed', sim.process_complaints(p_now),
        'weather_links', sim.link_weather(p_now),
        'new_alerts', sim.detect_alerts(p_now));
END $$;
