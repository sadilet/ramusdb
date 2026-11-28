#!/usr/bin/env python3
"""Summarizes the `R time` records of cow_profile (Phase 6.3): median ns/op over repetitions,
with the min..max spread, per distribution, stage and variant.   usage: summarize_cow.py <time.txt>"""
import statistics
import sys
from collections import defaultdict

rows = defaultdict(list)
meta = {}
for line in open(sys.argv[1]):
    if not line.startswith("R time"):
        continue
    d = dict(x.split("=") for x in line.split()[2:])
    key = (d["dist"], d["op"], int(d["w0"]), d["variant"])
    rows[key].append(d)
    meta[key[:3]] = int(d["m"])

order = ["solo", "prod", "base", "suffix", "base_pf", "suffix_pf"]
for dist, op in sorted({(k[0], k[1]) for k in rows}):
    print(f"\n### {dist} {op}: ns per write (median of reps; min-max), allocs/op, bytes/op, in-place share\n")
    stages = sorted({k[2] for k in rows if k[0] == dist and k[1] == op})
    print("| W0 (window M) | " + " | ".join(order) + " |")
    print("|---|" + "---|" * len(order))
    for w0 in stages:
        cells = []
        for v in order:
            rs = rows.get((dist, op, w0, v))
            if not rs:
                cells.append("-")
                continue
            ns = [float(r["ns_op"]) for r in rs]
            cells.append(f"{statistics.median(ns):.0f} ({min(ns):.0f}-{max(ns):.0f})")
        print(f"| {w0} ({meta[(dist, op, w0)]}) | " + " | ".join(cells) + " |")
    print("\n| W0 | variant | allocs/op | bytes/op | in-place share | COW share |\n|---|---|---|---|---|---|")
    for w0 in stages:
        for v in ["base", "suffix"]:
            rs = rows.get((dist, op, w0, v))
            if not rs:
                continue
            f = lambda k: statistics.median(float(r[k]) for r in rs)
            print(f"| {w0} | {v} | {f('allocs'):.2f} | {f('bytes'):.0f} | {f('in_place'):.3f} | {f('fallbacks'):.3f} |")
