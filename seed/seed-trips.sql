-- RideAI demo data: 40 riders, 15 drivers, 500 trips spread over the last 30 days around ASU Tempe.
--
--   docker compose exec -T postgres psql -U rideai -d rideai -v ON_ERROR_STOP=1 < seed/seed-trips.sql
--
-- Safe to re-run: it first deletes everything it created before (matched by the email domain
-- @seed.rideai.test) and never touches real accounts. All seed accounts share the password
-- "seed-pass", so you can log in as seed-rider-1@seed.rideai.test or seed-driver-1@seed.rideai.test.
--
-- What you get: ~88% completed trips, ~8% cancelled after a driver accepted, ~4% where no driver
-- was found; busy hours around 8am / 5pm / evenings; late pickups, slow rides and detours with the
-- matching DELAY_DETECTED events; a trip_insights row per completed trip (written by the offline
-- "template" writer, not Claude). Fares use the same formula as FareCalculator (250 + 120/km + 30/min, min 600).
-- Seed drivers are OFFLINE and there is nothing in Redis, so they never take part in live matching.

\set ON_ERROR_STOP on
SELECT setseed(0.42);   -- same shape of data every run (timestamps still move with "now")

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;   -- for bcrypt hashes the backend's login accepts

-- ---------- 0. clean up a previous run ----------
CREATE TEMP TABLE old_trips ON COMMIT DROP AS
    SELECT t.id FROM trips t JOIN users u ON u.id = t.rider_id WHERE u.email LIKE '%@seed.rideai.test';
DELETE FROM trip_insights WHERE trip_id IN (SELECT id FROM old_trips);
DELETE FROM trip_events   WHERE trip_id IN (SELECT id FROM old_trips);
DELETE FROM trips         WHERE id      IN (SELECT id FROM old_trips);
DELETE FROM drivers WHERE user_id IN (SELECT id FROM users WHERE email LIKE '%@seed.rideai.test');
DELETE FROM users WHERE email LIKE '%@seed.rideai.test';

-- ---------- 1. people ----------
INSERT INTO users (email, password_hash, full_name, role, created_at)
SELECT 'seed-rider-' || g || '@seed.rideai.test',
       h.hash,
       (ARRAY['Alex','Priya','Marco','Aisha','Wei','Sofia','Jamal','Elena','Ravi','Hana','Diego','Nora'])[1 + g % 12]
         || ' ' ||
       (ARRAY['Nguyen','Patel','Garcia','Smith','Kim','Johnson','Lopez','Brown','Khan','Martin'])[1 + (g * 7) % 10],
       'RIDER',
       now() - interval '35 days'
FROM generate_series(1, 40) g,
     (SELECT crypt('seed-pass', gen_salt('bf', 10)) AS hash) h;

INSERT INTO users (email, password_hash, full_name, role, created_at)
SELECT 'seed-driver-' || g || '@seed.rideai.test',
       h.hash,
       (ARRAY['Sam','Dana','Omar','Lena','Victor','Mei','Carlos','Fatima','Tom','Ines','Raj','Jo','Luca','Yara','Ben'])[g],
       'DRIVER',
       now() - interval '35 days'
FROM generate_series(1, 15) g,
     (SELECT crypt('seed-pass', gen_salt('bf', 10)) AS hash) h;

INSERT INTO drivers (user_id, vehicle, plate, rating, status)
SELECT u.id,
       (ARRAY['Toyota Prius','Honda Civic','Tesla Model 3','Hyundai Ioniq','Kia Niro','Ford Escape','Chevy Bolt'])[1 + n % 7],
       'SD' || lpad(n::text, 4, '0'),
       round((4.3 + random() * 0.7)::numeric, 1),
       'OFFLINE'
FROM (SELECT id, substring(email FROM 'seed-driver-(\d+)@')::int AS n
      FROM users WHERE email LIKE 'seed-driver-%@seed.rideai.test') u;

