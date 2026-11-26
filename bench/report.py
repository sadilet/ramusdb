"""Aggregation and reporting for ramusbench results (standard library only).

Reads <dir>/runs.jsonl + meta.json and writes, into <dir>:
  results.json   metadata + every run + aggregated summary + comparisons
  results.csv    one row per run (repetition)
  summary.csv    one row per (configuration, target): medians over valid repetitions
  summary.txt    the terminal summary
  charts/*.svg   throughput and latency charts, index.html to browse them

Statistics are over VALID repetitions only (no failed operations, no connection
failures, dataset verified). Percentile latencies are the median over repetitions of each
repetition's percentile; max is the largest max. Comparisons never declare a winner from
one number: see `verdict`.
"""
import csv
import html
import json
import math
import re
import statistics
from collections import defaultdict
from pathlib import Path

CV_NOISY_PCT = 10.0  # a configuration whose repetitions vary more than this is flagged noisy

ROW_FIELDS = [
    "run_id", "target", "workload", "read_pct", "clients", "pipeline", "keys", "key_size", "value_size", "warmup_s",
    "duration_s", "rep", "seed", "valid", "error", "early_terminated", "termination_reason", "planned_duration_s",
    "actual_duration_s", "total_ops", "ok_ops", "failed_ops", "error_replies", "bad_replies", "io_errors",
    "protocol_errors", "ops_per_sec", "lat_avg_us", "lat_p50_us", "lat_p95_us", "lat_p99_us", "lat_p99_9_us",
    "lat_max_us", "warmup_ok_ops", "warmup_failed_ops", "client_cpu_pct", "server_cpu_pct", "server_rss_baseline_mb",
    "server_rss_after_populate_mb", "server_rss_peak_mb", "server_rss_end_mb", "redis_used_memory_after_populate_mb",
    "dataset_digest", "post_verify_checked", "post_verify_failed", "startup_s", "invalid_reasons",
]


def mb(kb):
    return None if kb is None else round(kb / 1024.0, 1)


def flatten(rec):
    c = rec["config"]
    row = {"run_id": rec["run_id"], "target": rec["target"], "workload": c["workload"], "read_pct": c["read_pct"],
           "clients": c["clients"], "pipeline": c["pipeline"], "keys": c["keys"], "key_size": c["key_size"],
           "value_size": c["value_size"], "warmup_s": c["warmup_s"], "duration_s": c["duration_s"], "rep": rec["rep"],
           "seed": rec["seed"], "valid": rec["valid"], "error": rec.get("error"), "startup_s": rec.get("startup_s")}
    rb = rec.get("rbench")
    srv = rec.get("server") or {}
    if rb:
        m, t, lat = rb["measure"], rb["termination"], rb["measure"]["latency_us"]
        row.update({
            "early_terminated": t["early_terminated"], "termination_reason": t["termination_reason"],
            "planned_duration_s": t["planned_duration_s"], "actual_duration_s": t["actual_duration_s"],
            "total_ops": m["total_ops"], "ok_ops": m["ok_ops"], "failed_ops": m["failed_ops"],
            "error_replies": m["failures"]["error_replies"], "bad_replies": m["failures"]["bad_replies"],
            "io_errors": m["failures"]["io_errors"], "protocol_errors": m["failures"]["protocol_errors"],
            "ops_per_sec": m["ops_per_sec"], "lat_avg_us": lat["avg"], "lat_p50_us": lat["p50"], "lat_p95_us": lat["p95"],
            "lat_p99_us": lat["p99"], "lat_p99_9_us": lat["p99_9"], "lat_max_us": lat["max"],
            "warmup_ok_ops": rb["warmup"]["ok_ops"], "warmup_failed_ops": rb["warmup"]["failed_ops"],
            "client_cpu_pct": rb["client"]["cpu_percent_of_one_core"], "dataset_digest": rb["dataset"]["digest"],
            "post_verify_checked": rb["post_verify"]["checked"], "post_verify_failed": rb["post_verify"]["failed"],
            "invalid_reasons": "; ".join(rb["invalid_reasons"]),
        })
    row.update({
        "server_cpu_pct": srv.get("cpu_percent"), "server_rss_baseline_mb": mb(srv.get("rss_baseline_kb")),
        "server_rss_after_populate_mb": mb(srv.get("rss_after_populate_kb")), "server_rss_peak_mb": mb(srv.get("rss_peak_kb")),
        "server_rss_end_mb": mb(srv.get("rss_end_kb")),
        "redis_used_memory_after_populate_mb": (round(srv["redis_used_memory_after_populate"] / 2**20, 1)
                                                if srv.get("redis_used_memory_after_populate") else None),
    })
    return row


