#!/usr/bin/env python3
"""Profile a live server under an rbench load with macOS `sample` (investigation tool).

  server_sample.py update <ramus|redis> <clients> [--out DIR]    SET of existing keys (UPDATE)
  server_sample.py set    <clients> [--out DIR]                  SET of new keys, tree grows 1M -> ~4M
  server_sample.py del    [keys] [--out DIR]                     DEL, 8 clients, default 6,000,000 keys
  (all: [--bin PATH]  the ramusdb-server to profile, default bench/build/ramus-fast/bin/ramusdb-server)

Each starts a fresh server on a private port, runs rbench (P=16),
samples the server process in the middle of the measured window, records the server's CPU use
during the sample, and writes <out>/<tag>.{json,sample.txt,summary.json}. Default <out>:
bench/profile/results/runs/<time>-sample-<kind>. Needs the `sample` tool of macOS.

  update  warm-up 4 s, measure 14 s, sample 8 s starting 8 s after the load phase
          (rbench loads and verifies the 100,000 key data set first)
  set     untimed preload of 1,000,000 keys (get-workload populate, run-id `pre`), then
          --workload set (run-id `ins`, warm-up 1 s, 12 s, 5,000,000 key budget); sample 4 s
          starting 2 s into the run
  del     one calibration run for the timing, then a second run sampled over the central part
          of its measured window

Analyse the sample files with sample_analyze.py.
"""
import argparse
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
RBENCH = ROOT / "bench" / "build" / "rbench"
DEFAULT_BIN = ROOT / "bench" / "build" / "ramus-fast" / "bin" / "ramusdb-server"
REDIS_CONF = ROOT / "bench" / "conf" / "redis.conf"
PORT = 7391


