#!/usr/bin/env bash
# Query benchmarks over the 1M-trip bulk dataset (seed/load-bulk.sh). Uses pgbench inside the postgres container.
#   loadtest/db-bench/run.sh
# The user-id and trip-id ranges in the scripts match a fresh bulk load on an empty database; if yours differ,
# adjust the \set lines (riders = ids of bulk-rider-*, drivers = ids of bulk-driver-*).
# Reads the "latency average" and "tps" lines for the resume numbers.
set -euo pipefail
cd "$(dirname "$0")"
E() { docker compose exec -T postgres "$@"; }
E mkdir -p /tmp/bench
for f in *.sql; do E sh -c "cat > /tmp/bench/$f" < "$f"; done
for f in history_random_rider history_busiest_rider history_random_driver event_timeline \
         nearby_pickups_500m nearest_10_pickups trips_per_hour_7d status_breakdown; do
  case $f in history_*|event_timeline) clients=8;; *) clients=2;; esac
  echo "=== $f (clients=$clients, 15s)"
  E pgbench -U rideai -n -M prepared -c $clients -j 2 -T 15 -f /tmp/bench/$f.sql rideai \
    | grep -E "latency average|tps =|ERROR"
done