def med(xs):
    xs = [x for x in xs if x is not None]
    return statistics.median(xs) if xs else None


def cv_pct(xs):
    xs = [x for x in xs if x is not None]
    if len(xs) < 2:
        return None
    mean = statistics.mean(xs)
    return 100.0 * statistics.stdev(xs) / mean if mean else None


def aggregate(rows):
    """{(config_key, target): stats}"""
    groups = defaultdict(list)
    for r in rows:
        groups[(config_key_of(r), r["target"])].append(r)
    out = {}
    for key, rs in groups.items():
        valid = [r for r in rs if r["valid"]]
        ops = [r["ops_per_sec"] for r in valid]
        out[key] = {
            "config_key": key[0], "target": key[1], "reps_total": len(rs), "reps_valid": len(valid),
            "reps_early_terminated": sum(1 for r in valid if r.get("early_terminated")),
            "failed_ops_total": sum(r.get("failed_ops") or 0 for r in rs),
            "ops_median": med(ops), "ops_min": min(ops) if ops else None, "ops_max": max(ops) if ops else None,
            "ops_cv_pct": cv_pct(ops), "ops_all": ops,
            "lat_avg_us": med([r["lat_avg_us"] for r in valid]), "lat_p50_us": med([r["lat_p50_us"] for r in valid]),
            "lat_p95_us": med([r["lat_p95_us"] for r in valid]), "lat_p99_us": med([r["lat_p99_us"] for r in valid]),
            "lat_p99_9_us": med([r["lat_p99_9_us"] for r in valid]),
            "lat_max_us": max([r["lat_max_us"] for r in valid], default=None),
            "lat_p50_all": [r["lat_p50_us"] for r in valid], "lat_p99_all": [r["lat_p99_us"] for r in valid],
            "total_ops_median": med([r["total_ops"] for r in valid]),
            "actual_duration_s_median": med([r["actual_duration_s"] for r in valid]),
            "termination": sorted({r["termination_reason"] for r in valid if r.get("termination_reason")}),
            "client_cpu_pct": med([r["client_cpu_pct"] for r in valid]), "server_cpu_pct": med([r["server_cpu_pct"] for r in valid]),
            "server_rss_after_populate_mb": med([r["server_rss_after_populate_mb"] for r in valid]),
            "server_rss_peak_mb": med([r["server_rss_peak_mb"] for r in valid]),
            "server_rss_baseline_mb": med([r["server_rss_baseline_mb"] for r in valid]),
            "dataset_digests": sorted({r["dataset_digest"] for r in valid if r.get("dataset_digest")}),
            "config": {k: rs[0][k] for k in ("workload", "read_pct", "clients", "pipeline", "keys", "key_size", "value_size",
                                             "warmup_s", "duration_s")},
        }
    return out


def config_key_of(r):
    return (f"{r['workload']}|c{r['clients']}|p{r['pipeline']}|n{r['keys']}|k{r['key_size']}|v{r['value_size']}"
            f"|w{r['warmup_s']:g}|d{r['duration_s']:g}")


def pct(a, b):
    return None if a is None or not b else 100.0 * (a - b) / b


