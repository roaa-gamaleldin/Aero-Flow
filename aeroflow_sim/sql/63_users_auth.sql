-- =====================================================================
-- AeroFlow · Part 2b · 63_users_auth.sql
-- Roles, demo users and login - all in SQL.
--   OWNER    : sees and does everything (passenger personal data, audit, pipeline health)
--   OPERATOR : runs operations: delays, gates, cancellations, complaints, alerts
--   ANALYST  : reads everything except personal data
--   PUBLIC   : what an airport website shows - flights, airports, gates
-- Passwords are stored as bcrypt hashes (pgcrypto). Login returns a random
-- session token; only its sha256 hash is stored.
-- DEMO PASSWORDS - change them before showing the project to anyone outside the team:
--   SELECT core.set_password('owner@aeroflow.local', 'a-new-strong-password');
-- =====================================================================
INSERT INTO core.roles (role_name, description, permissions) VALUES
  ('OWNER',    'Full access', '["*"]'),
  ('OPERATOR', 'Airport operations staff',
   '["airports:read","flights:read","flights:write","simulation:run","passengers:read",
     "complaints:read","complaints:write","alerts:read","alerts:write"]'),
  ('ANALYST',  'Reads data for analysis, no personal data',
   '["airports:read","flights:read","passengers:read","complaints:read","alerts:read","ops:read"]'),
  ('PUBLIC',   'Airport-website view', '["airports:read","flights:read"]')
ON CONFLICT (role_name) DO UPDATE SET permissions = EXCLUDED.permissions,
                                      description = EXCLUDED.description;

INSERT INTO core.users (full_name, email, password_hash, role_id)
SELECT u.full_name, u.email, crypt(u.pw, gen_salt('bf', 8)), r.role_id
FROM (VALUES ('Project Owner',    'owner@aeroflow.local',    'Owner#2026',    'OWNER'),
             ('Ops Agent Cairo',  'ops1@aeroflow.local',     'Operator#2026', 'OPERATOR'),
             ('Ops Agent Dubai',  'ops2@aeroflow.local',     'Operator#2026', 'OPERATOR'),
             ('Data Analyst',     'analyst@aeroflow.local',  'Analyst#2026',  'ANALYST'),
             ('Website Visitor',  'viewer@aeroflow.local',   'Viewer#2026',   'PUBLIC')) u(full_name, email, pw, role)
JOIN core.roles r ON r.role_name = u.role
ON CONFLICT (email) DO NOTHING;

-- does this user have this permission?
CREATE OR REPLACE FUNCTION core.user_can(p_user integer, p_permission text) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT COALESCE((SELECT r.permissions ? '*' OR r.permissions ? p_permission
                     FROM core.users u JOIN core.roles r USING (role_id)
                     WHERE u.user_id = p_user AND u.is_active), false)
$$;

-- login: returns a token (valid 12 hours) or raises an error
CREATE OR REPLACE FUNCTION core.login(p_email text, p_password text)
RETURNS TABLE (token text, user_id integer, full_name text, role_name text, permissions jsonb)
LANGUAGE plpgsql AS $$
DECLARE v_user record; v_token text;
BEGIN
    SELECT u.user_id, u.full_name, u.password_hash, r.role_name, r.permissions INTO v_user
    FROM core.users u JOIN core.roles r USING (role_id)
    WHERE lower(u.email) = lower(p_email) AND u.is_active;

    IF NOT FOUND OR v_user.password_hash <> crypt(p_password, v_user.password_hash) THEN
        INSERT INTO core.audit_log (user_id, action, table_name, record_id, source)
        VALUES (v_user.user_id, 'LOGIN_FAILED', 'core.users', lower(p_email), sim.source());
        RAISE EXCEPTION 'Wrong email or password' USING ERRCODE = 'invalid_password';
    END IF;

    v_token := encode(gen_random_bytes(32), 'hex');
    INSERT INTO core.user_sessions (token_hash, user_id, expires_at_utc)
    VALUES (encode(digest(v_token, 'sha256'), 'hex'), v_user.user_id, now() + interval '12 hours');
    UPDATE core.users SET last_login_utc = now() WHERE core.users.user_id = v_user.user_id;
    INSERT INTO core.audit_log (user_id, action, table_name, record_id, source)
    VALUES (v_user.user_id, 'LOGIN', 'core.users', v_user.user_id::text, sim.source());

    RETURN QUERY SELECT v_token, v_user.user_id, v_user.full_name, v_user.role_name, v_user.permissions;
END $$;

-- who owns this token? (no rows = not logged in / expired)
CREATE OR REPLACE FUNCTION core.session_user_info(p_token text)
RETURNS TABLE (user_id integer, full_name text, role_name text, permissions jsonb)
LANGUAGE sql STABLE AS $$
    SELECT u.user_id, u.full_name, r.role_name, r.permissions
    FROM core.user_sessions s JOIN core.users u USING (user_id) JOIN core.roles r USING (role_id)
    WHERE s.token_hash = encode(digest(p_token, 'sha256'), 'hex')
      AND s.expires_at_utc > now() AND u.is_active
$$;

CREATE OR REPLACE FUNCTION core.set_password(p_email text, p_password text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    IF length(p_password) < 8 THEN
        RAISE EXCEPTION 'Password must have at least 8 characters' USING ERRCODE = 'check_violation';
    END IF;
    UPDATE core.users SET password_hash = crypt(p_password, gen_salt('bf', 8)) WHERE lower(email) = lower(p_email);
    IF NOT FOUND THEN RAISE EXCEPTION 'No user %', p_email USING ERRCODE = 'no_data_found'; END IF;
    DELETE FROM core.user_sessions s USING core.users u
    WHERE s.user_id = u.user_id AND lower(u.email) = lower(p_email);     -- log out everywhere
END $$;

-- Passenger data without personal details (for roles without "*")
CREATE OR REPLACE VIEW core.v_passengers_masked AS
SELECT passenger_id, passenger_no,
       first_name, left(last_name, 1) || '.' AS last_name,
       gender, date_part('year', age(birth_date))::int AS age, nationality,
       t.tier_name, loyalty_points,
       regexp_replace(email, '^(.).*@', '\1***@') AS email
FROM core.passengers p JOIN core.loyalty_tiers t USING (tier_id);

-- Observability: health of every pipeline step over the last 24 hours
CREATE OR REPLACE VIEW ops.v_pipeline_health AS
SELECT pipeline_name, task_name,
       count(*) AS runs_24h,
       count(*) FILTER (WHERE status = 'FAILED') AS failures_24h,
       round(avg(latency_ms) / 1000.0, 1) AS avg_seconds,
       round(max(latency_ms) / 1000.0, 1) AS max_seconds,
       sum(rows_out) AS rows_out_24h,
       max(finished_at_utc) AS last_run_utc,
       (array_agg(status ORDER BY run_id DESC))[1] AS last_status
FROM ops.pipeline_runs
WHERE started_at_utc >= now() - interval '24 hours'
GROUP BY 1, 2 ORDER BY 1, 2;
