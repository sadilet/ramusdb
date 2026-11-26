#!/usr/bin/env python3
"""ramusbench: orchestrates RamusDB-vs-Redis benchmarks (standard library only).

It builds the targets, starts each server as a separate process (or connects to servers
that are already running), drives them with the SAME load generator (`rbench`, a C
program next to this file), samples server CPU/RSS around the measured window, repeats
runs, and writes JSON / CSV / a terminal summary / SVG charts (see report.py).

    ramusbench.py build
    ramusbench.py serve ramus-fast|ramus-safe|redis
    ramusbench.py run --workload get,set --clients 8 --pipeline 1,16 --targets redis,ramus-fast
    ramusbench.py matrix --profile smoke|quick|standard|full
    ramusbench.py report results/<dir>
    ramusbench.py info | crosscheck

Nothing here depends on RamusDB internals: the only things used are the server binary,
its --addr/--port flags, and the RESP protocol.
"""
import argparse
import atexit
import datetime
import hashlib
import itertools
import json
import os
import platform
import random
import re
import shutil
import signal
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent
BUILD = HERE / "build"
RBENCH = BUILD / "rbench"
RESULTS = HERE / "results"
PROFILES = HERE / "profiles"
REDIS_CONF = HERE / "conf" / "redis.conf"

TARGETS = {
    "ramus-safe": {"kind": "ramus", "mode": "ReleaseSafe", "bin": BUILD / "ramus-safe" / "bin" / "ramusdb-server"},
    "ramus-fast": {"kind": "ramus", "mode": "ReleaseFast", "bin": BUILD / "ramus-fast" / "bin" / "ramusdb-server"},
    "redis": {"kind": "redis"},
}
SIZE_PROFILES = {"small": 64, "medium": 256, "large": 1024}
HOST = "127.0.0.1"

sys.path.insert(0, str(HERE))
import report  # noqa: E402


# --------------------------------------------------------------------------- helpers

def log(msg):
    print(msg, flush=True)


def run_cmd(args, **kw):
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=kw.pop("timeout", 20), **kw).stdout.strip()
    except Exception:  # noqa: BLE001 - metadata gathering must never abort a run
        return ""


def free_port():
    with socket.socket() as s:
        s.bind((HOST, 0))
        return s.getsockname()[1]


def resp_call(host, port, *args, timeout=5.0):
    """Tiny RESP2 client for control commands (PING, INFO, CONFIG GET). Not used for load."""
    with socket.create_connection((host, port), timeout=timeout) as s:
        out = b"*%d\r\n" % len(args)
        for a in args:
            b = str(a).encode()
            out += b"$%d\r\n%s\r\n" % (len(b), b)
        s.sendall(out)
        f = s.makefile("rb")
        try:
            return _parse_reply(f)
        finally:
            f.close()


def _parse_reply(f):
    line = f.readline()
    if not line:
        raise ConnectionError("connection closed")
    t, rest = line[:1], line[1:-2]
    if t == b"+":
        return rest.decode()
    if t == b"-":
        raise RuntimeError(rest.decode())
    if t == b":":
        return int(rest)
    if t == b"$":
        n = int(rest)
        if n < 0:
            return None
        return f.read(n + 2)[:-2].decode(errors="replace")
    if t == b"*":
        n = int(rest)
        return None if n < 0 else [_parse_reply(f) for _ in range(n)]
    raise ValueError("bad reply %r" % line)


def parse_cpu_time(text):
    """ps cputime: [[dd-]hh:]mm:ss[.ff] -> seconds."""
    text = text.strip()
    days = 0
    if "-" in text:
        d, text = text.split("-", 1)
        days = int(d)
    parts = text.split(":")
    secs = 0.0
    for p in parts:
        secs = secs * 60 + float(p)
    return days * 86400 + secs


def proc_stats(pid):
    """(rss_kb, cpu_seconds) of a process, or None if it is gone."""
    stat = Path(f"/proc/{pid}/stat")
    if stat.exists():
        try:
            data = stat.read_text()
            fields = data[data.rindex(")") + 2:].split()
            tick = os.sysconf("SC_CLK_TCK")
            cpu = (int(fields[11]) + int(fields[12])) / tick
            rss = int(Path(f"/proc/{pid}/statm").read_text().split()[1]) * os.sysconf("SC_PAGE_SIZE") // 1024
            return rss, cpu
        except (OSError, ValueError, IndexError):
            return None
    out = run_cmd(["ps", "-o", "rss=,time=", "-p", str(pid)])
    if not out:
        return None
    try:
        rss, cpu = out.split()
        return int(rss), parse_cpu_time(cpu)
    except ValueError:
        return None


# --------------------------------------------------------------------------- environment metadata

