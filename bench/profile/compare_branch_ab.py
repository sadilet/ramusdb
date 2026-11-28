#!/usr/bin/env python3
"""Before/after comparison of two sets of branch_bench.sh runs (Phase 6.3b).

    python3 bench/profile/compare_branch_ab.py <out.md> base=<dir>[,<dir>...] new=<dir>[,<dir>...]

Each <dir> is one `branch_bench.sh all` output. For every (file, dist, arm, window) the timing is
the median over all repetitions of all runs of a side; `runs` gives the range of the per-run
medians (so the run-to-run noise is visible), counts and bytes are exact. Python standard library
only. Reuses the record parser of summarize_branch.py.
"""
import os
import statistics
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from summarize_branch import parse  # noqa: E402

med = statistics.median


def load(dirs, name):
    out = []
    for d in dirs:
        out.append(parse(os.path.join(d, name)))
    return out  # list per run of records


def window_table(label, base_runs, new_runs, arm, dist, out):
    """ns / bytes / allocs / in-place, base vs new, per window."""

    def collect(runs):
        by = {}
        for ri, recs in enumerate(runs):
            for r in recs:
                if r["kind"] == "win" and r["arm"] == arm and r["dist"] == dist:
                    by.setdefault((r["lo"], r["hi"]), {}).setdefault(ri, []).append(r)
        return by

    b, n = collect(base_runs), collect(new_runs)
    keys = sorted(set(b) & set(n))
    if not keys:
        return
    out.append(f"### {label}: arm `{arm}`, {dist}\n")
    out.append(
        "| writes | base ns | new ns | base/new | runs base (min-max) | runs new (min-max) | "
        "base B/w | new B/w | base allocs | new allocs | base in place | new in place |"
    )
    out.append("|---|---:|---:|---:|---|---|---:|---:|---:|---:|---:|---:|")
    for k in keys:
        def side(by):
            allr = [r for rs in by[k].values() for r in rs]
            per_run = [med([r["ns_op"] for r in rs]) for rs in by[k].values()]
            tot = allr[0]["hi"] - allr[0]["lo"]
            return (
                med([r["ns_op"] for r in allr]),
                min(per_run),
                max(per_run),
                med([r["bytes_op"] for r in allr]),
                med([r["allocs_op"] for r in allr]),
                100.0 * med([r["inplace"] for r in allr]) / tot,
            )

        sb, sn = side(b), side(n)
        hi = k[1]
        lo = k[0]
        fmt = lambda x: f"{x // 1000}k" if x < 1_000_000 and x >= 1000 else (f"{x // 1_000_000}M" if x >= 1_000_000 else str(x))
        out.append(
            f"| {fmt(lo)}-{fmt(hi)} | {sb[0]:.0f} | {sn[0]:.0f} | {sb[0] / sn[0]:.2f}x | "
            f"{sb[1]:.0f}-{sb[2]:.0f} | {sn[1]:.0f}-{sn[2]:.0f} | {sb[3]:.0f} | {sn[3]:.0f} | "
            f"{sb[4]:.2f} | {sn[4]:.2f} | {sb[5]:.1f}% | {sn[5]:.1f}% |"
        )
    out.append("")


def whole_run(label, base_runs, new_runs, arm, dist, out):
    """Weighted mean over the whole 0-1M run (sum of ns_op * writes / total writes), per run."""

    def per_run(runs):
        vals = []
        for recs in runs:
            reps = {}
            for r in recs:
                if r["kind"] == "win" and r["arm"] == arm and r["dist"] == dist:
                    reps.setdefault(r["rep"], []).append(r)
            for rr in reps.values():
                w = [(r["hi"] - r["lo"]) for r in rr]
                tot = sum(w)
                vals.append(
                    (
                        sum(r["ns_op"] * x for r, x in zip(rr, w)) / tot,
                        sum(r["bytes_op"] * x for r, x in zip(rr, w)) / tot,
                        sum(r["allocs_op"] * x for r, x in zip(rr, w)) / tot,
                        sum(r["inplace"] for r in rr) / tot * 100,
                    )
                )
        return vals

    b, n = per_run(base_runs), per_run(new_runs)
    if not b or not n:
        return
    mb = [med([v[i] for v in b]) for i in range(4)]
    mn = [med([v[i] for v in n]) for i in range(4)]
    rb = (min(v[0] for v in b), max(v[0] for v in b))
    rn = (min(v[0] for v in n), max(v[0] for v in n))
    out.append(
        f"| {label} | {arm} | {dist} | {mb[0]:.0f} ({rb[0]:.0f}-{rb[1]:.0f}) | {mn[0]:.0f} ({rn[0]:.0f}-{rn[1]:.0f}) | "
        f"{mb[0] / mn[0]:.2f}x | {mb[1]:.0f} | {mn[1]:.0f} | {mb[2]:.2f} | {mn[2]:.2f} | {mb[3]:.1f}% | {mn[3]:.1f}% |"
    )


