#!/usr/bin/env bash
# Load ~1M real NYC taxi trips into the local Postgres (docker compose).
#   1. python seed/build_nyc_bulk_input.py <parquet> <shp> bulk_input.csv     (see that file for downloads)
#   2. seed/load-bulk.sh bulk_input.csv
set -euo pipefail
CSV="${1:?usage: seed/load-bulk.sh bulk_input.csv}"
cd "$(dirname "$0")/.."
PSQL=(docker compose exec -T postgres psql -U rideai -d rideai -v ON_ERROR_STOP=1 -q)

"${PSQL[@]}" -c "DROP TABLE IF EXISTS bulk_nyc_input; CREATE UNLOGGED TABLE bulk_nyc_input (
    seq bigint, pickup_local timestamp, plat double precision, plng double precision,
    dlat double precision, dlng double precision, est_dist int, est_dur int)"
"${PSQL[@]}" -c "COPY bulk_nyc_input FROM STDIN WITH (FORMAT csv)" < "$CSV"
"${PSQL[@]}" -f - < seed/bulk-nyc-trips.sql
"${PSQL[@]}" -c "DROP TABLE bulk_nyc_input"