def verdict(t, ref):
    """Cautious reading of two sets of repetitions; never 'faster' from overlapping data."""
    if t["reps_valid"] == 0 or ref["reps_valid"] == 0:
        return "no valid data"
    if t["reps_valid"] < 2 or ref["reps_valid"] < 2:
        return "no verdict (needs at least 2 valid repetitions per target; 3+ recommended)"
    notes = []
    if t["reps_early_terminated"] != ref["reps_early_terminated"] or t["termination"] != ref["termination"]:
        notes.append("not comparable: runs ended differently")
    if t["reps_valid"] < 3 or ref["reps_valid"] < 3:
        notes.append(f"only {min(t['reps_valid'], ref['reps_valid'])} valid rep(s)")
    if (t["ops_cv_pct"] or 0) > CV_NOISY_PCT or (ref["ops_cv_pct"] or 0) > CV_NOISY_PCT:
        notes.append("noisy")
    if t["ops_min"] > ref["ops_max"]:
        v = "higher throughput in every rep"
    elif t["ops_max"] < ref["ops_min"]:
        v = "lower throughput in every rep"
    else:
        v = "inconclusive (rep ranges overlap)"
    return v + (" [" + "; ".join(notes) + "]" if notes else "")


def compare(agg, reference):
    out = []
    by_cfg = defaultdict(dict)
    for (ck, tg), a in agg.items():
        by_cfg[ck][tg] = a
    for ck, targets in by_cfg.items():
        ref = targets.get(reference)
        if not ref:
            continue
        for tg, a in targets.items():
            if tg == reference:
                continue
            out.append({
                "config_key": ck, "target": tg, "reference": reference,
                "throughput_diff_pct": pct(a["ops_median"], ref["ops_median"]),
                "p50_diff_pct": pct(a["lat_p50_us"], ref["lat_p50_us"]),
                "p95_diff_pct": pct(a["lat_p95_us"], ref["lat_p95_us"]),
                "p99_diff_pct": pct(a["lat_p99_us"], ref["lat_p99_us"]),
                "p99_9_diff_pct": pct(a["lat_p99_9_us"], ref["lat_p99_9_us"]),
                "verdict": verdict(a, ref),
            })
    return out


# ---------------------------------------------------------------------------------- text

def f_ops(x):
    return "-" if x is None else f"{x:,.0f}"


def f_lat(x):
    if x is None:
        return "-"
    return f"{x:,.1f}" if x < 10000 else f"{x:,.0f}"


def f_pct(x):
    return "-" if x is None else f"{x:+.1f}%"


def f_num(x, d=1):
    return "-" if x is None else f"{x:.{d}f}"


