#!/usr/bin/env python3
"""Server-level SET / UPDATE / DEL benchmark: any number of RamusDB builds and Redis, over TCP.

  server_bench.py build NAME [--src DIR]
  server_bench.py run SCENARIO [--reps N] [--bin NAME[=PATH] ...] [--no-redis] [--out DIR]
  server_bench.py summary FILE.json [FILE.json ...]

`build` builds the server in ReleaseFast into bench/build/ramus-NAME/ (from the repository, or
from another checkout with --src, e.g. a `git worktree` of an older commit).

`run` measures every target with the same load generator (bench/build/rbench: see
bench/README.md, `python3 bench/ramusbench.py build`) and the same settings:
rbench P=16, c=1 and c=8, 16 B keys / 64 B values, a FRESH server process per run, loopback,
Redis with bench/conf/redis.conf (persistence off). The order of the targets ROTATES every
repetition so slow drift (thermal state, background load) does not always favour one target.
Targets are the --bin builds plus `redis` (unless --no-redis); `--bin NAME` is the build made
by `build NAME`. The first --bin is the "before" of the ratios. With no --bin there is one
target, `ramus`, the ReleaseFast build made by `python3 bench/ramusbench.py build`.

Scenarios (a SET run grows the tree: every key is new, so it measures INSERT, never UPDATE):
  grow-empty    start empty, insert a 2,000,000 key budget
  grow-100k     preload 100,000 keys, then insert 300,000 new keys
  grow-1m       preload 1,000,000 keys, then insert 1,000,000 new keys
  update-1m     SET of random existing keys in a 1,000,000 key tree, 10 s
  del-1m        DEL of every key of a 1,000,000 key tree, once, scrambled order
  del-3m        the same with 3,000,000 keys
The grow-* and del-* windows end when the key budget is spent, so they can be short (a second
or two); the real window is printed with the numbers. See bench/README.md, "Early termination".

Output: <out>/<scenario>-<target>-c<clients>-r<rep>.json (rbench's own JSON), <out>/runs.json
(one entry per run) and <out>/summary.txt. Default <out>: bench/profile/results/runs/<time>-<scenario>.
`summary` pools the runs.json of one or more directories (also the older server-summary*.json
files under bench/profile/results/*/) and prints the medians again.
"""
import argparse
import json
import os
import signal
import statistics
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RBENCH = ROOT / "bench" / "build" / "rbench"
REDIS_CONF = ROOT / "bench" / "conf" / "redis.conf"
DEFAULT_BIN = {"ramus": ROOT / "bench" / "build" / "ramus-fast" / "bin" / "ramusdb-server"}
CLIENTS = (1, 8)
PORT = 7398

# name: (workload, preload keys, measured key budget, duration cap s, extra rbench args)
SCENARIOS = {
    "grow-empty": ("set", 0, 2_000_000, 20, []),
    "grow-100k": ("set", 100_000, 300_000, 20, ["--max-warmup-keys", "0"]),
    "grow-1m": ("set", 1_000_000, 1_000_000, 20, ["--max-warmup-keys", "0"]),
    "update-1m": ("update", 1_000_000, 0, 10, []),
    "del-1m": ("del", 1_000_000, 0, 20, []),
    "del-3m": ("del", 3_000_000, 0, 20, []),
}


def start(target, bins, port):
    if target == "redis":
        cmd = ["redis-server", str(REDIS_CONF), "--port", str(port), "--dir", "/tmp"]
    else:
        cmd = [str(bins[target]), "--port", str(port)]
    p = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    time.sleep(1.2)
    return p


def stop(p):
    os.killpg(p.pid, signal.SIGTERM)
    try:
        p.wait(timeout=10)
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)


def rbench(port, args, timeout=900):
    r = subprocess.run([str(RBENCH), "--port", str(port), "--pipeline", "16"] + args, capture_output=True, text=True,
                       timeout=timeout)
    if r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout)[-500:])


def one(scenario, target, clients, rep, bins, port, out):
    workload, preload, budget, dur, extra = SCENARIOS[scenario]
    srv = start(target, bins, port)
    try:
        if workload == "set" and preload:
            # untimed preload: a get-workload populate of `preload` keys under run-id `pre`
            rbench(port, ["--workload", "get", "--clients", "8", "--keys", str(preload), "--warmup", "0",
                          "--duration", "0.2", "--run-id", "pre", "--no-post-verify",
                          "--json", str(out / "preload-scratch.json")])
        jp = out / f"{scenario}-{target}-c{clients}-r{rep}.json"
        cmd = ["--workload", workload, "--clients", str(clients), "--warmup", "1", "--duration", str(dur),
               "--json", str(jp), "--run-id", "ins"] + extra
        cmd += ["--max-set-keys", str(budget)] if workload == "set" else ["--keys", str(preload)]
        rbench(port, cmd)
        j = json.loads(jp.read_text())
        m = j["measure"]
        return {"scenario": scenario, "target": target, "clients": clients, "rep": rep,
                "ops_per_sec": m["ops_per_sec"], "p50_us": m["latency_us"]["p50"], "p99_us": m["latency_us"]["p99"],
                "ok_ops": m.get("ok_ops"), "duration_s": m.get("duration_s"),
                "early": j["termination"]["early_terminated"], "reason": j["termination"]["termination_reason"]}
    finally:
        stop(srv)