def sysinfo():
    info = {
        "platform": platform.platform(),
        "system": platform.system(),
        "machine": platform.machine(),
        "python": platform.python_version(),
        "cpu_count_logical": os.cpu_count(),
    }
    if platform.system() == "Darwin":
        info["cpu_model"] = run_cmd(["sysctl", "-n", "machdep.cpu.brand_string"])
        mem = run_cmd(["sysctl", "-n", "hw.memsize"])
        info["memory_bytes"] = int(mem) if mem.isdigit() else None
        for key, name in (("hw.physicalcpu", "cpu_count_physical"), ("hw.perflevel0.logicalcpu", "cpu_performance_cores"),
                          ("hw.perflevel1.logicalcpu", "cpu_efficiency_cores")):
            v = run_cmd(["sysctl", "-n", key])
            if v.isdigit():
                info[name] = int(v)
        info["os_version"] = run_cmd(["sw_vers", "-productVersion"])
        info["power"] = (run_cmd(["pmset", "-g", "batt"]).splitlines() or [""])[0]
        info["cpu_pinning"] = "unavailable on macOS; client and servers share all cores"
    else:
        try:
            for line in Path("/proc/cpuinfo").read_text().splitlines():
                if line.startswith("model name"):
                    info["cpu_model"] = line.split(":", 1)[1].strip()
                    break
            for line in Path("/proc/meminfo").read_text().splitlines():
                if line.startswith("MemTotal"):
                    info["memory_bytes"] = int(line.split()[1]) * 1024
                    break
        except OSError:
            pass
        info["os_version"] = platform.release()
        info["cpu_pinning"] = "available via taskset (not applied unless --client-cpus/--server-cpus are given)"
    if info.get("memory_bytes"):
        info["memory_gib"] = round(info["memory_bytes"] / 2**30, 2)
    return info


def git_info():
    def git(*a):
        return run_cmd(["git", "-C", str(REPO), *a])

    commit = git("rev-parse", "HEAD")
    dirty = git("status", "--porcelain", "--", "src", "build.zig", "build.zig.zon", "vendor")
    return {"commit": commit or None, "branch": git("rev-parse", "--abbrev-ref", "HEAD") or None,
            "ramus_sources_dirty": bool(dirty)}


def sha256(path):
    try:
        return hashlib.sha256(Path(path).read_bytes()).hexdigest()
    except OSError:
        return None


def target_meta(name, redis_bin):
    t = TARGETS[name]
    if t["kind"] == "redis":
        ver = run_cmd([redis_bin, "--version"])
        return {"kind": "redis", "binary": shutil.which(redis_bin) or redis_bin, "version": ver,
                "config_file": str(REDIS_CONF), "config_file_text": REDIS_CONF.read_text() if REDIS_CONF.exists() else None}
    return {"kind": "ramus", "binary": str(t["bin"]), "build_mode": t["mode"], "binary_sha256": sha256(t["bin"]),
            "zig_version": run_cmd(["zig", "version"]), "git": git_info()}


def environment(targets, redis_bin):
    rb = run_cmd([str(RBENCH), "--version"])
    return {
        "date_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
        "date_local": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
        "system": sysinfo(),
        "client": {"program": "bench/client/rbench.c", "version": rb, "binary_sha256": sha256(RBENCH),
                   "compiler": run_cmd(["cc", "--version"]).splitlines()[:1],
                   "model": "one thread and one TCP connection per client, closed loop, blocking replies"},
        "targets": {n: target_meta(n, redis_bin) for n in targets},
        "network": "TCP over 127.0.0.1 (loopback), TCP_NODELAY on the client",
    }


# --------------------------------------------------------------------------- servers