def summary_text(meta, rows, agg, comps, reference):
    lines = []
    env = (meta or {}).get("environment", {})
    sysi = env.get("system", {})
    lines.append("=" * 100)
    lines.append(f"ramusbench results  {env.get('date_local', '')}")
    lines.append(f"  machine : {sysi.get('cpu_model', '?')}, {sysi.get('cpu_count_logical', '?')} logical cores, "
                 f"{sysi.get('memory_gib', '?')} GiB, {sysi.get('platform', '?')}")
    if sysi.get("power"):
        lines.append(f"  power   : {sysi['power']}")
    for name, t in env.get("targets", {}).items():
        if t["kind"] == "redis":
            lines.append(f"  {name:<11}: {t['version']}")
        else:
            g = t.get("git", {})
            lines.append(f"  {name:<11}: RamusDB {str(g.get('commit'))[:10]}{'+dirty' if g.get('ramus_sources_dirty') else ''} "
                         f"{t.get('build_mode')} (zig {t.get('zig_version')})")
    b = (meta or {}).get("benchmark", {})
    lines.append(f"  client  : rbench, {env.get('client', {}).get('model', '')}; {env.get('network', '')}")
    lines.append(f"  plan    : {b.get('configs')} configs x {b.get('repetitions')} reps, base seed {b.get('base_seed')}, "
                 f"reference = {reference}")
    lines.append("=" * 100)
    lines.append("Latency is per command (for pipeline depth P>1: the batch round trip, once per command).")
    lines.append("Percentiles/throughput are medians over valid repetitions; 'range' is min..max throughput.")
    lines.append(f"Diff columns are (target - {reference}) / {reference}: for throughput positive = higher; "
                 "for latency negative = lower.")
    lines.append("")

    invalid = [r for r in rows if not r["valid"]]
    by_cfg = defaultdict(dict)
    for (ck, tg), a in agg.items():
        by_cfg[ck][tg] = a
    comp = {(c["config_key"], c["target"]): c for c in comps}
    order = {}
    for r in rows:
        order.setdefault(config_key_of(r), len(order))
    cfgs = sorted(by_cfg, key=lambda k: order[k])
    wl_seen = None
    for ck in cfgs:
        targets = by_cfg[ck]
        c = next(iter(targets.values()))["config"]
        if c["workload"] != wl_seen:
            wl_seen = c["workload"]
            lines.append("-" * 100)
            lines.append(f"WORKLOAD {wl_seen}")
        lines.append(f"\n  clients={c['clients']} pipeline={c['pipeline']} keys={c['keys']:,} key={c['key_size']}B "
                     f"value={c['value_size']}B warmup={c['warmup_s']:g}s measure={c['duration_s']:g}s")
        lines.append(f"    {'target':<11} {'ops/s':>12} {'range':>25} {'cv%':>5} {'avg':>8} {'p50':>8} {'p95':>8} {'p99':>8} "
                     f"{'p99.9':>8} {'max':>9} {'srvCPU%':>8} {'srvRSS MB':>9} {'cliCPU%':>8} {'ok/reps':>7}")
        names = sorted(targets, key=lambda t: (t != reference, t))
        for tg in names:
            a = targets[tg]
            rng = f"{f_ops(a['ops_min'])}..{f_ops(a['ops_max'])}" if a["ops_min"] is not None else "-"
            flag = ""
            if a["reps_early_terminated"]:
                flag = f"  early:{','.join(a['termination'])}({f_num(a['actual_duration_s_median'], 2)}s)"
            if a["failed_ops_total"]:
                flag += f"  FAILED_OPS={a['failed_ops_total']}"
            lines.append(f"    {tg:<11} {f_ops(a['ops_median']):>12} {rng:>25} {f_num(a['ops_cv_pct']):>5} {f_lat(a['lat_avg_us']):>8} "
                         f"{f_lat(a['lat_p50_us']):>8} {f_lat(a['lat_p95_us']):>8} {f_lat(a['lat_p99_us']):>8} "
                         f"{f_lat(a['lat_p99_9_us']):>8} {f_lat(a['lat_max_us']):>9} {f_num(a['server_cpu_pct'], 0):>8} "
                         f"{f_num(a['server_rss_peak_mb'], 0):>9} {f_num(a['client_cpu_pct'], 0):>8} "
                         f"{a['reps_valid']}/{a['reps_total']:<5}{flag}")
        for tg in names:
            cp = comp.get((ck, tg))
            if cp:
                lines.append(f"      {tg} vs {reference}: throughput {f_pct(cp['throughput_diff_pct'])}, p50 {f_pct(cp['p50_diff_pct'])}, "
                             f"p99 {f_pct(cp['p99_diff_pct'])}, p99.9 {f_pct(cp['p99_9_diff_pct'])}  -> {cp['verdict']}")
        # warn when the client may be the limit
        cores = (sysi.get("cpu_count_logical") or 1)
        for tg, a in targets.items():
            cc = a.get("client_cpu_pct")
            if cc is not None and cc >= 0.8 * 100 * min(c["clients"], cores):
                lines.append(f"      note: client CPU for {tg} is {cc:.0f}% of one core with {c['clients']} client thread(s) on {cores} cores: "
                             "the load generator may be limiting throughput")
                break
    lines.append("")
    lines.append("=" * 100)
    lines.append(f"runs: {len(rows)} total, {len(rows) - len(invalid)} valid, {len(invalid)} invalid")
    for r in invalid[:20]:
        lines.append(f"  INVALID {r['run_id']}: {r.get('error') or r.get('invalid_reasons')}")
    lines.append("A single configuration is not evidence that one database is faster; look at the ranges and verdicts.")
    return "\n".join(lines)