-- ---------- 2. build the 500 trips in stages (temp tables, so each random value is drawn once) ----------
-- Hour-of-day weights (local Phoenix time): quiet at night, peaks at 8am, 5pm and the evening.
CREATE TEMP TABLE hour_weights ON COMMIT DROP AS
SELECT (o - 1)::int AS h, sum(w) OVER (ORDER BY o) AS cum
FROM unnest(ARRAY[1,1,1,1,1,2,4,8,10,6,4,5,7,6,5,6,8,10,9,8,8,7,5,3]) WITH ORDINALITY AS t(w, o);

-- s0: raw random draws, one row per trip
CREATE TEMP TABLE s0 ON COMMIT DROP AS
SELECT n,
       nextval('trips_id_seq') AS id,
       1 + floor(40 * power(random(), 1.6))::int AS rider_n,        -- a few heavy riders, a long tail
       1 + floor(15 * random())::int             AS driver_n,
       floor(30 * random())::int                 AS day_off,
       random() * (SELECT max(cum) FROM hour_weights) AS hour_draw,
       floor(60 * random())::int AS minute, floor(60 * random())::int AS second,
       random() AS r1, random() AS r2, random() AS r3, random() AS r4, random() AS r5, random() AS r6,
       random() AS r7, random() AS r8, random() AS r9, random() AS r10, random() AS r11, random() AS r12,
       random() AS r13, random() AS r14, random() AS r15, random() AS r16, random() AS r17, random() AS r18
FROM generate_series(1, 500) n;

-- s1: when and where
CREATE TEMP TABLE s1 ON COMMIT DROP AS
SELECT x.*,
       CASE WHEN x.req > now() - interval '2 hours' THEN x.req - interval '1 day' ELSE x.req END AS requested_at
FROM (
    SELECT s0.*, hw.h AS hour,
           (date_trunc('day', now() AT TIME ZONE 'America/Phoenix') - s0.day_off * interval '1 day'
             + hw.h * interval '1 hour' + s0.minute * interval '1 minute' + s0.second * interval '1 second')
             AT TIME ZONE 'America/Phoenix' AS req
    FROM s0
    JOIN hour_weights hw ON hw.h = (SELECT min(h) FROM hour_weights WHERE cum >= s0.hour_draw)
) x;

CREATE TEMP TABLE s2 ON COMMIT DROP AS
SELECT s1.*,
       33.4242 + pr * cos(pth) / 111320.0                                   AS plat,
       -111.9281 + pr * sin(pth) / (111320.0 * cos(radians(33.4242)))       AS plng
FROM (
    SELECT s1.*, 4000 * sqrt(r1) AS pr, 2 * pi() * r2 AS pth,
           1500 + 5500 * power(r3, 1.3) AS sm, 2 * pi() * r4 AS bearing
    FROM s1
) s1;

-- s3: drop-off, distance, duration, fare
CREATE TEMP TABLE s3 ON COMMIT DROP AS
SELECT s2.*,
       plat + sm * cos(bearing) / 111320.0                             AS dlat,
       plng + sm * sin(bearing) / (111320.0 * cos(radians(plat)))      AS dlng,
       d.est_dist,
       d.est_dur,
       greatest(600, round(250 + 120 * d.est_dist / 1000.0 + 30 * d.est_dur / 60.0))::int AS fare
FROM s2,
LATERAL (SELECT round(sm * (1.2 + 0.25 * r5))::int AS est_dist) a,
LATERAL (SELECT a.est_dist,
                round(a.est_dist / ((8 + 4 * r6) / CASE WHEN hour IN (7,8,16,17) THEN 1.25 ELSE 1 END))::int AS est_dur) d;

