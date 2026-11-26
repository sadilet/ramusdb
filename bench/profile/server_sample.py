#!/usr/bin/env python3
"""Profile a live server under an rbench UPDATE load with macOS `sample` (investigation tool).

  server_sample.py ramus-fast  <clients> <pipeline> [out_dir]
  server_sample.py redis       <clients> <pipeline> [out_dir]

Starts a fresh server on a private port, runs rbench (warm-up 4 s, measure 14 s), samples the
server process for 8 s in the middle of the measured window, records server CPU time and
thread count, writes <out_dir>/<server>-c<N>-p<P>.{json,sample.txt,summary.json}.
"""
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PORT = 7391


def cpu_seconds(pid):
    out = subprocess.run(["ps", "-o", "cputime=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    h = 0
    parts = out.split(":")
    secs = float(parts[-1]) + 60 * int(parts[-2]) + (3600 * int(parts[-3]) if len(parts) > 2 else 0)
    return secs + h


def threads(pid):
    out = subprocess.run(["ps", "-M", "-p", str(pid)], capture_output=True, text=True).stdout.strip().splitlines()
    return max(0, len(out) - 2)


def main():
    server, clients, pipeline = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    out = Path(sys.argv[4]) if len(sys.argv) > 4 else ROOT / "bench" / "profile" / "results"
    out.mkdir(parents=True, exist_ok=True)
    tag = f"{server}-c{clients}-p{pipeline}"
    if server == "ramus-fast":
        cmd = [str(ROOT / "bench/build/ramus-fast/bin/ramusdb-server"), "--port", str(PORT)]
    elif server == "redis":
        cmd = ["redis-server", str(ROOT / "bench/conf/redis.conf"), "--port", str(PORT)]
    else:
        sys.exit("server must be ramus-fast or redis")
    srv = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        time.sleep(1.5)
        warm, dur = 4, 14
        rb = subprocess.Popen(
            [str(ROOT / "bench/build/rbench"), "--port", str(PORT), "--workload", "update", "--clients", str(clients),
             "--pipeline", str(pipeline), "--warmup", str(warm), "--duration", str(dur), "--json", str(out / f"{tag}.json"),
             "--run-id", "prof"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        # The dataset load + verify happens before the warm-up; wait for the server CPU to be busy.
        time.sleep(1)
        start = time.time()
        cpu0 = None
        while rb.poll() is None and time.time() - start < 60:
            time.sleep(0.5)
            c = cpu_seconds(srv.pid)
            if cpu0 is None:
                cpu0 = c
            # Heuristic: the measured window begins ~warm seconds after load; use fixed waits below.
            if time.time() - start > 0:
                break
        # Wait for the load phase to finish: poll the server's CPU growth, then sleep through warm-up.
        time.sleep(4 + warm)
        cpu_a, t_a = cpu_seconds(srv.pid), time.time()
        subprocess.run(["sample", str(srv.pid), "8", "-file", str(out / f"{tag}.sample.txt")], capture_output=True)
        cpu_b, t_b = cpu_seconds(srv.pid), time.time()
        thr = threads(srv.pid)
        rb.wait(timeout=120)
        summary = {"tag": tag, "server_cpu_pct_during_sample": 100 * (cpu_b - cpu_a) / (t_b - t_a), "threads": thr}
        if server == "redis":
            cs = subprocess.run(["redis-cli", "-p", str(PORT), "info", "commandstats"], capture_output=True, text=True).stdout
            summary["commandstats"] = [ln for ln in cs.splitlines() if ln.startswith("cmdstat_set") or ln.startswith("cmdstat_get")]
        (out / f"{tag}.summary.json").write_text(json.dumps(summary, indent=1))
        print(json.dumps(summary))
    finally:
        os.killpg(srv.pid, signal.SIGTERM)
        srv.wait(timeout=10)


if __name__ == "__main__":
    main()
