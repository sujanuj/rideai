-- Bulk load: 50,000 riders, 2,000 drivers and 1,000,000 trips (+ ~5M timeline events) from real NYC TLC trips.
-- Needs the staging table bulk_nyc_input, which seed/load-bulk.sh creates and fills first. Run it via that script.
--
-- Real: pickup time/weekday, zones, distance, duration (see seed/build_nyc_bulk_input.py). Synthetic: people,
-- drivers, matching, lateness, cancellations. Trips have no GPS route line and no AI insight (kept light for size).
-- Accounts use the domain @bulk.rideai.test (password "seed-pass"); re-running replaces them, and never touches
-- real accounts or the small @seed.rideai.test demo data.

\set ON_ERROR_STOP on
SELECT setseed(0.42);
\timing on

BEGIN;
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ---------- 0. clean up a previous bulk run ----------
CREATE TEMP TABLE old_trips ON COMMIT DROP AS
    SELECT t.id FROM trips t JOIN users u ON u.id = t.rider_id WHERE u.email LIKE '%@bulk.rideai.test';
DELETE FROM trip_insights WHERE trip_id IN (SELECT id FROM old_trips);
DELETE FROM trip_events   WHERE trip_id IN (SELECT id FROM old_trips);
DELETE FROM trips         WHERE id      IN (SELECT id FROM old_trips);
DELETE FROM drivers WHERE user_id IN (SELECT id FROM users WHERE email LIKE '%@bulk.rideai.test');
DELETE FROM users WHERE email LIKE '%@bulk.rideai.test';

-- ---------- 1. people ----------
INSERT INTO users (email, password_hash, full_name, role, created_at)
SELECT 'bulk-rider-' || g || '@bulk.rideai.test', h.hash, 'Bulk Rider ' || g, 'RIDER', now() - interval '60 days'
FROM generate_series(1, 50000) g, (SELECT crypt('seed-pass', gen_salt('bf', 10)) AS hash) h;

INSERT INTO users (email, password_hash, full_name, role, created_at)
SELECT 'bulk-driver-' || g || '@bulk.rideai.test', h.hash, 'Bulk Driver ' || g, 'DRIVER', now() - interval '60 days'
FROM generate_series(1, 2000) g, (SELECT crypt('seed-pass', gen_salt('bf', 10)) AS hash) h;

INSERT INTO drivers (user_id, vehicle, plate, rating, status)
SELECT u.id, (ARRAY['Toyota Prius','Honda Civic','Tesla Model 3','Hyundai Ioniq','Kia Niro','Ford Escape','Chevy Bolt'])[1 + n % 7],
       'BK' || lpad(n::text, 5, '0'), round((4.3 + random() * 0.7)::numeric, 1), 'OFFLINE'
FROM (SELECT id, substring(email FROM 'bulk-driver-(\d+)@')::int AS n FROM users WHERE email LIKE 'bulk-driver-%@bulk.rideai.test') u;

CREATE TEMP TABLE rider_map  ON COMMIT DROP AS SELECT substring(email FROM 'bulk-rider-(\d+)@')::int AS n, id FROM users WHERE email LIKE 'bulk-rider-%@bulk.rideai.test';
CREATE TEMP TABLE driver_map ON COMMIT DROP AS SELECT substring(email FROM 'bulk-driver-(\d+)@')::int AS n, id FROM users WHERE email LIKE 'bulk-driver-%@bulk.rideai.test';
CREATE UNIQUE INDEX ON rider_map (n);
CREATE UNIQUE INDEX ON driver_map (n);

-- ---------- 2. one row per trip with every random draw made once ----------
-- Whole-week shift so every trip lands in the last ~30 days and keeps its weekday.
CREATE TEMP TABLE b1 ON COMMIT DROP AS
SELECT x.*, CASE WHEN x.req > now() - interval '2 hours' THEN x.req - interval '7 days' ELSE x.req END AS requested_at
FROM (
    SELECT nextval('trips_id_seq') AS id,
           1 + floor(50000 * power(random(), 1.4))::int AS rider_n,
           1 + floor(2000 * random())::int              AS driver_n,
           plat, plng, dlat, dlng, est_dist, est_dur,
           greatest(600, round(250 + 120 * est_dist / 1000.0 + 30 * est_dur / 60.0))::int AS fare,
           random() AS r_out, random() AS r_match, random() AS r_eta, random() AS r_late, random() AS r_wait,
           random() AS r_board, random() AS r_ride, random() AS r_dist, random() AS r_cancel, random() AS r_by,
           (pickup_local + 7 * ceil(((now() AT TIME ZONE 'America/New_York')::date - 1 - DATE '2024-01-31') / 7.0)::int
                           * interval '1 day') AT TIME ZONE 'America/New_York' AS req
    FROM bulk_nyc_input
) x;