-- s4: outcome and timeline in seconds
CREATE TEMP TABLE s4 ON COMMIT DROP AS
SELECT s3.*,
       CASE WHEN r7 < 0.88 THEN 'COMPLETED' WHEN r7 < 0.96 THEN 'CANCELLED_LATE' ELSE 'UNMATCHED' END AS outcome,
       (r8 < 0.2)                                                                   AS declined,
       20 + floor(power(r9, 2) * 160)::int + CASE WHEN r8 < 0.2 THEN 15 ELSE 0 END  AS match_s,
       120 + floor(r10 * 480)::int                                                  AS eta_s,
       (r11 < 0.15)                                                                 AS late,
       CASE WHEN r12 < 0.05 THEN 300 + floor(r13 * 200)::int ELSE 20 + floor(r13 * 160)::int END AS boarding_s,
       CASE WHEN r14 < 0.12 THEN 1.3 + r15 * 0.4 ELSE 0.88 + r15 * 0.2 END         AS ride_factor,
       CASE WHEN r16 < 0.08 THEN 1.2 + r17 * 0.2 ELSE 0.99 + r17 * 0.06 END        AS dist_factor
FROM s3;

CREATE TEMP TABLE s5 ON COMMIT DROP AS
SELECT s4.*,
       round(eta_s * CASE WHEN late THEN 1.5 + r18 * 0.8 ELSE 0.75 + r18 * 0.5 END)::int AS wait_s,
       round(est_dur * ride_factor)::int  AS ride_s,
       round(est_dist * dist_factor)::int AS act_dist,
       ru.id AS rider_id,
       du.id AS driver_id,
       ou.id AS other_driver_id
FROM s4
JOIN users ru ON ru.email = 'seed-rider-'  || rider_n  || '@seed.rideai.test'
JOIN users du ON du.email = 'seed-driver-' || driver_n || '@seed.rideai.test'
JOIN users ou ON ou.email = 'seed-driver-' || (1 + driver_n % 15) || '@seed.rideai.test';

-- s6: absolute timestamps + flags
CREATE TEMP TABLE s6 ON COMMIT DROP AS
SELECT s5.*,
       requested_at + make_interval(secs => match_s)                                  AS accepted_at,
       requested_at + make_interval(secs => match_s + wait_s)                         AS arrived_at,
       requested_at + make_interval(secs => match_s + wait_s + boarding_s)            AS started_at,
       requested_at + make_interval(secs => match_s + wait_s + boarding_s + ride_s)   AS completed_at,
       requested_at + make_interval(secs => match_s + round(wait_s * (0.2 + 0.7 * r12))::int) AS cancelled_late_at,
       requested_at + interval '300 seconds'                                          AS unmatched_at,
       (r13 < 0.7)                                                                    AS cancelled_by_rider,
       array_remove(ARRAY[
           CASE WHEN match_s >= 120 THEN 'SLOW_MATCH' END,
           CASE WHEN wait_s - eta_s >= 300 THEN 'LATE_PICKUP' END,
           CASE WHEN wait_s >= 600 THEN 'LONG_WAIT' END,
           CASE WHEN boarding_s >= 300 THEN 'LONG_BOARDING' END,
           CASE WHEN ride_s - est_dur >= 300 THEN 'SLOW_RIDE' END,
           CASE WHEN act_dist > est_dist * 1.15 THEN 'ROUTE_DEVIATION' END,
           CASE WHEN wait_s - eta_s >= 300 OR ride_s - est_dur >= 300 THEN 'DELAY_ALERT' END
       ], NULL) AS flag_list
FROM s5;

-- ---------- 3. trips ----------
INSERT INTO trips (id, rider_id, driver_id, status,
                   pickup_lat, pickup_lng, dropoff_lat, dropoff_lng, route,
                   est_distance_m, est_duration_s, fare_cents,
                   requested_at, accepted_at, arrived_at, started_at, completed_at,
                   cancelled_at, cancel_reason, pickup_eta_s, actual_distance_m)
