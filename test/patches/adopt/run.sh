#!/usr/bin/env bash
# usage: run.sh <build_dir> <work_dir>   fio_listen on an inherited listening socket (patch 38).
# One process binds port 3858 and two more adopt its socket. Each process is killed by its own pid.
T=$(cd "$(dirname "$0")/.." && pwd); . "$T/common.sh"
B=$1; W=$2; mkdir -p "$W"; P=3858
INC=(); while IFS= read -r l; do INC+=("$l"); done < "$B/includes.txt"
clang -O1 -g -std=gnu11 -w "${INC[@]}" "$T/adopt/adopt.c" "$B"/obj/*.o -o "$W/adopt" "${FIO_EXE_LDFLAGS[@]}" 2>"$W/build.log" ||
  { result "adopt: build" 1 "$(tail -3 "$W/build.log" | tr '\n' ' ')"; exit 0; }

"$W/adopt" bad > "$W/bad.txt" 2>"$W/bad.log"
[ -s "$W/bad.txt" ] || result "adopt: refused descriptors" 1 "$(tail -2 "$W/bad.log")"
while read -r ok rest; do [ "$ok" = ok ]; d=${rest#* (}; result "adopt: refuses ${rest%% (*}" $? "${d%)}"; done < "$W/bad.txt"

port_free $P || { result "adopt: port $P free" 1 "taken by pid $(port_owner $P)"; exit 0; }
"$W/adopt" open $P 2 > "$W/pids.txt" 2>"$W/open.log" &
OPENER=$!
trap 'kill -9 $OPENER $W1 $W2 2>/dev/null' EXIT
for i in $(seq 50); do [ "$(wc -l < "$W/pids.txt")" -ge 2 ] && break; sleep 0.1; done
W1=$(sed -n 1p "$W/pids.txt"); W2=$(sed -n 2p "$W/pids.txt")
[ -n "$W1" ] && [ -n "$W2" ]; result "adopt: two processes started on one socket" $? "pids $W1 $W2"
get() { curl -s --max-time 3 "http://127.0.0.1:$P/" || echo failed; }
for i in $(seq 50); do [ "$(get)" != failed ] && break; sleep 0.1; done

for i in $(seq 300); do get; echo; done > "$W/both.txt"
bad=$(grep -cv -e "^$W1\$" -e "^$W2\$" "$W/both.txt")
[ "$bad" = 0 ]; result "adopt: 300 connections, each answered by one of the two" $? "$(grep -c "^$W1\$" "$W/both.txt") + $(grep -c "^$W2\$" "$W/both.txt"), other $bad"

kill -9 "$W1"
for i in $(seq 200); do get; echo; done > "$W/one.txt"
[ "$(grep -c "^$W2\$" "$W/one.txt")" = 200 ]; result "adopt: one process killed, the other answers every connection" $? "$(grep -c "^$W2\$" "$W/one.txt") of 200"

kill "$W2"; for i in $(seq 50); do kill -0 "$W2" 2>/dev/null || break; sleep 0.1; done
! kill -0 "$W2" 2>/dev/null; result "adopt: a process that adopted the socket stops on SIGTERM" $?
curl -s --max-time 1 -o /dev/null "http://127.0.0.1:$P/"; rc=$?
[ "$rc" = 28 ]; result "adopt: the socket outlives the processes that served it (connection waits)" $? "curl exit $rc"
kill -9 "$OPENER"; wait "$OPENER" 2>/dev/null
for i in $(seq 30); do port_free $P && break; sleep 0.1; done
port_free $P; result "adopt: port released with the last holder" $?