CREATE TEMP TABLE b2 ON COMMIT DROP AS
SELECT b1.*,
       CASE WHEN r_out < 0.90 THEN 'COMPLETED' WHEN r_out < 0.97 THEN 'CANCELLED_LATE' ELSE 'UNMATCHED' END AS outcome,
       20 + floor(power(r_match, 2) * 160)::int AS match_s,
       120 + floor(r_eta * 480)::int            AS eta_s,
       round((120 + floor(r_eta * 480)) * CASE WHEN r_late < 0.15 THEN 1.5 + r_wait * 0.8 ELSE 0.75 + r_wait * 0.5 END)::int AS wait_s,
       20 + floor(r_board * 160)::int           AS boarding_s,
       round(est_dur * (0.88 + r_ride * 0.2))::int   AS ride_s,
       round(est_dist * (0.99 + r_dist * 0.06))::int AS act_dist,
       rm.id AS rider_id, dm.id AS driver_id
FROM b1
JOIN rider_map  rm ON rm.n = b1.rider_n
JOIN driver_map dm ON dm.n = b1.driver_n;

-- ---------- 3. trips ----------
INSERT INTO trips (id, rider_id, driver_id, status, pickup_lat, pickup_lng, dropoff_lat, dropoff_lng,
                   est_distance_m, est_duration_s, fare_cents, requested_at, accepted_at, arrived_at, started_at,
                   completed_at, cancelled_at, cancel_reason, pickup_eta_s, actual_distance_m)
SELECT id, rider_id, CASE WHEN outcome = 'UNMATCHED' THEN NULL ELSE driver_id END,
       CASE outcome WHEN 'COMPLETED' THEN 'COMPLETED' ELSE 'CANCELLED' END,
       plat, plng, dlat, dlng, est_dist, est_dur, fare, requested_at,
       CASE WHEN outcome <> 'UNMATCHED' THEN requested_at + make_interval(secs => match_s) END,
       CASE WHEN outcome = 'COMPLETED' THEN requested_at + make_interval(secs => match_s + wait_s) END,
       CASE WHEN outcome = 'COMPLETED' THEN requested_at + make_interval(secs => match_s + wait_s + boarding_s) END,
       CASE WHEN outcome = 'COMPLETED' THEN requested_at + make_interval(secs => match_s + wait_s + boarding_s + ride_s) END,
       CASE outcome WHEN 'CANCELLED_LATE' THEN requested_at + make_interval(secs => match_s + round(wait_s * (0.2 + 0.7 * r_cancel))::int)
                    WHEN 'UNMATCHED' THEN requested_at + interval '300 seconds' END,
       CASE outcome WHEN 'CANCELLED_LATE' THEN CASE WHEN r_by < 0.7 THEN 'Changed my mind' ELSE 'Rider not at pickup' END
                    WHEN 'UNMATCHED' THEN 'NO_DRIVERS_AVAILABLE' END,
       CASE WHEN outcome <> 'UNMATCHED' THEN eta_s END,
       CASE WHEN outcome = 'COMPLETED' THEN act_dist END
FROM b2;

-- ---------- 4. timeline events ----------
INSERT INTO trip_events (trip_id, type, payload, created_at)
SELECT id, 'RIDE_REQUESTED', jsonb_build_object('distanceMeters', est_dist, 'durationSeconds', est_dur, 'fareCents', fare, 'routeSource', 'osrm'), requested_at FROM b2
UNION ALL SELECT id, 'DRIVER_ASSIGNED', jsonb_build_object('driverId', driver_id, 'pickupEtaSeconds', eta_s), requested_at + make_interval(secs => match_s) FROM b2 WHERE outcome <> 'UNMATCHED'
UNION ALL SELECT id, 'DRIVER_ARRIVED', '{}'::jsonb, requested_at + make_interval(secs => match_s + wait_s) FROM b2 WHERE outcome = 'COMPLETED'
UNION ALL SELECT id, 'TRIP_STARTED', '{}'::jsonb, requested_at + make_interval(secs => match_s + wait_s + boarding_s) FROM b2 WHERE outcome = 'COMPLETED'
UNION ALL SELECT id, 'TRIP_COMPLETED', jsonb_build_object('actualDistanceMeters', act_dist), requested_at + make_interval(secs => match_s + wait_s + boarding_s + ride_s) FROM b2 WHERE outcome = 'COMPLETED'
UNION ALL SELECT id, 'TRIP_CANCELLED', jsonb_build_object('by', CASE WHEN r_by < 0.7 THEN 'RIDER' ELSE 'DRIVER' END), requested_at + make_interval(secs => match_s + round(wait_s * (0.2 + 0.7 * r_cancel))::int) FROM b2 WHERE outcome = 'CANCELLED_LATE'
UNION ALL SELECT id, 'NO_DRIVERS_AVAILABLE', '{}'::jsonb, requested_at + interval '300 seconds' FROM b2 WHERE outcome = 'UNMATCHED';

COMMIT;

ANALYZE users; ANALYZE drivers; ANALYZE trips; ANALYZE trip_events;

SELECT status, count(*) AS trips, round(avg(fare_cents) / 100.0, 2) AS avg_fare_usd,
       min(requested_at)::date AS first_day, max(requested_at)::date AS last_day
FROM trips t JOIN users u ON u.id = t.rider_id WHERE u.email LIKE '%@bulk.rideai.test' GROUP BY status ORDER BY status;
