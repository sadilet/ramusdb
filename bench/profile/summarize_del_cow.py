#!/usr/bin/env python3
"""Summarizes a del_cow_bench.sh run directory (Phase 6.4): timing medians (min-max over repetitions),
exact per-DEL counts of base vs suffix (overall, by exclusive-prefix depth k, by collapse), the audit
(identical contents, untouched other branch, identical live bytes), selftest lines, and by-class times.

usage: summarize_del_cow.py <run-dir>
"""
import statistics
import sys
from collections import defaultdict
from pathlib import Path

run = Path(sys.argv[1])


def records(path, kind):
    if not path.exists():
        return []
    out = []
    for line in path.open():
        if line.startswith(f"R {kind} "):
            out.append(dict(x.split("=", 1) for x in line.split()[2:] if "=" in x))
    return out


def med(xs):
    return statistics.median(xs)


ORDER = ["solo", "solo_exp", "prod", "base", "suffix"]


def time_tables(fname):
    rows = defaultdict(list)
    for d in records(run / fname, "time"):
        rows[(d["dist"], d["warm"], d["op"], int(d["n"]), int(d["w0"]), int(d["m"]), d["variant"])].append(d)
    if not rows:
        return
    print(f"\n## {fname}")
    for cell in sorted({k[:4] for k in rows}):
        dist, warm, op, n = cell
        print(f"\n### n={n} dist={dist} warm={warm} op={op}: ns per DEL, median of reps (min-max)\n")
        print("| W0 (M) | " + " | ".join(ORDER) + " | base/suffix | prod/suffix | suffix/solo |")
        print("|---|" + "---|" * (len(ORDER) + 3))
        stages = sorted({(k[4], k[5]) for k in rows if k[:4] == cell})
        for w0, m in stages:
            cells, mid = [], {}
            for v in ORDER:
                rs = rows.get(cell + (w0, m, v))
                if not rs:
                    cells.append("-")
                    continue
                ns = [float(r["ns_op"]) for r in rs]
                mid[v] = med(ns)
                cells.append(f"{mid[v]:.0f} ({min(ns):.0f}-{max(ns):.0f})")
            ratio = lambda a, b: f"{mid[a] / mid[b]:.2f}x" if a in mid and b in mid else "-"
            print(f"| {w0} ({m}) | " + " | ".join(cells) + f" | {ratio('base', 'suffix')} | {ratio('prod', 'suffix')} | {ratio('suffix', 'solo')} |")
        print("\n| W0 | variant | allocs/DEL | bytes/DEL | frees/DEL | freed B/DEL | net B/DEL | in-place share |\n|---|---|---|---|---|---|---|---|")
        for w0, m in stages:
            for v in ORDER:
                rs = rows.get(cell + (w0, m, v))
                if not rs:
                    continue
                f = lambda k: med(float(r[k]) for r in rs)
                print(f"| {w0} | {v} | {f('allocs'):.2f} | {f('bytes'):.0f} | {f('frees'):.2f} | {f('freed'):.0f} | {f('bytes') - f('freed'):.0f} | {f('in_place'):.3f} |")


CNT_COLS = ["slots_copied", "retain_node", "retain_entry", "release_node", "release_entry", "tables_alloc", "allocs", "alloc_bytes", "frees", "freed_bytes", "hashes"]


