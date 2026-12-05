#!/usr/bin/env bash
# Multipart throughput, Facil against busboy, on an idle machine.
#   bench/multipart/run.sh parse [MiB ...]   the parsers alone, fed from memory
#   bench/multipart/run.sh upload            real uploads with curl: 1 MiB x 200 and 100 MiB x 5
# Ports: PORT_FACIL (3801) and PORT_NODE (3802).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
project="${JULIA_PROJECT_DIR:-$root}"
mode="${1:-parse}"
[ $# -gt 0 ] && shift
[ -d "$here/node_modules/busboy" ] || (cd "$here" && npm install --no-audit --no-fund --silent)

idle() { top -l 2 -n 0 2>/dev/null | awk '/CPU usage/ {v=$7} END {sub("%","",v); print int(v)}'; }
check_idle() {
  [ "$(uname)" = Darwin ] || return 0
  local i; i="$(idle)"
  [ "$i" -ge "${IDLE_MIN:-90}" ] || echo "NOISY: the machine is ${i}% idle" >&2
}

if [ "$mode" = parse ]; then
  check_idle
  julia --project="$project" "$here/parse.jl" "$@"
  check_idle
  node "$here/parse.js" "$@"
  exit 0
fi

pf="${PORT_FACIL:-3801}"; pn="${PORT_NODE:-3802}"
tmp="$(mktemp -d)"
pids=()
cleanup() { for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done; rm -rf "$tmp"; }
trap cleanup EXIT
head -c $((1024 * 1024)) /dev/urandom > "$tmp/1.bin"
head -c $((100 * 1024 * 1024)) /dev/urandom > "$tmp/100.bin"
julia -t 4 --project="$project" "$here/upload.jl" "$pf" & pids+=($!)
node "$here/upload.js" "$pn" & pids+=($!)
for port in "$pf" "$pn"; do
  for ((i = 0; ; i++)); do
    curl -s -o /dev/null "http://127.0.0.1:$port/" 2>/dev/null && break
    [ "$i" -lt 300 ] || { echo "no server on port $port" >&2; exit 1; }
    sleep 0.2
  done
done

# MiB/s over `count` uploads of one file on one connection.
rate() {
  local port="$1" file="$2" count="$3" urls=() i
  for ((i = 0; i < count; i++)); do urls+=(-F "file=@$file" "http://127.0.0.1:$port/" -o /dev/null --next); done
  unset 'urls[${#urls[@]}-1]'
  local t0 t1 size
  size=$(wc -c < "$file")
  t0=$(perl -MTime::HiRes=time -e 'printf "%.6f", time')
  curl -s -H 'Expect:' "${urls[@]}"
  t1=$(perl -MTime::HiRes=time -e 'printf "%.6f", time')
  awk -v n="$count" -v s="$size" -v a="$t0" -v b="$t1" 'BEGIN { printf "%d", n * s / 1048576 / (b - a) }'
}

printf '%-28s%10s%10s%10s\n' case run1 run2 run3
for spec in "1 200" "100 5"; do
  set -- $spec
  for side in facil node; do
    port=$pf; [ "$side" = node ] && port=$pn
    [ "$(curl -s -H 'Expect:' -F "file=@$tmp/$1.bin" "http://127.0.0.1:$port/")" = "$(wc -c < "$tmp/$1.bin" | tr -d ' ')" ] || { echo "$side lost bytes" >&2; exit 1; }
    rate "$port" "$tmp/$1.bin" "$2" > /dev/null
    out=()
    for run in 1 2 3; do check_idle; out+=("$(rate "$port" "$tmp/$1.bin" "$2")"); done
    printf '%-28s%10s%10s%10s\n' "$side upload $1 MiB x $2" "${out[@]}"
  done
done
