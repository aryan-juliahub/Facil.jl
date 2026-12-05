#!/usr/bin/env python3
"""HTTP/2 throughput: Facil against Node's http2 module, with the load client
in h2bench.c (nghttp2, cleartext, prior knowledge).

usage: run.py [--runs 3] [--seconds 8] [--julia julia] [--out results.json]

Builds h2bench against the nghttp2 Julia ships, starts each server in turn on
port 3710 and runs every shape `--runs` times, waiting for an idle machine
(90% idle CPU) before each run. Prints a table of medians."""
import argparse, json, os, re, statistics, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
PORT = 3710
SHAPES = [  # name, path, connections, streams per connection
    ("tiny reply, 100 connections x 1 stream", "/tiny", 100, 1),
    ("tiny reply, 1 connection x 100 streams", "/tiny", 1, 100),
    ("tiny reply, 8 connections x 100 streams", "/tiny", 8, 100),
    ("100 KB reply, 100 connections x 1 stream", "/100k", 100, 1),
    ("100 KB reply, 1 connection x 100 streams", "/100k", 1, 100),
]

def idle_pct():
    if sys.platform == "darwin":
        out = subprocess.run(["top", "-l", "2", "-n", "0", "-s", "1"], capture_output=True, text=True).stdout
        m = re.findall(r"([\d.]+)% idle", out)
        return float(m[-1]) if m else 0.0
    out = subprocess.run(["vmstat", "1", "2"], capture_output=True, text=True).stdout.strip().splitlines()
    return float(out[-1].split()[14])

def wait_idle(minimum=90.0, limit=120.0):
    t0 = time.time()
    while True:
        i = idle_pct()
        if i >= minimum or time.time() - t0 > limit:
            return i
        time.sleep(2)

def start(cmd, env=None):
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, env=env)
    line = p.stdout.readline()
    if "ready" not in line:
        p.kill()
        raise SystemExit("server did not start: %r" % (cmd,))
    return p

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--seconds", type=float, default=8)
    ap.add_argument("--julia", default="julia")
    ap.add_argument("--out", default=os.path.join(HERE, "results.json"))
    ap.add_argument("--work", default=os.path.join(HERE, "build"))
    a = ap.parse_args()
    os.makedirs(a.work, exist_ok=True)
    jlib = subprocess.run([a.julia, "--startup-file=no", "-e", 'print(joinpath(Sys.BINDIR, "..", "lib", "julia"))'],
                          capture_output=True, text=True, check=True).stdout
    lib = next(os.path.join(jlib, f) for f in ("libnghttp2.14.dylib", "libnghttp2.so.14") if os.path.exists(os.path.join(jlib, f)))
    bench = os.path.join(a.work, "h2bench")
    subprocess.run(["cc", "-O2", "-I" + os.path.join(ROOT, "deps", "shim"), os.path.join(HERE, "h2bench.c"), "-o", bench,
                    lib, "-Wl,-rpath," + jlib, "-lpthread"], check=True)
    jl = [a.julia, "--startup-file=no", "--project=" + ROOT]
    servers = [
        ("Node http2 (stream API)", ["node", os.path.join(HERE, "server.mjs"), str(PORT)]),
        ("Node http2 (compat API)", ["node", os.path.join(HERE, "server_compat.mjs"), str(PORT)]),
        ("Facil, inline handlers", jl + ["-t", "1", os.path.join(HERE, "server.jl"), str(PORT), "true"]),
        ("Facil, task handlers (-t 4)", jl + ["-t", "4", os.path.join(HERE, "server.jl"), str(PORT), "false"]),
    ]
    results = {}
    for name, cmd in servers:
        p = start(cmd)
        try:
            subprocess.run([bench, "127.0.0.1", str(PORT), "/tiny", "8", "10", "2"], capture_output=True)  # warm-up
            for shape, path, conns, streams in SHAPES:
                runs = []
                for _ in range(a.runs):
                    idle = wait_idle()
                    out = subprocess.run([bench, "127.0.0.1", str(PORT), path, str(conns), str(streams), str(a.seconds)],
                                         capture_output=True, text=True).stdout
                    r = json.loads(out)
                    r["idle_before"] = idle
                    runs.append(r)
                    print("  %-28s %-42s %9.0f req/s  p99 %.2f ms  errors %d  idle %.0f%%" %
                          (name, shape, r["rps"], r["p99_ms"], r["errors"], idle), flush=True)
                results.setdefault(shape, {})[name] = runs
        finally:
            p.terminate()
            p.wait()
            time.sleep(1)
    json.dump(results, open(a.out, "w"), indent=1)
    names = [n for n, _ in servers]
    print("\n| Shape | " + " | ".join(names) + " | Facil inline / best Node |")
    print("|:--|" + "--:|" * (len(names) + 1))
    for shape, _, _, _ in SHAPES:
        med = {n: statistics.median(r["rps"] for r in results[shape][n]) for n in names}
        best_node = max(med[names[0]], med[names[1]])
        print("| %s | %s | %.2fx |" % (shape, " | ".join("%.0f" % med[n] for n in names), med[names[2]] / best_node))

if __name__ == "__main__":
    main()