def spread(v):
    return (max(v) - min(v)) / statistics.median(v) * 100


def summarize(results, out=print):
    """Per scenario, clients and target: median ops/s, range, spread, p50/p99, window; then ratios."""
    scenarios = list(dict.fromkeys(r.get("scenario") or f"keys={r.get('keys')}" for r in results))
    key = lambda r: r.get("scenario") or f"keys={r.get('keys')}"
    out(f"{'scenario':<11} {'c':>2} {'target':<14} {'runs':>4} {'median ops/s':>13} {'range':>23} {'spread':>7} "
        f"{'p50':>6} {'p99':>6} {'window':>7}")
    for sc in scenarios:
        for c in sorted({r["clients"] for r in results if key(r) == sc}):
            med = {}
            targets = list(dict.fromkeys(r["target"] for r in results if key(r) == sc and r["clients"] == c))
            for t in targets:
                rs = [r for r in results if key(r) == sc and r["clients"] == c and r["target"] == t]
                v = [r["ops_per_sec"] for r in rs]
                med[t] = statistics.median(v)
                flag = "*" if spread(v) > 10 else " "
                out(f"{sc:<11} {c:>2} {t:<14} {len(v):>4} {med[t]:>13,.0f} {min(v):>10,.0f}..{max(v):<11,.0f} "
                    f"{spread(v):>5.1f}%{flag} {statistics.median(r['p50_us'] for r in rs):>5.0f}u "
                    f"{statistics.median(r['p99_us'] for r in rs):>5.0f}u "
                    f"{statistics.median(r['duration_s'] for r in rs):>6.2f}s")
            ramus = [t for t in targets if t != "redis"]
            ratios = [f"{t}/{ramus[0]} = {med[t] / med[ramus[0]]:.2f}" for t in ramus[1:]]
            if "redis" in med:
                ratios += [f"{t}/redis = {med[t] / med['redis']:.2f}" for t in ramus]
            if ratios:
                out(f"{sc:<11} {c:>2} " + "   ".join(ratios))
    out("* spread above 10%: noisy, treat the ratio as indicative")


def cmd_build(args):
    src = Path(args.src).resolve() if args.src else ROOT
    prefix = ROOT / "bench" / "build" / f"ramus-{args.name}"
    subprocess.run(["zig", "build", "-Doptimize=ReleaseFast", "--prefix", str(prefix)], cwd=src, check=True)
    print(f"built {prefix / 'bin' / 'ramusdb-server'}")


def cmd_run(args):
    if args.scenario not in SCENARIOS:
        sys.exit(f"unknown scenario {args.scenario}; one of: {', '.join(SCENARIOS)}")
    bins = dict(DEFAULT_BIN) if not args.bin else {}
    for item in args.bin or []:
        name, _, path = item.partition("=")
        bins[name] = Path(path) if path else ROOT / "bench" / "build" / f"ramus-{name}" / "bin" / "ramusdb-server"
    for name, path in bins.items():
        if not path.exists():
            sys.exit(f"{name}: {path} not found (build it: server_bench.py build NAME [--src DIR])")
    if not RBENCH.exists():
        sys.exit(f"{RBENCH} not found (build it: python3 bench/ramusbench.py build)")
    targets = list(bins) + ([] if args.no_redis else ["redis"])
    out = Path(args.out) if args.out else ROOT / "bench" / "profile" / "results" / "runs" / \
        f"{time.strftime('%Y%m%d-%H%M%S')}-{args.scenario}"
    out.mkdir(parents=True, exist_ok=True)
    results = []
    for rep in range(1, args.reps + 1):
        k = (rep - 1) % len(targets)
        for clients in CLIENTS:
            for target in targets[k:] + targets[:k]:
                res = one(args.scenario, target, clients, rep, bins, args.port, out)
                print(json.dumps({x: res[x] for x in ("scenario", "target", "clients", "rep", "ops_per_sec", "p50_us",
                                                      "p99_us", "duration_s", "early")}), flush=True)
                results.append(res)
                (out / "runs.json").write_text(json.dumps(results, indent=1))
    lines = []
    summarize(results, lines.append)
    (out / "summary.txt").write_text("\n".join(lines) + "\n")
    print(f"\nsummary, {args.reps} reps, target order rotates every rep -> {out}")
    print("\n".join(lines))


def cmd_summary(args):
    results = []
    for f in args.files:
        p = Path(f)
        results += json.loads((p / "runs.json" if p.is_dir() else p).read_text())
    summarize(results)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build")
    b.add_argument("name")
    b.add_argument("--src")
    b.set_defaults(fn=cmd_build)
    r = sub.add_parser("run")
    r.add_argument("scenario")
    r.add_argument("--reps", type=int, default=5)
    r.add_argument("--bin", action="append", metavar="NAME[=PATH]")
    r.add_argument("--no-redis", action="store_true")
    r.add_argument("--out")
    r.add_argument("--port", type=int, default=PORT)
    r.set_defaults(fn=cmd_run)
    s = sub.add_parser("summary")
    s.add_argument("files", nargs="+")
    s.set_defaults(fn=cmd_summary)
    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