def mem_table(label, base_runs, new_runs, out):
    def collect(runs):
        by = {}
        for recs in runs:
            for r in recs:
                if r["kind"] == "mem" and r["arm"] in ("fork",):
                    by.setdefault((r["dist"], r["at"]), []).append(r)
        return by

    b, n = collect(base_runs), collect(new_runs)
    keys = sorted(set(b) & set(n))
    if not keys:
        return
    out.append(f"### {label}: memory of the diverging fork (index live bytes above the size before the fork)\n")
    out.append("| dist | writes | base live_idx | new live_idx | new/base | base malloc live | new malloc live | base all_matches_live | new all_matches_live |")
    out.append("|---|---:|---:|---:|---:|---:|---:|---:|---:|")
    for k in keys:
        lb = med([r["live_idx"] for r in b[k]])
        ln = med([r["live_idx"] for r in n[k]])
        mb_ = med([r["mal_live"] for r in b[k]])
        mn_ = med([r["mal_live"] for r in n[k]])
        out.append(
            f"| {k[0]} | {k[1]:,} | {lb:,.0f} | {ln:,.0f} | {ln / lb:.4f} | {mb_:,.0f} | {mn_:,.0f} | "
            f"{min(r['all_matches_live'] for r in b[k])} | {min(r['all_matches_live'] for r in n[k])} |"
        )
    out.append("")


def discard_table(base_dirs, new_dirs, out):
    out.append("### Discard of a diverged branch (time pass, median over reps and runs)\n")
    out.append("| who | writes | base ns | new ns | base frees | new frees | base freed B | new freed B | base back_to_base | new back_to_base |")
    out.append("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
    for who in ("dev", "main"):
        b = load(base_dirs, f"discard-{who}.txt")
        n = load(new_dirs, f"discard-{who}.txt")
        ws = sorted({r["w"] for recs in b for r in recs if r["kind"] == "dsc" and r["pass"] == "time"})
        for w in ws:
            def side(runs):
                rs = [r for recs in runs for r in recs if r["kind"] == "dsc" and r["pass"] == "time" and r["w"] == w]
                return med([r["ns"] for r in rs]), med([r["frees"] for r in rs]), med([r["freed_idx"] for r in rs]), min(r["back_to_base"] for r in rs)

            sb, sn = side(b), side(n)
            out.append(
                f"| {who} | {w:,} | {sb[0]:,.0f} | {sn[0]:,.0f} | {sb[1]:,.0f} | {sn[1]:,.0f} | {sb[2]:,.0f} | {sn[2]:,.0f} | {sb[3]} | {sn[3]} |"
            )
    out.append("")


def main():
    if len(sys.argv) != 4:
        print(__doc__)
        sys.exit(2)
    outp = sys.argv[1]
    sides = {}
    for a in sys.argv[2:]:
        k, _, v = a.partition("=")
        sides[k] = v.split(",")
    bd, nd = sides["base"], sides["new"]
    out = ["# Phase 6.3b: integrated shared-suffix SET, before (base) and after (new)\n"]
    out.append(f"base runs: {', '.join(bd)}; new runs: {', '.join(nd)} (order of execution: new1, base1, base2, new2).\n")

    out.append("## Whole 1M-write run (weighted over the 9 windows, median over reps and runs; range of the per-rep values in brackets)\n")
    out.append("| file | arm | dist | base ns | new ns | base/new | base B/w | new B/w | base allocs | new allocs | base in place | new in place |")
    out.append("|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
    for fname, label in (("diverge.txt", "update"), ("insert.txt", "insert")):
        b, n = load(bd, fname), load(nd, fname)
        for dist in ("uniform", "zipf"):
            for arm in ("base", "fork", "forkmain", "drop"):
                whole_run(label, b, n, arm, dist, out)
    out.append("")

    for fname, label in (("diverge.txt", "update of existing keys"), ("insert.txt", "insert of new keys")):
        b, n = load(bd, fname), load(nd, fname)
        for dist in ("uniform", "zipf"):
            for arm in ("fork", "forkmain", "base"):
                window_table(label, b, n, arm, dist, out)
        mem_table(label, b, n, out)
    discard_table(bd, nd, out)
    open(outp, "w").write("\n".join(out) + "\n")
    print(f"wrote {outp}")


main()