class Server:
    """A server process started by us ("managed") or an external one we only connect to."""

    def __init__(self, name, redis_bin, logdir, external=None, pid=None, cpus=None):
        self.name = name
        self.kind = TARGETS[name]["kind"]
        self.redis_bin = redis_bin
        self.logdir = Path(logdir)
        self.external = external
        self.proc = None
        self.tmpdir = None
        self.host, self.port = external if external else (HOST, None)
        self.pid = pid
        self.cpus = cpus
        self.redis_config = None

    @property
    def managed(self):
        return self.external is None

    def start(self):
        if not self.managed:
            self.wait_ready(5)
            return
        self.port = free_port()
        self.logdir.mkdir(parents=True, exist_ok=True)
        logf = open(self.logdir / f"{self.name}-{self.port}.log", "wb")
        if self.kind == "redis":
            self.tmpdir = tempfile.mkdtemp(prefix="ramusbench-redis-")
            cmd = [self.redis_bin, str(REDIS_CONF), "--port", str(self.port), "--bind", HOST, "--dir", self.tmpdir]
        else:
            binary = TARGETS[self.name]["bin"]
            if not Path(binary).exists():
                raise SystemExit(f"{binary} not found; run `ramusbench.py build` first")
            cmd = [str(binary), "--addr", HOST, "--port", str(self.port)]
        if self.cpus and shutil.which("taskset"):
            cmd = ["taskset", "-c", self.cpus] + cmd
        self.proc = subprocess.Popen(cmd, stdout=logf, stderr=logf, stdin=subprocess.DEVNULL, start_new_session=True)
        self.pid = self.proc.pid
        self.wait_ready(15)
        if self.kind == "redis":
            self.check_redis_config()

    def wait_ready(self, timeout):
        deadline = time.monotonic() + timeout
        last = None
        while time.monotonic() < deadline:
            if self.proc and self.proc.poll() is not None:
                raise RuntimeError(f"{self.name} exited during startup (code {self.proc.returncode}); see log in {self.logdir}")
            try:
                if resp_call(self.host, self.port, "PING", timeout=1) == "PONG":
                    return
            except (OSError, RuntimeError, ValueError) as e:
                last = e
            time.sleep(0.05)
        raise RuntimeError(f"{self.name} not ready on {self.host}:{self.port}: {last}")

    def check_redis_config(self):
        """Fail loudly if Redis would persist anything: that would be an unfair comparison."""
        cfg = {}
        for key in ("save", "appendonly", "maxmemory", "io-threads", "maxmemory-policy", "hz", "appendfsync"):
            r = resp_call(self.host, self.port, "CONFIG", "GET", key)
            cfg[key] = r[1] if r and len(r) > 1 else None
        self.redis_config = cfg
        if cfg["save"] not in ("", None) or cfg["appendonly"] != "no":
            raise RuntimeError(f"Redis persistence is not disabled: {cfg}")

    def redis_used_memory(self):
        if self.kind != "redis":
            return None
        try:
            info = resp_call(self.host, self.port, "INFO", "memory")
            m = re.search(r"used_memory:(\d+)", info)
            return int(m.group(1)) if m else None
        except (OSError, RuntimeError, ValueError):
            return None

    def stats(self):
        return proc_stats(self.pid) if self.pid else None

    def stop(self):
        if self.proc and self.proc.poll() is None:
            try:
                os.killpg(self.proc.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(self.proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                self.proc.wait()
        self.proc = None
        if self.tmpdir:
            shutil.rmtree(self.tmpdir, ignore_errors=True)
            self.tmpdir = None


class Sampler(threading.Thread):
    """Samples the server's RSS while the measured window is open."""

    def __init__(self, server, interval):
        super().__init__(daemon=True)
        self.server, self.interval = server, interval
        self.stop_evt = threading.Event()
        self.rss = []

    def run(self):
        while not self.stop_evt.wait(self.interval):
            s = self.server.stats()
            if s:
                self.rss.append(s[0])


# --------------------------------------------------------------------------- configuration

def parse_workload(spec):
    """'set' | 'get' | 'update' | 'del' | 'mixed-50-50' | 'mixed-95-5' | 'mixed:R' -> (label, rbench workload, read_pct)."""
    spec = spec.strip().lower()
    if spec in ("set", "get", "update", "del"):
        return spec, spec, 0
    m = re.fullmatch(r"mixed-(\d+)-(\d+)", spec)
    if m and int(m.group(1)) + int(m.group(2)) == 100:
        return spec, "mixed", int(m.group(1))
    m = re.fullmatch(r"mixed:(\d+)", spec)
    if m and int(m.group(1)) <= 100:
        r = int(m.group(1))
        return f"mixed-{r}-{100 - r}", "mixed", r
    raise SystemExit(f"unknown workload '{spec}' (set, get, update, del, mixed-50-50, mixed-95-5, mixed:<read_pct>)")


def parse_value_size(v):
    v = str(v).lower()
    return SIZE_PROFILES[v] if v in SIZE_PROFILES else int(v)


def csv_list(v, conv=str):
    if isinstance(v, (list, tuple)):
        return [conv(x) for x in v]
    return [conv(x) for x in str(v).split(",") if x != ""]


def make_config(workload, clients, pipeline, keys, key_size, value_size, warmup, duration):
    label, rb_wl, read_pct = parse_workload(workload)
    return {"workload": label, "rbench_workload": rb_wl, "read_pct": read_pct, "clients": int(clients),
            "pipeline": int(pipeline), "keys": int(keys), "key_size": int(key_size),
            "value_size": parse_value_size(value_size), "warmup_s": float(warmup), "duration_s": float(duration)}


def config_key(c):
    return (f"{c['workload']}|c{c['clients']}|p{c['pipeline']}|n{c['keys']}|k{c['key_size']}|v{c['value_size']}"
            f"|w{c['warmup_s']:g}|d{c['duration_s']:g}")


def expand_sweeps(defaults, sweeps):
    """Cross product of each sweep's list-valued axes, de-duplicated, in a stable order."""
    seen, out = set(), []
    for sw in sweeps:
        d = {**defaults, **{k: v for k, v in sw.items() if k not in ("name", "note")}}
        axes = {k: csv_list(d[k]) for k in ("workload", "clients", "pipeline", "keys", "key_size", "value_size", "warmup", "duration")}
        for combo in itertools.product(*axes.values()):
            cfg = make_config(*combo)
            key = config_key(cfg)
            if key not in seen:
                seen.add(key)
                out.append(cfg)
    return out


def run_seed(base_seed, ckey, rep):
    """Same for every target, so each database sees the same logical operation stream."""
    return (base_seed + zlib.crc32(ckey.encode()) + rep * 7919) % (2**31)


def estimate_server_bytes(cfg, set_mb):
    per = cfg["key_size"] + cfg["value_size"] + 100  # payload plus a rough per-entry overhead
    if cfg["rbench_workload"] == "set":
        return min(set_mb * 2**20 * 2, 6 * 2**30)
    n = cfg["keys"] * (2 if cfg["rbench_workload"] == "del" else 1)
    return n * per


# --------------------------------------------------------------------------- running one benchmark

def run_one(cfg, target, rep, seed, args, outdir, external):
    """Runs one (config, target, repetition) on a fresh server and returns the record."""
    ckey = config_key(cfg)
    run_id = f"{ckey}|{target}|r{rep}"
    rec = {"run_id": run_id, "config_key": ckey, "target": target, "rep": rep, "seed": seed, "config": cfg,
           "error": None, "valid": False, "managed": external is None}
    server = Server(target, args.redis_bin, outdir / "logs", external=external, pid=(args.pid or {}).get(target),
                    cpus=args.server_cpus)
    t_start = time.monotonic()
    proc = None
    try:
        server.start()
        rec["startup_s"] = round(time.monotonic() - t_start, 3)
        rec["server"] = {"pid": server.pid, "port": server.port, "managed": server.managed,
                         "redis_config": server.redis_config, "rss_baseline_kb": (server.stats() or [None])[0]}
        raw = outdir / "raw" / (re.sub(r"[^A-Za-z0-9_.-]+", "_", run_id) + ".json")
        raw.parent.mkdir(parents=True, exist_ok=True)
        cmd = [str(RBENCH), "--host", server.host, "--port", str(server.port), "--workload", cfg["rbench_workload"],
               "--read-pct", str(cfg["read_pct"]), "--clients", str(cfg["clients"]), "--pipeline", str(cfg["pipeline"]),
               "--keys", str(cfg["keys"]), "--key-size", str(cfg["key_size"]), "--value-size", str(cfg["value_size"]),
               "--warmup", f"{cfg['warmup_s']:g}", "--duration", f"{cfg['duration_s']:g}", "--seed", str(seed),
               "--max-set-keys", str(args.max_set_keys), "--max-set-mb", str(args.max_set_mb),
               "--verify-pct", str(args.verify_pct), "--json", str(raw)]
        if not server.managed:  # shared server: isolate our keys and remove them afterwards
            rid = "".join(random.choice("abcdefghijklmnopqrstuvwxyz") for _ in range(4))
            cmd += ["--run-id", rid, "--cleanup"]
            rec["run_id_prefix"] = rid
        if args.client_cpus and shutil.which("taskset"):
            cmd = ["taskset", "-c", args.client_cpus] + cmd
        rec["rbench_cmd"] = cmd
        errf = tempfile.TemporaryFile()
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=errf, text=True, bufsize=1, stdin=subprocess.DEVNULL)
        budget = cfg["warmup_s"] + cfg["duration_s"] + 120 + cfg["keys"] / 20000 + cfg["keys"] * cfg["value_size"] / 5e7
        killer = threading.Timer(budget, proc.kill)
        killer.start()
        sampler = None
        cpu0 = cpu1 = None
        marks = {}
        events = []
        for line in proc.stdout:
            line = line.strip()
            if not line.startswith("EVENT "):
                continue
            name = line.split()[1]
            events.append(line)
            now = time.monotonic()
            if name == "warmup_start":
                s = server.stats()
                rec["server"]["rss_after_populate_kb"] = s[0] if s else None
                rec["server"]["redis_used_memory_after_populate"] = server.redis_used_memory()
            elif name == "measure_start":
                s = server.stats()
                cpu0, marks["t0"] = (s[1] if s else None), now
                sampler = Sampler(server, args.sample_interval)
                sampler.start()
            elif name == "measure_end":
                s = server.stats()
                cpu1, marks["t1"] = (s[1] if s else None), now
                if sampler:
                    sampler.stop_evt.set()
        proc.wait()
        killer.cancel()
        rec["rbench_exit_code"] = proc.returncode
        errf.seek(0)
        rec["rbench_stderr"] = errf.read().decode(errors="replace").strip()[-2000:]
        s = server.stats()
        rec["server"]["rss_end_kb"] = s[0] if s else None
        rec["server"]["redis_used_memory_end"] = server.redis_used_memory()
        if sampler:
            sampler.join(timeout=2)
            peaks = sampler.rss + [x for x in (rec["server"].get("rss_after_populate_kb"), rec["server"]["rss_end_kb"]) if x]
            rec["server"]["rss_peak_kb"] = max(peaks) if peaks else None
            rec["server"]["rss_samples"] = len(sampler.rss)
        if cpu0 is not None and cpu1 is not None and marks.get("t1", 0) > marks.get("t0", 0):
            wall = marks["t1"] - marks["t0"]
            rec["server"]["cpu_seconds"] = round(cpu1 - cpu0, 3)
            rec["server"]["cpu_percent"] = round(100.0 * (cpu1 - cpu0) / wall, 1)
        if server.managed and server.proc and server.proc.poll() is not None:
            rec["error"] = f"{target} server died during the run (code {server.proc.returncode})"
        if raw.exists():
            rec["rbench"] = json.loads(raw.read_text())
            rec["valid"] = bool(rec["rbench"]["valid"]) and rec["error"] is None
        elif rec["error"] is None:
            rec["error"] = f"rbench produced no result (exit {proc.returncode}): {rec['rbench_stderr']}"
    except Exception as e:  # noqa: BLE001 - record the failure, keep the matrix going
        rec["error"] = f"{type(e).__name__}: {e}"
        if proc and proc.poll() is None:
            proc.kill()
    finally:
        server.stop()
    rec["wall_s"] = round(time.monotonic() - t_start, 2)
    return rec


def describe(rec):
    c = rec["config"]
    head = f"{c['workload']:<12} c={c['clients']:<3} p={c['pipeline']:<3} v={c['value_size']:<5} n={c['keys']:<8}"
    if rec.get("error") and "rbench" not in rec:
        return f"{head} {rec['target']:<11} ERROR {rec['error']}"
    m = rec["rbench"]["measure"]
    t = rec["rbench"]["termination"]
    flag = "" if rec["valid"] else "  INVALID " + "; ".join(rec["rbench"]["invalid_reasons"] + ([rec["error"]] if rec["error"] else []))
    if t["early_terminated"]:
        flag += f"  [early: {t['termination_reason']}, {t['actual_duration_s']:.2f}s]"
    return (f"{head} {rec['target']:<11} {m['ops_per_sec']:>12,.0f} ops/s  p50 {m['latency_us']['p50']:>8.1f}us  "
            f"p99 {m['latency_us']['p99']:>8.1f}us  fail {m['failed_ops']}{flag}")


# --------------------------------------------------------------------------- plan execution

def execute(configs, args, outdir, label, profile_name=None):
    targets = args.targets
    external = {}
    for item in args.connect or []:
        name, _, addr = item.partition("=")
        host, _, port = addr.rpartition(":")
        if name not in TARGETS or not port:
            raise SystemExit(f"--connect expects NAME=HOST:PORT with NAME in {list(TARGETS)}")
        external[name] = (host or HOST, int(port))

    ram = (sysinfo().get("memory_bytes") or 0)
    if ram and not args.force:
        for cfg in configs:
            est = estimate_server_bytes(cfg, args.max_set_mb)
            if est > 0.5 * ram:
                raise SystemExit(f"config {config_key(cfg)} needs roughly {est / 2**30:.1f} GiB in the server; machine has "
                                 f"{ram / 2**30:.1f} GiB. Reduce --keys/--value-size or pass --force.")

    total = len(configs) * args.reps * len(targets)
    est = sum((c["warmup_s"] + c["duration_s"] + 5) for c in configs) * args.reps * len(targets)
    log(f"plan: {len(configs)} configs x {args.reps} reps x {len(targets)} targets = {total} runs, ~{est / 3600:.1f} h "
        f"-> {outdir}")
    if args.dry_run:
        for c in configs:
            log("  " + config_key(c))
        return outdir

    outdir.mkdir(parents=True, exist_ok=True)
    runs_path = outdir / "runs.jsonl"
    done = set()
    if runs_path.exists():
        for line in runs_path.read_text().splitlines():
            if line.strip():
                r = json.loads(line)
                done.add(r["run_id"])
    meta_path = outdir / "meta.json"
    if not meta_path.exists():
        meta = {"label": label, "profile": profile_name, "environment": environment(targets, args.redis_bin),
                "benchmark": {"configs": len(configs), "repetitions": args.reps, "base_seed": args.seed, "targets": targets,
                              "reference_target": args.reference, "warmup_default_s": args.warmup, "duration_default_s": args.duration,
                              "max_set_keys": args.max_set_keys, "max_set_mb": args.max_set_mb, "verify_pct": args.verify_pct,
                              "target_order": "rotated every repetition to spread thermal/background drift evenly",
                              "server_isolation": "managed: a fresh server process per (config, target, repetition); external: shared server with per-run key prefix, cleaned up",
                              "client_cpus": args.client_cpus, "server_cpus": args.server_cpus,
                              "mode": "external" if external else "managed", "argv": sys.argv},
                "configs": configs}
        meta_path.write_text(json.dumps(meta, indent=2))

    interrupted = False

    def on_sigint(*_):
        nonlocal interrupted
        interrupted = True
        log("\ninterrupted: finishing the current run, then writing the report")

    signal.signal(signal.SIGINT, on_sigint)
    n = 0
    with open(runs_path, "a") as runs_f:
        for cfg in configs:
            ckey = config_key(cfg)
            for rep in range(args.reps):
                order = targets[rep % len(targets):] + targets[:rep % len(targets)]
                for target in order:
                    n += 1
                    if interrupted:
                        break
                    rid = f"{ckey}|{target}|r{rep}"
                    if rid in done:
                        continue
                    seed = run_seed(args.seed, ckey, rep)
                    log(f"[{n}/{total}] rep {rep + 1}/{args.reps} seed {seed}")
                    rec = run_one(cfg, target, rep, seed, args, outdir, external.get(target))
                    runs_f.write(json.dumps(rec) + "\n")
                    runs_f.flush()
                    log("    " + describe(rec))
                if interrupted:
                    break
            if interrupted:
                break
    report.build_report(outdir, reference=args.reference, quiet=False)
    return outdir


# --------------------------------------------------------------------------- commands

def add_common(p, matrix=False):
    p.add_argument("--targets", default="ramus-safe,ramus-fast,redis", help="comma list of ramus-safe, ramus-fast, redis ('ramus' = both ramus builds)")
    p.add_argument("--reference", default="redis", help="target the others are compared against (default redis)")
    p.add_argument("--connect", action="append", metavar="NAME=HOST:PORT", help="use an already-running server instead of launching one (repeatable)")
    p.add_argument("--pid", action="append", metavar="NAME=PID", help="pid of an external server, to sample its CPU/RSS (repeatable)")
    p.add_argument("--reps", type=int, default=None, help="repetitions per configuration (default 3)")
    p.add_argument("--seed", type=int, default=None, help="base random seed (default 42), recorded in the results")
    p.add_argument("--warmup", type=float, default=None, help="warm-up seconds (default 10)")
    p.add_argument("--duration", type=float, default=None, help="measured seconds (default 30)")
    p.add_argument("--keys", default=None, help="dataset size (default 100000)")
    p.add_argument("--key-size", default=None, help="key bytes (default 16)")
    p.add_argument("--max-set-keys", type=int, default=5_000_000, help="set workload: key budget of the measured phase")
    p.add_argument("--max-set-mb", type=int, default=512, help="set workload: payload memory budget (MiB) of the measured phase")
    p.add_argument("--verify-pct", type=int, default=100, help="percent of the dataset verified before each run (default 100)")
    p.add_argument("--redis-bin", default="redis-server")
    p.add_argument("--sample-interval", type=float, default=2.0, help="server RSS sampling interval during the window, seconds")
    p.add_argument("--client-cpus", default=None, help="Linux only: taskset CPU list for the load generator")
    p.add_argument("--server-cpus", default=None, help="Linux only: taskset CPU list for launched servers")
    p.add_argument("--out", default=None, help="results directory (default bench/results/<timestamp>-<label>)")
    p.add_argument("--resume", default=None, help="continue an interrupted results directory (skips finished runs)")
    p.add_argument("--label", default=None)
    p.add_argument("--dry-run", action="store_true", help="print the plan and exit")
    p.add_argument("--force", action="store_true", help="skip the memory sanity check")


def finish_args(args):
    def kv(items):
        out = {}
        for it in items or []:
            k, _, v = it.partition("=")
            out[k] = int(v)
        return out

    names = []
    for t in csv_list(args.targets):
        names += ["ramus-safe", "ramus-fast"] if t == "ramus" else [t]
    for t in names:
        if t not in TARGETS:
            raise SystemExit(f"unknown target '{t}'")
    args.targets = names
    if args.reference not in TARGETS:
        raise SystemExit(f"unknown reference target '{args.reference}'")
    args.pid = kv(args.pid)
    return args


def ensure_built(targets, redis_bin):
    if not RBENCH.exists():
        raise SystemExit("bench/build/rbench is missing; run `bench/ramusbench.py build`")
    for t in targets:
        if TARGETS[t]["kind"] == "redis":
            if not shutil.which(redis_bin):
                raise SystemExit(f"{redis_bin} not found on PATH (use --redis-bin)")
        elif not Path(TARGETS[t]["bin"]).exists():
            raise SystemExit(f"{TARGETS[t]['bin']} is missing; run `bench/ramusbench.py build`")


def out_dir(args, label):
    if args.resume:
        return Path(args.resume)
    if args.out:
        return Path(args.out)
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    return RESULTS / f"{stamp}-{label}"


def cmd_build(args):
    cc = os.environ.get("CC") or shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
    BUILD.mkdir(parents=True, exist_ok=True)
    cc_cmd = [cc] if cc else (["zig", "cc"] if shutil.which("zig") else None)
    if not cc_cmd:
        raise SystemExit("no C compiler found (cc, clang, gcc or `zig cc`)")
    cmd = cc_cmd + ["-O2", "-std=gnu11", "-pthread", "-Wall", "-Wextra", "-o", str(RBENCH), str(HERE / "client" / "rbench.c")]
    log("$ " + " ".join(cmd))
    subprocess.run(cmd, check=True)
    if not args.client_only:
        zig = shutil.which("zig")
        if not zig:
            raise SystemExit("zig not found on PATH (needed to build RamusDB)")
        log(f"zig version: {run_cmd(['zig', 'version'])}")
        for name in csv_list(args.modes):
            t = TARGETS[name]
            cmd = ["zig", "build", f"-Doptimize={t['mode']}", "-p", str(BUILD / name)]
            log("$ " + " ".join(cmd) + f"   (in {REPO})")
            subprocess.run(cmd, check=True, cwd=REPO)
    log("built.")


def cmd_serve(args):
    name = args.target
    srv = Server(name, args.redis_bin, BUILD / "logs")
    srv.start()
    log(f"{name} running on {HOST}:{srv.port} (pid {srv.pid}); Ctrl-C to stop")
    if srv.redis_config:
        log(f"redis config: {srv.redis_config}")
    try:
        while srv.proc.poll() is None:
            time.sleep(0.5)
    except KeyboardInterrupt:
        pass
    finally:
        srv.stop()


def cmd_run(args):
    finish_args(args)
    ensure_built(args.targets, args.redis_bin)
    args.reps = args.reps or 3
    args.seed = 42 if args.seed is None else args.seed
    args.warmup = 10.0 if args.warmup is None else args.warmup
    args.duration = 30.0 if args.duration is None else args.duration
    defaults = {"workload": args.workload, "clients": args.clients, "pipeline": args.pipeline,
                "keys": args.keys or 100000, "key_size": args.key_size or 16, "value_size": args.value_size,
                "warmup": args.warmup, "duration": args.duration}
    configs = expand_sweeps(defaults, [{}])
    label = args.label or "run"
    execute(configs, args, out_dir(args, label), label)


def cmd_matrix(args):
    finish_args(args)
    path = Path(args.profile)
    if not path.exists():
        path = PROFILES / f"{args.profile}.json"
    prof = json.loads(path.read_text())
    d = dict(prof["defaults"])
    sweeps = [dict(sw) for sw in prof["sweeps"]]
    # explicit CLI values win over the profile's defaults and over per-sweep values
    for key in ("warmup", "duration", "keys", "key_size"):
        if getattr(args, key) is not None:
            d[key] = getattr(args, key)
            for sw in sweeps:
                sw[key] = getattr(args, key)
    args.reps = args.reps or d.get("repetitions", 3)
    args.seed = d.get("seed", 42) if args.seed is None else args.seed
    args.warmup = float(d["warmup"])
    args.duration = float(d["duration"])
    if args.targets == "ramus-safe,ramus-fast,redis" and "targets" in prof:
        args.targets = ",".join(prof["targets"])
        finish_args(args)
    ensure_built(args.targets, args.redis_bin)
    configs = expand_sweeps(d, sweeps)
    label = args.label or prof.get("name", path.stem)
    execute(configs, args, out_dir(args, label), label, prof.get("name"))


def cmd_report(args):
    report.build_report(Path(args.dir), reference=args.reference, quiet=False)


def cmd_info(args):
    finish_args(args)
    print(json.dumps(environment(args.targets, args.redis_bin), indent=2))


def cmd_crosscheck(args):
    """Validates the load generator: rbench vs redis-benchmark (C, shipped with Redis) against the same Redis."""
    if not shutil.which("redis-benchmark"):
        raise SystemExit("redis-benchmark not found")
    ensure_built(["redis"], args.redis_bin)
    srv = Server("redis", args.redis_bin, BUILD / "logs")
    try:
        srv.start()
        n = args.keys
        common = ["-h", HOST, "-p", str(srv.port), "-c", str(args.clients), "-P", str(args.pipeline), "-d", str(args.value_size),
                  "-r", str(n), "-q", "--csv", "--threads", str(args.rb_threads)]
        subprocess.run(["redis-benchmark", *common, "-t", "set", "-n", str(n * 3)], capture_output=True, check=True)
        rows = []
        for rep in range(args.reps):
            out = subprocess.run(["redis-benchmark", *common, "-t", "get", "-n", str(args.ops)], capture_output=True, text=True, check=True).stdout
            data = [l for l in out.splitlines() if l.strip() and not l.lower().startswith('"test"')][-1]
            rps = float(data.split(",")[1].strip('"'))
            raw = BUILD / "crosscheck.json"
            subprocess.run([str(RBENCH), "--port", str(srv.port), "--workload", "get", "--clients", str(args.clients),
                            "--pipeline", str(args.pipeline), "--keys", str(n), "--value-size", str(args.value_size),
                            "--warmup", "1", "--duration", str(args.duration), "--seed", str(rep + 1), "--json", str(raw)],
                           capture_output=True, check=True)
            ours = json.loads(raw.read_text())["measure"]["ops_per_sec"]
            rows.append((rps, ours))
            log(f"rep {rep + 1}: redis-benchmark {rps:>12,.0f} rps | rbench {ours:>12,.0f} ops/s | rbench/redis-benchmark {100 * ours / rps:6.1f}%")
        a = statistics.median(r[0] for r in rows)
        b = statistics.median(r[1] for r in rows)
        log(f"median: redis-benchmark {a:,.0f} | rbench {b:,.0f} | ratio {100 * b / a:.1f}%  (c={args.clients} P={args.pipeline} v={args.value_size})")
    finally:
        srv.stop()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("build", help="build rbench and the RamusDB server binaries")
    p.add_argument("--modes", default="ramus-safe,ramus-fast", help="comma list of ramus builds")
    p.add_argument("--client-only", action="store_true", help="only build rbench")
    p.set_defaults(fn=cmd_build)

    p = sub.add_parser("serve", help="start one server in the foreground with the benchmark configuration")
    p.add_argument("target", choices=list(TARGETS))
    p.add_argument("--redis-bin", default="redis-server")
    p.set_defaults(fn=cmd_serve)

    p = sub.add_parser("run", help="run one or more configurations (comma lists are expanded as a cross product)")
    add_common(p)
    p.add_argument("--workload", default="get", help="set,get,update,del,mixed-50-50,mixed-95-5,mixed:<read_pct> (comma list)")
    p.add_argument("--clients", default="8", help="comma list, e.g. 1,2,4,8,16,32")
    p.add_argument("--pipeline", default="1", help="comma list, e.g. 1,16,64,256")
    p.add_argument("--value-size", default="64", help="bytes or small|medium|large (64|256|1024), comma list")
    p.set_defaults(fn=cmd_run)

    p = sub.add_parser("matrix", help="run a profile (bench/profiles/*.json)")
    add_common(p)
    p.add_argument("--profile", default="smoke", help="smoke | quick | standard | full | path to a JSON profile")
    p.set_defaults(fn=cmd_matrix)

    p = sub.add_parser("report", help="(re)generate summary, CSV, JSON and charts for a results directory")
    p.add_argument("dir")
    p.add_argument("--reference", default="redis")
    p.set_defaults(fn=cmd_report)

    p = sub.add_parser("info", help="print environment metadata")
    p.add_argument("--targets", default="ramus-safe,ramus-fast,redis")
    p.add_argument("--redis-bin", default="redis-server")
    p.set_defaults(fn=cmd_info, reference="redis", connect=None, pid=None)

    p = sub.add_parser("crosscheck", help="compare rbench with redis-benchmark on Redis (validates the load generator)")
    p.add_argument("--clients", type=int, default=8)
    p.add_argument("--pipeline", type=int, default=16)
    p.add_argument("--keys", type=int, default=100000)
    p.add_argument("--value-size", type=int, default=64)
    p.add_argument("--ops", type=int, default=2_000_000, help="operations for redis-benchmark")
    p.add_argument("--rb-threads", type=int, default=4, help="redis-benchmark --threads (it is single-threaded by default)")
    p.add_argument("--duration", type=float, default=5)
    p.add_argument("--reps", type=int, default=3)
    p.add_argument("--redis-bin", default="redis-server")
    p.set_defaults(fn=cmd_crosscheck)

    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