# ---------------------------------------------------------------------------------- charts

COLORS = {"redis": "#d62728", "ramus-fast": "#1f77b4", "ramus-safe": "#2ca02c"}
EXTRA = ["#9467bd", "#ff7f0e", "#8c564b"]


def human(v):
    if v >= 1e6:
        return f"{v / 1e6:.3g}M"
    if v >= 1e3:
        return f"{v / 1e3:.3g}k"
    return f"{v:.3g}"


def svg_chart(title, xlabel, xlabels, series, ylabel, log=False, width=760, height=400):
    ml, mr, mt, mb_ = 78, 20, 54, 56
    pw, ph = width - ml - mr, height - mt - mb_
    vals = [p for s in series.values() for pt in s if pt for p in pt if p and p > 0]
    if not vals:
        return None
    if log:
        lo, hi = 10 ** math.floor(math.log10(min(vals))), 10 ** math.ceil(math.log10(max(vals)))
        if lo == hi:
            hi = lo * 10
        ticks = [lo * 10 ** i for i in range(int(round(math.log10(hi / lo))) + 1)]

        def ypos(v):
            return mt + ph - ph * (math.log10(max(v, lo)) - math.log10(lo)) / (math.log10(hi) - math.log10(lo))
    else:
        top = max(vals) * 1.08
        step = 10 ** math.floor(math.log10(top / 5))
        for m in (1, 2, 2.5, 5, 10):
            if top / (step * m) <= 6:
                step *= m
                break
        hi = step * math.ceil(top / step)
        ticks = [step * i for i in range(int(round(hi / step)) + 1)]

        def ypos(v):
            return mt + ph - ph * v / hi

    n = len(xlabels)

    def xpos(i):
        return ml + (i + 0.5) * pw / n

    o = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" font-family="Helvetica,Arial,sans-serif" font-size="12">',
         f'<rect width="{width}" height="{height}" fill="white"/>',
         f'<text x="{width / 2}" y="22" text-anchor="middle" font-size="14" font-weight="bold">{html.escape(title)}</text>']
    for t in ticks:
        y = ypos(t)
        o.append(f'<line x1="{ml}" y1="{y:.1f}" x2="{ml + pw}" y2="{y:.1f}" stroke="#e5e5e5"/>')
        o.append(f'<text x="{ml - 6}" y="{y + 4:.1f}" text-anchor="end">{human(t)}</text>')
    o.append(f'<line x1="{ml}" y1="{mt}" x2="{ml}" y2="{mt + ph}" stroke="#444"/>')
    o.append(f'<line x1="{ml}" y1="{mt + ph}" x2="{ml + pw}" y2="{mt + ph}" stroke="#444"/>')
    for i, lab in enumerate(xlabels):
        o.append(f'<text x="{xpos(i):.1f}" y="{mt + ph + 18}" text-anchor="middle">{html.escape(str(lab))}</text>')
    o.append(f'<text x="{ml + pw / 2}" y="{height - 12}" text-anchor="middle">{html.escape(xlabel)}</text>')
    o.append(f'<text transform="translate(16,{mt + ph / 2}) rotate(-90)" text-anchor="middle">{html.escape(ylabel)}</text>')
    extra = iter(EXTRA)
    lx = ml
    for name, pts in series.items():
        color = COLORS.get(name) or next(extra, "#555")
        path = []
        for i, pt in enumerate(pts):
            if not pt:
                continue
            m, lo_v, hi_v = pt
            x, y = xpos(i), ypos(m)
            path.append(f"{x:.1f},{y:.1f}")
            if lo_v is not None and hi_v is not None and hi_v > lo_v:
                o.append(f'<line x1="{x:.1f}" y1="{ypos(lo_v):.1f}" x2="{x:.1f}" y2="{ypos(hi_v):.1f}" stroke="{color}" stroke-width="1.5" opacity="0.6"/>')
                for yy in (ypos(lo_v), ypos(hi_v)):
                    o.append(f'<line x1="{x - 4:.1f}" y1="{yy:.1f}" x2="{x + 4:.1f}" y2="{yy:.1f}" stroke="{color}" stroke-width="1.5" opacity="0.6"/>')
        if len(path) > 1:
            o.append(f'<polyline points="{" ".join(path)}" fill="none" stroke="{color}" stroke-width="2"/>')
        for p in path:
            x, y = p.split(",")
            o.append(f'<circle cx="{x}" cy="{y}" r="3.5" fill="{color}"/>')
        o.append(f'<rect x="{lx}" y="32" width="12" height="12" fill="{color}"/>')
        o.append(f'<text x="{lx + 17}" y="43">{html.escape(name)}</text>')
        lx += 22 + 7 * len(name) + 16
    o.append("</svg>")
    return "\n".join(o)