SELECT id, rider_id,
       CASE WHEN outcome = 'UNMATCHED' THEN NULL ELSE driver_id END,
       CASE outcome WHEN 'COMPLETED' THEN 'COMPLETED' ELSE 'CANCELLED' END,
       plat, plng, dlat, dlng,
       CASE WHEN outcome = 'COMPLETED' THEN
            ST_SetSRID(ST_MakeLine(ARRAY[
                ST_MakePoint(plng, plat),
                ST_MakePoint((plng + dlng) / 2 + (r1 - 0.5) * 0.003, (plat + dlat) / 2 + (r2 - 0.5) * 0.003),
                ST_MakePoint(dlng, dlat)]), 4326)::geography END,
       est_dist, est_dur, fare,
       requested_at,
       CASE WHEN outcome <> 'UNMATCHED' THEN accepted_at END,
       CASE WHEN outcome = 'COMPLETED' THEN arrived_at END,
       CASE WHEN outcome = 'COMPLETED' THEN started_at END,
       CASE WHEN outcome = 'COMPLETED' THEN completed_at END,
       CASE outcome WHEN 'CANCELLED_LATE' THEN cancelled_late_at WHEN 'UNMATCHED' THEN unmatched_at END,
       CASE outcome
            WHEN 'CANCELLED_LATE' THEN CASE WHEN cancelled_by_rider
                 THEN (ARRAY['Changed my mind','Driver is too far away','Booked by mistake'])[1 + floor(r14 * 3)::int]
                 ELSE 'Rider not at pickup' END
            WHEN 'UNMATCHED' THEN 'NO_DRIVERS_AVAILABLE' END,
       CASE WHEN outcome <> 'UNMATCHED' THEN eta_s END,
       CASE WHEN outcome = 'COMPLETED' THEN act_dist END
FROM s6;

-- ---------- 4. the event timeline the AI assistant reads ----------
INSERT INTO trip_events (trip_id, type, payload, created_at)
SELECT id, 'RIDE_REQUESTED',
       jsonb_build_object('distanceMeters', est_dist, 'durationSeconds', est_dur, 'fareCents', fare, 'routeSource', 'osrm'),
       requested_at
FROM s6
UNION ALL  -- offer to the first driver (an unmatched trip only ever sees declines)
SELECT id, 'DRIVER_OFFERED',
       jsonb_build_object('driverId', CASE WHEN declined OR outcome = 'UNMATCHED' THEN other_driver_id ELSE driver_id END),
       requested_at + interval '2 seconds'
FROM s6
UNION ALL
SELECT id, 'DRIVER_DECLINED', jsonb_build_object('driverId', other_driver_id), requested_at + interval '10 seconds'
FROM s6 WHERE declined OR outcome = 'UNMATCHED'
UNION ALL
SELECT id, 'DRIVER_OFFERED', jsonb_build_object('driverId', driver_id), requested_at + interval '11 seconds'
FROM s6 WHERE declined AND outcome <> 'UNMATCHED'
UNION ALL
SELECT id, 'DRIVER_ASSIGNED',
       jsonb_build_object('driverId', driver_id, 'pickupEtaSeconds', eta_s, 'driverDistanceMeters', round(eta_s * 8.0)::int),
       accepted_at
FROM s6 WHERE outcome <> 'UNMATCHED'
UNION ALL
SELECT id, 'DRIVER_ARRIVED', '{}'::jsonb, arrived_at FROM s6 WHERE outcome = 'COMPLETED'
UNION ALL
SELECT id, 'DELAY_DETECTED', jsonb_build_object('phase', 'pickup', 'minutesLate', 5),
       accepted_at + make_interval(secs => eta_s + 300)
FROM s6 WHERE outcome = 'COMPLETED' AND wait_s - eta_s >= 300
UNION ALL
SELECT id, 'TRIP_STARTED', '{}'::jsonb, started_at FROM s6 WHERE outcome = 'COMPLETED'
UNION ALL
SELECT id, 'DELAY_DETECTED', jsonb_build_object('phase', 'trip', 'minutesLate', 5),
       started_at + make_interval(secs => est_dur + 300)
FROM s6 WHERE outcome = 'COMPLETED' AND ride_s - est_dur >= 300
UNION ALL
SELECT id, 'TRIP_COMPLETED', jsonb_build_object('actualDistanceMeters', act_dist), completed_at
FROM s6 WHERE outcome = 'COMPLETED'
UNION ALL
SELECT id, 'TRIP_CANCELLED',
       jsonb_build_object('by', CASE WHEN cancelled_by_rider THEN 'RIDER' ELSE 'DRIVER' END,
                          'reason', CASE WHEN cancelled_by_rider
                                         THEN (ARRAY['Changed my mind','Driver is too far away','Booked by mistake'])[1 + floor(r14 * 3)::int]
                                         ELSE 'Rider not at pickup' END),
       cancelled_late_at