def cpu_seconds(pid):
    out = subprocess.run(["ps", "-o", "cputime=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    parts = out.split(":")
    return float(parts[-1]) + 60 * int(parts[-2]) + (3600 * int(parts[-3]) if len(parts) > 2 else 0)


def threads(pid):
    out = subprocess.run(["ps", "-M", "-p", str(pid)], capture_output=True, text=True).stdout.strip().splitlines()
    return max(0, len(out) - 2)


def start(server, binpath, settle):
    cmd = ["redis-server", str(REDIS_CONF), "--port", str(PORT)] if server == "redis" else [str(binpath), "--port", str(PORT)]
    p = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    time.sleep(settle)
    return p


def stop(p):
    os.killpg(p.pid, signal.SIGTERM)
    p.wait(timeout=10)


def rb(args, **kw):
    return [str(RBENCH), "--port", str(PORT)] + args


def do_sample(pid, secs, path):
    cpu_a, t_a = cpu_seconds(pid), time.time()
    subprocess.run(["sample", str(pid), str(int(secs)), "-file", str(path)], capture_output=True)
    cpu_b, t_b = cpu_seconds(pid), time.time()
    return 100 * (cpu_b - cpu_a) / (t_b - t_a), t_a, t_b


def kind_update(a, out):
    tag = f"{a.server}-c{a.clients}-p16"
    srv = start(a.server, a.bin, 1.5)
    try:
        warm, dur = 4, 14
        r = subprocess.Popen(rb(["--workload", "update", "--clients", str(a.clients), "--pipeline", "16", "--warmup", str(warm),
                                 "--duration", str(dur), "--json", str(out / f"{tag}.json"), "--run-id", "prof"]),
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(4 + warm)  # load + verify, then warm-up
        cpu, _, _ = do_sample(srv.pid, 8, out / f"{tag}.sample.txt")
        thr = threads(srv.pid)
        r.wait(timeout=120)
        summary = {"tag": tag, "server_cpu_pct_during_sample": cpu, "threads": thr}
        if a.server == "redis":
            cs = subprocess.run(["redis-cli", "-p", str(PORT), "info", "commandstats"], capture_output=True, text=True).stdout
            summary["commandstats"] = [ln for ln in cs.splitlines() if ln.startswith("cmdstat_set") or ln.startswith("cmdstat_get")]
        return tag, summary
    finally:
        stop(srv)


def kind_set(a, out):
    tag = f"sample-server-set-c{a.clients}"
    srv = start("ramus", a.bin, 1.2)
    try:
        subprocess.run(rb(["--pipeline", "16", "--workload", "get", "--clients", "8", "--keys", "1000000", "--warmup", "0",
                           "--duration", "0.2", "--run-id", "pre", "--no-post-verify", "--json", str(out / "preload-scratch.json")]),
                       capture_output=True, check=True)
        r = subprocess.Popen(rb(["--pipeline", "16", "--workload", "set", "--clients", str(a.clients), "--warmup", "1",
                                 "--duration", "12", "--run-id", "ins", "--max-warmup-keys", "0", "--max-set-keys", "5000000",
                                 "--json", str(out / f"{tag}.json")]), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(2.0)
        cpu, _, _ = do_sample(srv.pid, 4, out / f"{tag}.txt")
        r.wait(timeout=120)
        j = json.loads((out / f"{tag}.json").read_text())
        return tag, {"tag": tag, "server_cpu_pct_during_sample": cpu, "ops_per_sec": j["measure"]["ops_per_sec"],
                     "duration_s": j["measure"]["duration_s"], "early": j["termination"]["early_terminated"]}
    finally:
        stop(srv)


def kind_del(a, out):
    keys = a.keys

    def cmd(path):
        return rb(["--workload", "del", "--clients", "8", "--pipeline", "16", "--keys", str(keys), "--warmup", "1",
                   "--duration", "30", "--run-id", "deldg", "--json", str(path)])

    srv = start("ramus", a.bin, 1.2)
    t0 = time.time()
    try:
        subprocess.run(cmd(out / "server-del-calib.json"), capture_output=True, timeout=900)
    finally:
        stop(srv)
    total = time.time() - t0
    meas = json.loads((out / "server-del-calib.json").read_text())["measure"].get("duration_s") or 5
    print(f"calibration: total {total:.1f}s, measured window {meas:.2f}s")
    # Layout of one rbench run: load + verify, warm-up, measured window (ends at the key budget),
    # short post-verify, exit. Start ~15% into the window and stop well before it ends. The
    # caller validates by checking that cmdDel frames dominate.
    srv = start("ramus", a.bin, 1.2)
    t_start = time.time()
    r = subprocess.Popen(cmd(out / "server-del-sample-run.json"), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        win = max(2.0, meas * 0.55)
        post = 0.4
        time.sleep(max(0.0, total - post - meas + 0.15 * meas))
        cpu, ta, tb = do_sample(srv.pid, win, out / "server-del-c8.sample.txt")
        r.wait(timeout=900)
        return "server-del-c8", {"keys": keys, "calibrated_total_s": total, "measured_window_s": meas,
                                 "sampled_at_s": ta - t_start, "sample_len_s": tb - ta, "server_cpu_pct": cpu}
    finally:
        stop(srv)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="kind", required=True)
    u = sub.add_parser("update")
    u.add_argument("server", choices=["ramus", "redis"])
    u.add_argument("clients", type=int)
    s = sub.add_parser("set")
    s.add_argument("clients", type=int)
    d = sub.add_parser("del")
    d.add_argument("keys", type=int, nargs="?", default=6_000_000)
    for p in (u, s, d):
        p.add_argument("--out")
        p.add_argument("--bin", type=Path, default=DEFAULT_BIN)
    a = ap.parse_args()
    if not RBENCH.exists():
        sys.exit(f"{RBENCH} not found: python3 bench/ramusbench.py build")
    out = Path(a.out) if a.out else ROOT / "bench" / "profile" / "results" / "runs" / f"{time.strftime('%Y%m%d-%H%M%S')}-sample-{a.kind}"
    out.mkdir(parents=True, exist_ok=True)
    tag, summary = {"update": kind_update, "set": kind_set, "del": kind_del}[a.kind](a, out)
    (out / f"{tag}.summary.json").write_text(json.dumps(summary, indent=1))
    print(json.dumps(summary))


if __name__ == "__main__":
    main()
