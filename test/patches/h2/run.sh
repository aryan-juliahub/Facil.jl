#!/usr/bin/env bash
# usage: run.sh <build_dir> <work_dir>   HTTP/2 (patches 34 and 36, deps/shim/fjl_h2.c).
# Builds the shim and a C fixture against the patched objects, with
# AddressSanitizer unless H2_ASAN=0, then runs h2spec (when `h2spec` is on
# PATH or H2SPEC names it), curl, Node and raw-frame checks, WebSockets on
# streams, and H2_LOAD_SECS (15) s of mixed load with cancellations, beside
# WebSockets that echo, are reset or are left open. Ports 3745-3746.
T=$(cd "$(dirname "$0")/.." && pwd); . "$T/common.sh"
B=$1; W=$2; mkdir -p "$W"; P=3745; PT=3746
ROOT=$(cd "$T/../.." && pwd); SHIM=$ROOT/deps/shim
SECS=${H2_LOAD_SECS:-15}
INC=(); while IFS= read -r l; do INC+=("$l"); done < "$B/includes.txt"
NGHTTP2=$(ls "$JLIB"/libnghttp2.14.dylib "$JLIB"/libnghttp2.so.14 2>/dev/null | head -1)
SAN=(-fsanitize=address -fno-omit-frame-pointer); [ "${H2_ASAN:-1}" = 0 ] && SAN=()
clang -O1 -g -std=gnu11 -w ${SAN[@]+"${SAN[@]}"} -DHAVE_OPENSSL -DFIO_TLS_FOUND "${INC[@]}" -I"$SHIM" -I"$OPENSSL/include" \
  "$T/h2/server.c" "$SHIM"/*.c "$B"/obj/*.o -o "$W/server" "$NGHTTP2" "${FIO_EXE_LDFLAGS[@]}" 2>"$W/build.log" ||
  { result "h2: build" 1 "$(tail -3 "$W/build.log" | tr '\n' ' ')"; exit 0; }
result "h2: build" 0
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$W/key.pem" -out "$W/cert.pem" -days 2 -subj /CN=localhost 2>/dev/null
trap 'srv_stop' EXIT
export ASAN_OPTIONS=detect_leaks=0:abort_on_error=0:halt_on_error=1
srv_start "$W/srv.log" $P "http://127.0.0.1:$P/tiny" "$W/server" $P "${H2_THREADS:-1}" $PT "$W/cert.pem" "$W/key.pem" ||
  { result "h2: start" 1; exit 0; }
url=http://127.0.0.1:$P

[ "$(curl -s --max-time 5 --http2-prior-knowledge -w ' %{http_version}' $url/tiny)" = "hello 2" ]; result "h2: curl, prior knowledge" $?
[ "$(curl -s --max-time 5 --http2 -w ' %{http_version}' $url/tiny)" = "hello 2" ]; result "h2: curl, Upgrade: h2c" $?
[ "$(curl -s --max-time 5 --http1.1 -w ' %{http_version}' $url/tiny)" = "hello 1.1" ]; result "h2: curl, HTTP/1.1 on the same port" $?
[ "$(curl -sk --max-time 5 --http2 -w ' %{http_version}' https://127.0.0.1:$PT/tiny)" = "hello 2" ]; result "h2: curl, ALPN h2" $?
[ "$(curl -sk --max-time 5 --http1.1 -w ' %{http_version}' https://127.0.0.1:$PT/tiny)" = "hello 1.1" ]; result "h2: curl, ALPN http/1.1" $?
head -c 3000000 /dev/urandom > "$W/up.bin"
curl -s --max-time 20 --http2-prior-knowledge --data-binary @"$W/up.bin" $url/echo | cmp -s - "$W/up.bin"; result "h2: curl, 3 MB upload echoed" $?
[ "$(curl -s --max-time 20 --http2 --data-binary @"$W/up.bin" -o /dev/null -w '%{http_version}' $url/echo)" = "1.1" ]
result "h2: an upgrade request with a body stays on HTTP/1.1" $?

node "$T/h2/checks.mjs" $P $PT 2>"$W/checks.err" | tee "$W/checks.txt" | grep -E '^(PASS|FAIL)  '
[ -s "$W/checks.txt" ] || result "h2: node checks" 1 "$(tail -2 "$W/checks.err")"
python3 -I "$T/h2/abuse.py" $P 2>"$W/abuse.err" | tee "$W/abuse.txt" | grep -E '^(PASS|FAIL)  '
[ -s "$W/abuse.txt" ] || result "h2: raw-frame checks" 1 "$(tail -2 "$W/abuse.err")"
node "$T/h2/wschecks.mjs" $P $PT 2>"$W/wschecks.err" | tee "$W/wschecks.txt" | grep -E '^(PASS|FAIL)  '
[ -s "$W/wschecks.txt" ] || result "h2 ws: node checks" 1 "$(tail -2 "$W/wschecks.err")"

# h2spec: on a port shared with HTTP/1.1 an invalid preface is answered as
# HTTP/1.1 (3.5/2), and nghttp2 ends the connection, not the stream, for a
# stream window that overflows (6.9.1/3).
H2SPEC=${H2SPEC:-$(command -v h2spec || true)}
spec() { # <label> <allowed failures regex> <h2spec args...>
  local label=$1 allowed=$2; shift 2
  "$H2SPEC" "$@" -o 3 > "$W/h2spec.$label.txt" 2>&1
  local sum; sum=$(grep -aE '^[0-9]+ tests, ' "$W/h2spec.$label.txt" | tail -1)
  local extra; extra=$(grep -a -A100000 '^Failures:' "$W/h2spec.$label.txt" | grep -a '×' | grep -avE "$allowed" | wc -l | tr -d ' ')
  [ -n "$sum" ] && [ "$extra" = 0 ]; result "h2: h2spec $label" $? "$sum"
}
if [ -n "$H2SPEC" ]; then
  spec cleartext 'invalid connection preface|above 2\^31-1 on a stream' -p $P -h 127.0.0.1
  spec tls 'above 2\^31-1 on a stream' -p $PT -h 127.0.0.1 -t -k
else
  echo "note: h2spec not found (set H2SPEC); its cases were not run"
fi

node "$T/h2/wschecks.mjs" $P 0 "$SECS" > "$W/wsload.json" 2>"$W/wsload.err" &
WSLOAD=$!
node "$T/h2/load.mjs" $P "$SECS" > "$W/load.json" 2>"$W/load.err"
read -r l < "$W/load.json"
python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if d["bad"] == 0 and d["done"] > 100 and d["cancelled"] > 100 else 1)' "${l:-null}"
result "h2: ${SECS} s of requests, uploads and cancellations" $? "${l:-no output: $(tail -2 "$W/load.err")}"
wait $WSLOAD
read -r l < "$W/wsload.json"
python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if d["bad"] == 0 and d["echoed"] > 20 and d["open"] == 0 else 1)' "${l:-null}"
result "h2 ws: sockets echoing, reset and abandoned during that load" $? "${l:-no output: $(tail -2 "$W/wsload.err")}"
sleep 2
st=$(curl -s --max-time 5 --http2-prior-knowledge $url/stats); set -- $st
[ -n "$st" ] && [ "$1" = "$2" ] && [ "$3" = 0 ] && [ "$4" = 0 ] && [ "${14}" = 0 ]
result "h2: every body released, no thread, upload or WebSocket left" $? "sent/freed/threads/bodies ${1:-?} ${2:-?} ${3:-?} ${4:-?}; streams ${7:-?}, requests ${8:-?}, resets ${9:-?}, WebSockets ${13:-?}"
srv_alive; ok=$?
srv_stop
grep -qiE 'AddressSanitizer|assert|fatal|segmentation' "$W/srv.log"; [ $? -ne 0 ] && [ $ok = 0 ]
result "h2: no crash, assertion or sanitizer report" $? "$(grep -m1 -iE 'AddressSanitizer|assert|fatal' "$W/srv.log")"

# the same load with four reactor threads
srv_start "$W/srv4.log" $P "http://127.0.0.1:$P/tiny" "$W/server" $P 4 || { result "h2 4 threads: start" 1; exit 0; }
node "$T/h2/wschecks.mjs" $P 0 "$SECS" > "$W/wsload4.json" 2>"$W/wsload4.err" &
WSLOAD=$!
node "$T/h2/load.mjs" $P "$SECS" > "$W/load4.json" 2>"$W/load4.err"
read -r l < "$W/load4.json"
python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if d["bad"] == 0 and d["done"] > 100 and d["cancelled"] > 100 else 1)' "${l:-null}"
result "h2 4 threads: ${SECS} s of requests, uploads and cancellations" $? "${l:-no output: $(tail -2 "$W/load4.err")}"
wait $WSLOAD
read -r l < "$W/wsload4.json"
python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if d["bad"] == 0 and d["echoed"] > 20 and d["open"] == 0 else 1)' "${l:-null}"
result "h2 ws 4 threads: sockets echoing, reset and abandoned during that load" $? "${l:-no output: $(tail -2 "$W/wsload4.err")}"
sleep 2
st=$(curl -s --max-time 5 --http2-prior-knowledge $url/stats); set -- $st
[ -n "$st" ] && [ "$1" = "$2" ] && [ "$3" = 0 ] && [ "$4" = 0 ] && [ "${14}" = 0 ]
result "h2 4 threads: every body released, no thread, upload or WebSocket left" $? "sent/freed/threads/bodies ${1:-?} ${2:-?} ${3:-?} ${4:-?}; WebSockets ${13:-?}"
srv_alive; ok=$?
srv_stop
grep -qiE 'AddressSanitizer|assert|fatal|segmentation' "$W/srv4.log"; [ $? -ne 0 ] && [ $ok = 0 ]
result "h2 4 threads: no crash, assertion or sanitizer report" $? "$(grep -m1 -iE 'AddressSanitizer|assert|fatal' "$W/srv4.log")"
