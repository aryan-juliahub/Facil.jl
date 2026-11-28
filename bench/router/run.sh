#!/usr/bin/env bash
# [RUNS=3] [PORT=4210] [DUR=5] [CASES="bare:/tiny router:/tiny ..."] bench/router/run.sh
# Tiny-reply requests per second, bare handler against a 20-route Router
# (static route /tiny and parameter route /api/items/42), alternating runs.
# One Julia thread, inline handlers, lat client with 2 processes x 50 connections.
set -u
cd "$(dirname "$0")/../.."
RUNS=${RUNS:-3}; PORT=${PORT:-4210}; DUR=${DUR:-5}
LAT=bench/scoreboard/bin/lat
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
measure() {  # name path
  local name=$1 path=$2 out=() pid
  JULIA_NUM_GC_THREADS=4 julia -t 1 --startup-file=no --project=. bench/router/server.jl "$name" "$PORT" > /dev/null 2>&1 &
  pid=$!
  for _ in $(seq 120); do curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$PORT$path" && break; sleep 0.5; done
  [ "$(lsof -nP -t -iTCP:$PORT -sTCP:LISTEN | head -1)" = "$pid" ] || { echo "!! port $PORT not owned by $pid"; kill $pid; exit 1; }
  $LAT -P "$PORT" -u "$path" -d 2 -w 0 -c 50 > /dev/null
  $LAT -P "$PORT" -u "$path" -d "$DUR" -w 1 -c 50 > "$TMP/1" & a=$!
  $LAT -P "$PORT" -u "$path" -d "$DUR" -w 1 -c 50 > "$TMP/2" & b=$!
  wait $a $b
  python3 -c 'import json,sys; print(round(sum(json.load(open(f))["rps"] for f in sys.argv[1:])))' "$TMP/1" "$TMP/2"
  kill $pid; wait $pid 2>/dev/null
}
for run in $(seq "$RUNS"); do
  for case in ${CASES:-bare:/tiny router:/tiny bare:/api/items/42 router:/api/items/42}; do
    set -- ${case%%:*} ${case#*:}
    echo "run $run  $1 $2  $(measure "$1" "$2") req/s"
  done
done
