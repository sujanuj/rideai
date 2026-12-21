#!/usr/bin/env python3
"""Sample N real NYC TLC yellow-taxi trips into a CSV for seed/bulk-nyc-trips.sql.

    .venv/bin/python seed/build_nyc_bulk_input.py yellow_tripdata_2024-01.parquet taxi_zones/taxi_zones.shp out.csv [N]

Real: pickup time, zones, distance, duration. Derived: coordinates = a point inside the zone (its
representative point) plus ~300 m of random jitter, because TLC publishes zones, not GPS.
"""
import sys
import duckdb, shapefile
from pyproj import Transformer
from shapely.geometry import shape
from shapely.ops import transform

parquet, shp, out = sys.argv[1], sys.argv[2], sys.argv[3]
n = int(sys.argv[4]) if len(sys.argv) > 4 else 1_000_000

to_wgs84 = Transformer.from_crs("EPSG:2263", "EPSG:4326", always_xy=True).transform
reader = shapefile.Reader(shp)
zones = []
for rec, geom in zip(reader.records(), reader.shapes()):
    p = transform(to_wgs84, shape(geom.__geo_interface__)).representative_point()
    zones.append((int(rec["LocationID"]), p.y, p.x))

con = duckdb.connect()
con.execute("CREATE TABLE zones (id INT, lat DOUBLE, lng DOUBLE)")
con.executemany("INSERT INTO zones VALUES (?, ?, ?)", zones)
con.execute("SELECT setseed(0.42)")
# Box-Muller gaussian jitter, sigma ~300 m (0.0027 deg lat, 0.0036 deg lng at NYC's latitude)
def g(col):  # one fresh gaussian per call
    return "(sqrt(-2 * ln(1 - random())) * cos(2 * pi() * random()))"
con.execute(f"""
    COPY (
        SELECT row_number() OVER () AS seq,
               strftime(t.tpep_pickup_datetime, '%Y-%m-%d %H:%M:%S') AS pickup_local,
               round(pz.lat + 0.0027 * {g(1)}, 6) AS plat, round(pz.lng + 0.0036 * {g(2)}, 6) AS plng,
               round(dz.lat + 0.0027 * {g(3)}, 6) AS dlat, round(dz.lng + 0.0036 * {g(4)}, 6) AS dlng,
               round(t.trip_distance * 1609.344)::INT AS est_dist,
               date_diff('second', t.tpep_pickup_datetime, t.tpep_dropoff_datetime) AS est_dur
        FROM read_parquet(?) t
        JOIN zones pz ON pz.id = t.PULocationID
        JOIN zones dz ON dz.id = t.DOLocationID
        WHERE t.tpep_pickup_datetime >= '2024-01-02' AND t.tpep_pickup_datetime < '2024-02-01'
          AND t.trip_distance BETWEEN 0.6 AND 15 AND t.fare_amount > 0
          AND date_diff('second', t.tpep_pickup_datetime, t.tpep_dropoff_datetime) BETWEEN 180 AND 3600
          AND t.trip_distance / (date_diff('second', t.tpep_pickup_datetime, t.tpep_dropoff_datetime) / 3600.0) BETWEEN 3 AND 45
          AND t.PULocationID NOT IN (1, 264, 265) AND t.DOLocationID NOT IN (1, 264, 265) AND t.PULocationID <> t.DOLocationID
        ORDER BY random() LIMIT {n}
    ) TO '{out}' (FORMAT csv, HEADER false)
""", [parquet])
print(f"wrote {out}")