AXES = [("clients", "clients"), ("pipeline", "pipeline depth"), ("value_size", "value size (bytes)"), ("keys", "dataset keys")]
METRICS = [("ops", "ops_median", "ops_min", "ops_max", "throughput (ops/s, median, bars = min..max)", False),
           ("p50", "lat_p50_us", "min_p50", "max_p50", "p50 latency (us, log scale)", True),
           ("p99", "lat_p99_us", "min_p99", "max_p99", "p99 latency (us, log scale)", True)]


def make_charts(agg, outdir):
    charts = Path(outdir) / "charts"
    charts.mkdir(exist_ok=True)
    for old in charts.glob("*.svg"):
        old.unlink()
    made = []
    for axis, axis_label in AXES:
        groups = defaultdict(dict)
        for (ck, tg), a in agg.items():
            c = a["config"]
            fixed = tuple((k, c[k]) for k in sorted(c) if k != axis)
            groups[fixed].setdefault(c[axis], {})[tg] = a
        for fixed, by_x in groups.items():
            if len(by_x) < 2:
                continue
            xs = sorted(by_x)
            fd = dict(fixed)
            targets = sorted({t for d in by_x.values() for t in d}, key=lambda t: (t != "redis", t))
            for mkey, fmed, _, _, mlabel, log in METRICS:
                series = {}
                for tg in targets:
                    pts = []
                    for x in xs:
                        a = by_x[x].get(tg)
                        if not a or a["reps_valid"] == 0:
                            pts.append(None)
                        elif mkey == "ops":
                            pts.append((a["ops_median"], a["ops_min"], a["ops_max"]))
                        else:
                            allv = a["lat_p50_all"] if mkey == "p50" else a["lat_p99_all"]
                            pts.append((a[fmed], min(allv), max(allv)))
                    series[tg] = pts
                fixed_txt = ", ".join(f"{k}={fd[k]}" for k in ("clients", "pipeline", "value_size", "keys") if k != axis)
                title = f"{fd['workload']}: {mlabel.split(' (')[0]} vs {axis_label}  [{fixed_txt}]"
                svg = svg_chart(title, axis_label, xs, series, mlabel, log=log)
                if not svg:
                    continue
                name = re.sub(r"[^A-Za-z0-9_.=-]+", "_", f"{mkey}__{fd['workload']}__by-{axis}__{fixed_txt}") + ".svg"
                (charts / name).write_text(svg)
                made.append((fd["workload"], axis, mkey, name))
    return made


