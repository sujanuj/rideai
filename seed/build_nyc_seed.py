#!/usr/bin/env python3
"""Build seed/seed-nyc-trips.sql from real NYC TLC yellow-taxi trips.

    python3 -m venv .venv && .venv/bin/pip install duckdb pyshp pyproj shapely
    .venv/bin/python seed/build_nyc_seed.py yellow_tripdata_2024-01.parquet taxi_zones/taxi_zones.shp

Data (free, public): https://www.nyc.gov/site/tlc/about/tlc-trip-record-data.page
  trips : https://d37ci6vzurychx.cloudfront.net/trip-data/yellow_tripdata_2024-01.parquet
  zones : https://d37ci6vzurychx.cloudfront.net/misc/taxi_zones.zip

What is real: pickup time of day / weekday pattern, pickup and drop-off zone, trip distance, trip duration.
What is derived: TLC publishes zones, not GPS, so pickup/drop-off are random points inside those zones.
Fares are recomputed with RideAI's own fare formula. Drivers, matching, delays and cancellations are synthetic
(the TLC file has none of that) and reuse the logic of seed-trips.sql, which is the template for this file.
"""
import csv, io, random, sys
from pathlib import Path

import duckdb, shapefile
from pyproj import Transformer
from shapely.geometry import Point, shape
from shapely.ops import transform

N_TRIPS = 500
here = Path(__file__).parent
parquet, shp = sys.argv[1], sys.argv[2]

# 1. sample real trips (Jan 2..31 = 30 days; sane distance, duration and speed; two different known zones)
con = duckdb.connect()
con.execute("SELECT setseed(0.42)")
rows = con.execute(f"""
    SELECT tpep_pickup_datetime, PULocationID, DOLocationID, trip_distance,
           date_diff('second', tpep_pickup_datetime, tpep_dropoff_datetime) AS secs
    FROM read_parquet(?)
    WHERE tpep_pickup_datetime >= '2024-01-02' AND tpep_pickup_datetime < '2024-02-01'
      AND trip_distance BETWEEN 0.6 AND 15 AND fare_amount > 0
      AND date_diff('second', tpep_pickup_datetime, tpep_dropoff_datetime) BETWEEN 180 AND 3600
      AND trip_distance / (date_diff('second', tpep_pickup_datetime, tpep_dropoff_datetime) / 3600.0) BETWEEN 3 AND 45
      AND PULocationID NOT IN (1, 264, 265) AND DOLocationID NOT IN (1, 264, 265) AND PULocationID <> DOLocationID
    ORDER BY random() LIMIT {N_TRIPS}
""", [parquet]).fetchall()

# 2. zone polygons -> WGS84
to_wgs84 = Transformer.from_crs("EPSG:2263", "EPSG:4326", always_xy=True).transform
reader = shapefile.Reader(shp)
zones = {}
for rec, geom in zip(reader.records(), reader.shapes()):
    zones[int(rec["LocationID"])] = transform(to_wgs84, shape(geom.__geo_interface__))

rng = random.Random(42)
def point_in(zone_id):
    poly = zones[zone_id]
    minx, miny, maxx, maxy = poly.bounds
    while True:
        p = Point(rng.uniform(minx, maxx), rng.uniform(miny, maxy))
        if poly.contains(p):
            return p.y, p.x

buf = io.StringIO()
w = csv.writer(buf, lineterminator="\n")
for i, (pickup, pu, do, miles, secs) in enumerate(rows, 1):
    plat, plng = point_in(pu)
    dlat, dlng = point_in(do)
    w.writerow([i, pickup.strftime("%Y-%m-%d %H:%M:%S"), f"{plat:.6f}", f"{plng:.6f}", f"{dlat:.6f}", f"{dlng:.6f}",
                round(miles * 1609.344), int(secs)])

# 3. splice into the template: replace its synthetic "where/when" stages (s0..s3) with the real trips
template = (here / "seed-trips.sql").read_text()
start = template.index("-- Hour-of-day weights")
end = template.index("-- s4: outcome and timeline")
nyc_stage = f"""-- Real NYC TLC trips (Jan 2024, local New York time): pickup time, zone-sampled coordinates, distance, duration.
CREATE TEMP TABLE nyc_input (seq int, pickup_local timestamp, plat double precision, plng double precision,
                             dlat double precision, dlng double precision, est_dist int, est_dur int) ON COMMIT DROP;
COPY nyc_input FROM STDIN WITH (FORMAT csv);
{buf.getvalue()}\\.

-- Shift every trip by a whole number of weeks so it lands in the last 30 days and keeps its weekday.
-- s3: the same shape the template's s3 had, plus the fare from RideAI's FareCalculator (250 + 120/km + 30/min, min 600).
CREATE TEMP TABLE s3 ON COMMIT DROP AS
SELECT x.*,
       CASE WHEN x.req > now() - interval '2 hours' THEN x.req - interval '7 days' ELSE x.req END AS requested_at
FROM (
    SELECT seq AS n,
           nextval('trips_id_seq') AS id,
           1 + floor(40 * power(random(), 1.6))::int AS rider_n,
           1 + floor(15 * random())::int             AS driver_n,
           extract(hour FROM pickup_local)::int       AS hour,
           plat, plng, dlat, dlng, est_dist, est_dur,
           greatest(600, round(250 + 120 * est_dist / 1000.0 + 30 * est_dur / 60.0))::int AS fare,
           random() AS r1, random() AS r2, random() AS r3, random() AS r4, random() AS r5, random() AS r6,
           random() AS r7, random() AS r8, random() AS r9, random() AS r10, random() AS r11, random() AS r12,
           random() AS r13, random() AS r14, random() AS r15, random() AS r16, random() AS r17, random() AS r18,
           (pickup_local + 7 * ceil(((now() AT TIME ZONE 'America/New_York')::date - 1 - DATE '2024-01-31') / 7.0)::int
                           * interval '1 day') AT TIME ZONE 'America/New_York' AS req
    FROM nyc_input
) x;

"""
out = template[:start] + nyc_stage + template[end:]

header_end = out.index("\\set ON_ERROR_STOP")
header = """-- RideAI demo data from REAL NYC taxi trips: 40 riders, 15 drivers, 500 trips over the last 30 days.
-- Generated by seed/build_nyc_seed.py -- edit that script (or seed-trips.sql), not this file.
--
--   docker compose exec -T postgres psql -U rideai -d rideai -v ON_ERROR_STOP=1 < seed/seed-nyc-trips.sql
--
-- Real (NYC TLC yellow taxi, Jan 2024): pickup time of day and weekday, pickup/drop-off zone, distance, duration.
-- Derived: coordinates are random points inside those zones (TLC publishes zones, not GPS); fares use RideAI's formula.
-- Synthetic: drivers, matching, late pickups, cancellations, insights (the TLC file has none of these).
-- Shares the @seed.rideai.test accounts with seed-trips.sql, so running either one replaces the other's data.
-- All seed accounts use the password "seed-pass". The trips are in New York: pan the map there to see them.

"""
Path(here / "seed-nyc-trips.sql").write_text(header + out[header_end:])
print(f"wrote seed/seed-nyc-trips.sql with {len(rows)} trips")
