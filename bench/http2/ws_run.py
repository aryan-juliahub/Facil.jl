#!/usr/bin/env python3
"""WebSocket echo throughput over an HTTP/1.1 upgrade and over HTTP/2 streams
(RFC 8441), against one Facil server, with the load client in wsbench.c.

usage: ws_run.py [--runs 3] [--seconds 6] [--julia julia] [--project dir] [--port 3770] [--out ws_results.json]

Every WebSocket sends a binary message, waits for its echo and sends the
next. Waits for an idle machine (90% idle CPU) before each run and prints a
table of medians."""
import argparse, json, os, statistics, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
from run import wait_idle, start

SIZES = [("64 B", 64), ("16 KB", 16384), ("256 KB", 262144)]
SHAPES = [  # name, mode, connections, sockets per connection (h1: client threads)
    ("HTTP/1.1, 10 connections", "h1", 10, 3),
    ("HTTP/2, 1 connection x 10 streams", "h2", 1, 10),
    ("HTTP/2, 10 connections x 1 stream", "h2", 10, 1),
    ("HTTP/1.1, 100 connections", "h1", 100, 3),
    ("HTTP/2, 1 connection x 100 streams", "h2", 1, 100),
    ("HTTP/2, 10 connections x 10 streams", "h2", 10, 10),
]

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--seconds", type=float, default=6)
    ap.add_argument("--julia", default="julia")
    ap.add_argument("--port", type=int, default=3770)
    ap.add_argument("--out", default=os.path.join(HERE, "ws_results.json"))
    ap.add_argument("--work", default=os.path.join(HERE, "build"))
    ap.add_argument("--project", default=ROOT, help="Julia project that has Facil (default: this checkout)")
    a = ap.parse_args()
    os.makedirs(a.work, exist_ok=True)
    jlib = subprocess.run([a.julia, "--startup-file=no", "-e", 'print(joinpath(Sys.BINDIR, "..", "lib", "julia"))'],
                          capture_output=True, text=True, check=True).stdout
    lib = next(os.path.join(jlib, f) for f in ("libnghttp2.14.dylib", "libnghttp2.so.14") if os.path.exists(os.path.join(jlib, f)))
    bench = os.path.join(a.work, "wsbench")
    subprocess.run(["cc", "-O2", "-I" + os.path.join(ROOT, "deps", "shim"), os.path.join(HERE, "wsbench.c"), "-o", bench,
                    lib, "-Wl,-rpath," + jlib, "-lpthread"], check=True)
    p = start([a.julia, "--startup-file=no", "--project=" + a.project, "-t", "1", os.path.join(HERE, "ws_server.jl"), str(a.port), "false"])
    results = {}
    try:
        for mode in ("h1", "h2"):
            subprocess.run([bench, mode, "127.0.0.1", str(a.port), "/", "4", "4", "64", "2"], capture_output=True)  # warm-up
        for size_name, size in SIZES:
            for shape, mode, conns, per in SHAPES:
                runs = []
                for _ in range(a.runs):
                    idle = wait_idle()
                    out = subprocess.run([bench, mode, "127.0.0.1", str(a.port), "/", str(conns), str(per), str(size), str(a.seconds)],
                                         capture_output=True, text=True).stdout
                    r = json.loads(out)
                    r["idle_before"] = idle
                    runs.append(r)
                    print("  %-7s %-38s %10.0f msgs/s  %8.1f MiB/s  p99 %.2f ms  errors %d  idle %.0f%%" %
                          (size_name, shape, r["msgs_s"], r["mib_s"], r["p99_ms"], r["errors"] + r["failed_connections"], idle), flush=True)
                results["%s | %s" % (size_name, shape)] = runs
    finally:
        p.kill()
    json.dump(results, open(a.out, "w"), indent=1)
    print("\n| Message | Shape | msgs/s, median (min-max) | MiB/s | p99 ms | errors |")
    print("|:--|:--|--:|--:|--:|--:|")
    for key, runs in results.items():
        size_name, shape = key.split(" | ")
        v = sorted(r["msgs_s"] for r in runs)
        med = statistics.median(v)
        print("| %s | %s | %s (%s-%s) | %.1f | %.2f | %d |" % (
            size_name, shape, format(int(med), ","), format(int(v[0]), ","), format(int(v[-1]), ","),
            statistics.median(r["mib_s"] for r in runs), statistics.median(r["p99_ms"] for r in runs),
            sum(r["errors"] + r["failed_connections"] for r in runs)))

if __name__ == "__main__":
    main()