def write_index(outdir, made, summary):
    charts = Path(outdir) / "charts"
    o = ["<!doctype html><meta charset='utf-8'><title>ramusbench charts</title>",
         "<style>body{font-family:Helvetica,Arial,sans-serif;margin:24px}img{border:1px solid #ddd;margin:6px}pre{background:#f6f6f6;padding:12px;overflow:auto}</style>",
         "<h1>ramusbench charts</h1><p>Points are medians over valid repetitions; bars show min..max. Latency charts use a log scale.</p>"]
    cur = None
    for wl, axis, mkey, name in sorted(made):
        if wl != cur:
            cur = wl
            o.append(f"<h2>{html.escape(wl)}</h2>")
        o.append(f"<img src='{html.escape(name)}' alt='{html.escape(name)}'>")
    o.append("<h2>Summary</h2><pre>" + html.escape(summary) + "</pre>")
    (charts / "index.html").write_text("\n".join(o))


# ---------------------------------------------------------------------------------- driver

def build_report(outdir, reference="redis", quiet=False):
    outdir = Path(outdir)
    runs_path = outdir / "runs.jsonl"
    if not runs_path.exists():
        raise SystemExit(f"{runs_path} not found")
    recs = [json.loads(l) for l in runs_path.read_text().splitlines() if l.strip()]
    meta = json.loads((outdir / "meta.json").read_text()) if (outdir / "meta.json").exists() else {}
    rows = [flatten(r) for r in recs]
    agg = aggregate(rows)
    comps = compare(agg, reference)
    text = summary_text(meta, rows, agg, comps, reference)

    with open(outdir / "results.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=ROW_FIELDS, extrasaction="ignore")
        w.writeheader()
        w.writerows(rows)

    comp = {(c["config_key"], c["target"]): c for c in comps}
    sfields = ["config_key", "workload", "read_pct", "clients", "pipeline", "keys", "key_size", "value_size", "target",
               "reps_total", "reps_valid", "reps_early_terminated", "termination", "failed_ops_total", "ops_median", "ops_min",
               "ops_max", "ops_cv_pct", "lat_avg_us", "lat_p50_us", "lat_p95_us", "lat_p99_us", "lat_p99_9_us", "lat_max_us",
               "actual_duration_s_median", "client_cpu_pct", "server_cpu_pct", "server_rss_baseline_mb",
               "server_rss_after_populate_mb", "server_rss_peak_mb", f"throughput_diff_pct_vs_{reference}",
               f"p50_diff_pct_vs_{reference}", f"p99_diff_pct_vs_{reference}", f"p99_9_diff_pct_vs_{reference}", "verdict"]
    with open(outdir / "summary.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=sfields, extrasaction="ignore")
        w.writeheader()
        for (ck, tg), a in agg.items():
            row = {**a, **a["config"], "termination": ",".join(a["termination"])}
            cp = comp.get((ck, tg))
            if cp:
                row.update({f"throughput_diff_pct_vs_{reference}": cp["throughput_diff_pct"],
                            f"p50_diff_pct_vs_{reference}": cp["p50_diff_pct"], f"p99_diff_pct_vs_{reference}": cp["p99_diff_pct"],
                            f"p99_9_diff_pct_vs_{reference}": cp["p99_9_diff_pct"], "verdict": cp["verdict"]})
            w.writerow(row)

    summary_json = [{k: v for k, v in a.items()} for a in agg.values()]
    (outdir / "results.json").write_text(json.dumps({"meta": meta, "runs": recs, "summary": summary_json,
                                                     "comparisons": comps, "reference": reference}, indent=2))
    (outdir / "summary.txt").write_text(text + "\n")
    made = make_charts(agg, outdir)
    write_index(outdir, made, text)
    if not quiet:
        print(text)
        print(f"\nfiles in {outdir}: results.json results.csv summary.csv summary.txt charts/index.html ({len(made)} charts)")