FROM s6 WHERE outcome = 'CANCELLED_LATE'
UNION ALL
SELECT id, 'NO_DRIVERS_AVAILABLE', '{}'::jsonb, unmatched_at FROM s6 WHERE outcome = 'UNMATCHED';

-- ---------- 5. insights for completed trips (template writer, so no Claude call is needed) ----------
INSERT INTO trip_insights (trip_id, summary, suggestions, model, flags, metrics, created_at)
SELECT id,
       CASE WHEN cardinality(flag_list) = 0
            THEN format('A smooth %s km ride: your driver arrived in %s min and the trip took %s min, right on estimate.',
                        round(est_dist / 1000.0, 1), round(wait_s / 60.0, 1), round(ride_s / 60.0, 1))
            ELSE format('Your %s km ride took %s min from request to drop-off. The driver took %s min to arrive and the ride itself %s min (about %s min estimated).',
                        round(est_dist / 1000.0, 1), round((match_s + wait_s + boarding_s + ride_s) / 60.0, 1),
                        round(wait_s / 60.0, 1), round(ride_s / 60.0, 1), round(est_dur / 60.0, 1))
       END,
       CASE
         WHEN 'LATE_PICKUP' = ANY (flag_list) THEN jsonb_build_array(jsonb_build_object(
              'title', 'Request a little earlier at this hour',
              'detail', format('The driver arrived %s min later than estimated.', round((wait_s - eta_s) / 60.0, 1))))
         WHEN 'SLOW_RIDE' = ANY (flag_list) THEN jsonb_build_array(jsonb_build_object(
              'title', 'Allow extra travel time at this hour',
              'detail', format('The ride took %s min instead of about %s min.', round(ride_s / 60.0, 1), round(est_dur / 60.0, 1))))
         WHEN 'ROUTE_DEVIATION' = ANY (flag_list) THEN jsonb_build_array(jsonb_build_object(
              'title', 'Check the route with your driver',
              'detail', format('The trip covered %s km versus %s km planned.', round(act_dist / 1000.0, 1), round(est_dist / 1000.0, 1))))
         ELSE '[]'::jsonb
       END,
       'template',
       to_jsonb(CASE WHEN cardinality(flag_list) = 0 THEN ARRAY['SMOOTH_TRIP'] ELSE flag_list END),
       jsonb_build_object(
           'tripId', id, 'hourOfDay', hour,
           'minutesToFindDriver', round(match_s / 60.0, 1),
           'pickupEtaMinutes', round(eta_s / 60.0, 1),
           'pickupWaitMinutes', round(wait_s / 60.0, 1),
           'pickupDelayMinutes', round((wait_s - eta_s) / 60.0, 1),
           'boardingMinutes', round(boarding_s / 60.0, 1),
           'estimatedRideMinutes', round(est_dur / 60.0, 1),
           'actualRideMinutes', round(ride_s / 60.0, 1),
           'estimatedDistanceKm', round(est_dist / 1000.0, 2),
           'actualDistanceKm', round(act_dist / 1000.0, 2),
           'detourPercent', round((act_dist - est_dist) * 100.0 / est_dist, 1),
           'fareDollars', round(fare / 100.0, 2)),
       completed_at + interval '5 seconds'
FROM s6 WHERE outcome = 'COMPLETED';

-- ---------- 6. quick report ----------
SELECT status, count(*) AS trips,
       round(avg(fare_cents) / 100.0, 2) AS avg_fare_usd,
       min(requested_at)::date AS first_day, max(requested_at)::date AS last_day
FROM trips t JOIN users u ON u.id = t.rider_id
WHERE u.email LIKE '%@seed.rideai.test'
GROUP BY status ORDER BY status;

COMMIT;
