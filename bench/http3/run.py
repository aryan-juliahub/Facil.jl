#!/usr/bin/env python3
"""HTTP/3 against Facil's own HTTPS/1.1 and HTTP/2, with curl as the client.

usage: run.py --curl3 <curl with HTTP/3> [--curl <curl with HTTP/2>] [--runs 3]
              [--julia julia] [--baseline "<command that serves h3 on PORT>"]

There is no HTTP/3 load generator here, and curl is one thread, so for small
replies the client is the limit. Each cell therefore reports two numbers: the
rate curl saw and the CPU time the server spent per request or per megabyte
(getrusage, read from the server over HTTPS/1.1 before and after the run).
Waits for an idle machine (90% idle CPU) before each run. Port 3896."""
import argparse, json, os, re, statistics, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
PORT = 3896
BASE = "https://127.0.0.1:%d" % PORT
CERTS = os.path.join(ROOT, "test", "certs")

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

# name, path, requests, parallel streams, curl processes, megabytes per request, upload file size
SHAPES = [
    ("1 MiB down, one after another", "/1mb", 300, 1, 1, 1.0, 0),
    ("1 MiB down, 50 at once on one connection", "/1mb", 300, 50, 1, 1.0, 0),
    ("13-byte reply, 100 at once on one connection", "/", 5000, 100, 1, 0, 0),
    ("13-byte reply, 4 connections x 100 at once", "/", 5000, 100, 4, 0, 0),
    ("5 MB up, one after another", "/up", 40, 1, 1, 5.0, 5_000_000),
]

def curl_cfg(path, n, upload):
    f = tempfile.NamedTemporaryFile("w", suffix=".cfg", delete=False)
    if upload:
        f.write('data-binary = "@%s"\n' % upload)  # once: curl joins repeated data options
    for _ in range(n):
        f.write('url = "%s%s"\noutput = "/dev/null"\n' % (BASE, path))
    f.close()
    return f.name

def run_shape(curl, proto, shape, upfile):
    name, path, n, par, procs, mb, upsize = shape
    cfg = curl_cfg(path, n, upfile if upsize else None)
    cmd = [curl, "-sk", proto, "--max-time", "300", "-w", "%{http_code}\\n", "-K", cfg]
    if par > 1:
        cmd += ["--parallel", "--parallel-max", str(par)]
    cpu0 = server_cpu()
    t0 = time.time()
    ps = [subprocess.Popen(cmd, stdout=subprocess.PIPE, text=True) for _ in range(procs)]
    outs = [p.communicate()[0] for p in ps]
    wall = time.time() - t0
    cpu = server_cpu() - cpu0
    os.unlink(cfg)
    ok = sum(o.split().count("200") for o in outs)
    total = n * procs
    r = {"ok": ok, "total": total, "wall": wall, "server_cpu": cpu, "rps": ok / wall}
    if mb:
        r["mbps"] = ok * mb / wall
        r["cpu_ms_per_mb"] = cpu * 1000 / (total * mb)
    else:
        r["cpu_us_per_req"] = cpu * 1e6 / total
    return r

CPU_CURL = "curl"
def server_cpu():
    out = subprocess.run([CPU_CURL, "-sk", "--http1.1", "--max-time", "5", BASE + "/cpu"], capture_output=True, text=True).stdout
    try:
        return float(out)
    except ValueError:
        return float("nan")

def main():
    global CPU_CURL
    ap = argparse.ArgumentParser()
    ap.add_argument("--curl3", required=True)
    ap.add_argument("--curl", default="curl")
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--julia", default="julia")
    ap.add_argument("--project", default=ROOT)
    ap.add_argument("--out", default=os.path.join(HERE, "results.json"))
    ap.add_argument("--only", default="")
    a = ap.parse_args()
    CPU_CURL = a.curl
    up = tempfile.NamedTemporaryFile(suffix=".bin", delete=False)
    up.write(bytes(5_000_000)); up.close()
    jl = a.julia.split() + ["--startup-file=no", "--project=" + a.project]
    cert, key = os.path.join(CERTS, "rsa_cert.pem"), os.path.join(CERTS, "rsa_key.pem")
    servers = [("inline handlers (-t 1)", jl + ["-t", "1", os.path.join(HERE, "server.jl"), str(PORT), "true", cert, key]),
               ("task handlers (-t 4)", jl + ["-t", "4", os.path.join(HERE, "server.jl"), str(PORT), "false", cert, key])]
    protos = [("HTTP/3", a.curl3, "--http3-only"), ("HTTP/2", a.curl, "--http2"), ("HTTPS/1.1", a.curl, "--http1.1")]
    results = {}
    for sname, cmd in servers:
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        if "ready" not in p.stdout.readline():
            p.kill(); raise SystemExit("server did not start")
        try:
            for pname, curl, flag in protos:
                subprocess.run([curl, "-sk", flag, "--max-time", "20", "-o", "/dev/null", BASE + "/1mb"])  # warm-up
                for shape in SHAPES:
                    if a.only and a.only not in shape[0]:
                        continue
                    runs = []
                    for _ in range(a.runs):
                        idle = wait_idle()
                        r = run_shape(curl, flag, shape, up.name)
                        r["idle"] = idle
                        runs.append(r)
                    results["%s | %s | %s" % (sname, pname, shape[0])] = runs
                    key_ = "mbps" if shape[5] else "rps"
                    cpu_ = "cpu_ms_per_mb" if shape[5] else "cpu_us_per_req"
                    print("%-22s %-9s %-46s %s  median %8.0f %s  server CPU %7.2f %s  ok %s idle %s" % (
                        sname, pname, shape[0], "/".join("%.0f" % x[key_] for x in runs),
                        statistics.median(x[key_] for x in runs), "MB/s" if shape[5] else "req/s",
                        statistics.median(x[cpu_] for x in runs), "ms/MB" if shape[5] else "us/req",
                        "/".join("%d" % x["ok"] for x in runs), "/".join("%.0f" % x["idle"] for x in runs)), flush=True)
        finally:
            p.terminate(); p.wait()
            time.sleep(1)
    os.unlink(up.name)
    json.dump(results, open(a.out, "w"), indent=1)

if __name__ == "__main__":
    main()