def count_tables(fname):
    cnts = records(run / fname, "cnt")
    if not cnts:
        return
    print(f"\n## {fname}")
    by = defaultdict(dict)
    for d in cnts:
        by[(d["dist"], d["warm"], d["op"], int(d["n"]), int(d["w0"]), int(d["m"]), d["group"])][d["variant"]] = d
    cells = sorted({k[:6] for k in by})
    print("\n### per DEL, whole window (base -> suffix)\n")
    print("| dist warm op n | W0 (M) | " + " | ".join(CNT_COLS) + " |")
    print("|---|---|" + "---|" * len(CNT_COLS))
    for c in cells:
        g = by.get(c + ("all",), {})
        if "base" not in g or "suffix" not in g:
            continue
        vals = [f"{float(g['base'][k]):.2f} -> {float(g['suffix'][k]):.2f}" for k in CNT_COLS]
        print(f"| {c[0]} {c[1]} {c[2]} {c[3]} | {c[4]} ({c[5]}) | " + " | ".join(vals) + " |")
    print("\n### by group (k = leading exclusive tables, c = tables vanishing by collapse): share, then base -> suffix\n")
    print("| cell | group | share | slots_copied | release_node | allocs | bytes | frees |\n|---|---|---|---|---|---|---|---|")
    for c in cells:
        groups = sorted({k[6] for k in by if k[:6] == c and k[6] != "all"}, key=lambda s: (s[0], s))
        for grp in groups:
            g = by[c + (grp,)]
            if "base" not in g or "suffix" not in g:
                continue
            b, s = g["base"], g["suffix"]
            fmt = lambda k: f"{float(b[k]):.1f} -> {float(s[k]):.1f}"
            print(f"| {c[0]} {c[1]} {c[2]} W0={c[4]} | {grp} | {float(b['share']):.3f} | {fmt('slots_copied')} | {fmt('release_node')} | {fmt('allocs')} | {fmt('alloc_bytes')} | {fmt('frees')} |")
    print("\n### outcomes of the experiment and audit\n")
    outs = defaultdict(dict)
    for d in records(run / fname, "outcome"):
        outs[(d["dist"], d["warm"], d["op"], d["n"], d["w0"])][d["variant"]] = d
    aud = defaultdict(dict)
    for d in records(run / fname, "audit"):
        aud[(d["dist"], d["warm"], d["op"], d["n"], d["w0"])][d["variant"]] = d
    print("| cell | W0 | in place | COW | exp node | exp entry | exp climb | exp miss | exp empty | net live B/DEL | digest w equal | other digest | live bytes equal |\n|---|---|---|---|---|---|---|---|---|---|---|---|---|")
    for k in sorted(outs, key=lambda k: (k[:4], int(k[4]))):
        s = outs[k].get("suffix")
        b = outs[k].get("base")
        a = aud.get(k, {})
        if not s or not b:
            continue
        eq = a.get("base", {}).get("digest_w") == a.get("suffix", {}).get("digest_w")
        leq = a.get("base", {}).get("live_bytes") == a.get("suffix", {}).get("live_bytes")
        others = {x.get("digest_other") for x in a.values()}
        print(f"| {k[0]} {k[1]} {k[2]} n={k[3]} | {k[4]} | {s['in_place_deletes']}+{s['in_place_misses']} | {s['fallbacks']} | {s['exp_node']} | {s['exp_entry']} | {s['exp_climb']} | {s['exp_miss']} | {s['exp_empty']} | {b['live_delta_per_op']} / {s['live_delta_per_op']} | {eq} | {','.join(sorted(others))} | {leq} |")
    paths = records(run / fname, "path")
    if paths:
        print("\n### path shape of the window keys (base, before the window)\n")
        print("| cell | W0 | level | reach | slots | private |\n|---|---|---|---|---|---|")
        for d in paths:
            print(f"| {d['dist']} {d['warm']} {d['op']} n={d['n']} | {d['w0']} | {d['lvl']} | {d['reach']} | {d['slots']} | {d['private']} |")
    for kind in ["kdist", "sdist", "cdist"]:
        rs = records(run / fname, kind)
        if rs:
            print(f"\n### {kind}\n")
            for d in rs:
                rest = " ".join(f"{k}={v}" for k, v in d.items() if k not in ("variant", "dist", "warm", "op", "n", "w0", "m"))
                print(f"- {d['dist']} {d['warm']} {d['op']} n={d['n']} W0={d['w0']}: {rest}")


def bykt_table(fname):
    rs = records(run / fname, "bykt")
    if not rs:
        return
    print(f"\n## {fname}: mean ns per DEL by class (mean of the per-rep means; clock pair subtracted)\n")
    acc = defaultdict(list)
    share = {}
    for d in rs:
        key = (int(d["w0"]), int(d["k"]), d["in_place"], d["collapse"], d["variant"])
        acc[key].append(float(d["mean_ns"]))
        share[key[:4]] = float(d["share"])
    print("| W0 | k | in place | collapse | share | base | suffix |\n|---|---|---|---|---|---|---|")
    for key in sorted({k[:4] for k in acc}):
        b = acc.get(key + ("base",))
        s = acc.get(key + ("suffix",))
        print(f"| {key[0]} | {key[1]} | {key[2]} | {key[3]} | {share[key]:.4f} | {statistics.mean(b):.0f} | {statistics.mean(s):.0f} |" if b and s else "")


for line in (run / "selftest.txt").open() if (run / "selftest.txt").exists() else []:
    if line.startswith("R "):
        print(line.rstrip())
for f in ["time.txt", "time_100k.txt", "time_wdel.txt", "time_miss.txt", "time_batch100k.txt", "time_drain1m.txt"]:
    time_tables(f)
for f in ["counts.txt", "counts_100k.txt", "counts_wdel.txt", "counts_miss.txt", "counts_drain1m.txt"]:
    count_tables(f)
bykt_table("bykt.txt")


def fit():
    """Least squares ns/DEL = a + b * slots copied/DEL over the (dist, W0, base|suffix) cells of
    time.txt and counts.txt (as fit_cow_cost.py does for SET). Regressors other than slots move
    together with it, so only this one-regressor fit is reported."""
    ns = defaultdict(list)
    for d in records(run / "time.txt", "time"):
        ns[(d["dist"], d["n"], d["w0"], d["variant"])].append(float(d["ns_op"]))
    pts = []
    for d in records(run / "counts.txt", "cnt"):
        k = (d["dist"], d["n"], d["w0"], d["variant"])
        if d["group"] == "all" and ns.get(k):
            pts.append((float(d["slots_copied"]), med(ns[k])))
    if len(pts) < 3:
        return
    x, y = [p[0] for p in pts], [p[1] for p in pts]
    mx, my = statistics.mean(x), statistics.mean(y)
    b = sum((u - mx) * (v - my) for u, v in zip(x, y)) / sum((u - mx) ** 2 for u in x)
    a = my - b * mx
    ss = sum((v - (a + b * u)) ** 2 for u, v in zip(x, y))
    tot = sum((v - my) ** 2 for v in y)
    print(f"\n## cost fit\n\nns/DEL = {a:.1f} + {b:.2f} x slots copied/DEL  (R^2 = {1 - ss / tot:.3f}, rmse {(ss / len(x)) ** 0.5:.1f} ns, {len(x)} cells)")


fit()
