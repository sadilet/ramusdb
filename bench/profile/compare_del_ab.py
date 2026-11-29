#!/usr/bin/env python3
"""Before/after tables of production `Engine.del` from del_cow_profile `time` records (Phase 6.4b).

usage: compare_del_ab.py <dir> [base_prefix=base] [new_prefix=new]

<dir> holds one sub-directory per pass (base1, base2, new1, new2, ...; see
results/delcow/phase64b/run_ab.sh). For every file, cell and arm, a side's value is the median over all
repetitions of all its passes; "runs" is the min-max of the per-pass medians. Allocations, bytes and
frees are exact and must be identical between passes of one side. Arms:
  prod       Engine.del on a fork (`dev`), `main` alive: the optimized path
  prod_solo  Engine.del, no fork: the exclusive path (hard gate)
  base, suffix  the generated copies (same code in both binaries): noise control
"""
import statistics
import sys
from collections import defaultdict
from pathlib import Path

root = Path(sys.argv[1])
bp = sys.argv[2] if len(sys.argv) > 2 else "base"
np_ = sys.argv[3] if len(sys.argv) > 3 else "new"
passes = {bp: sorted(p for p in root.iterdir() if p.is_dir() and p.name.startswith(bp) and p.name[len(bp):].isdigit()),
          np_: sorted(p for p in root.iterdir() if p.is_dir() and p.name.startswith(np_) and p.name[len(np_):].isdigit())}


def records(path):
    if not path.exists():
        return []
    return [dict(x.split("=", 1) for x in line.split()[2:]) for line in path.open() if line.startswith("R time ")]


files = sorted({f.name for side in passes.values() for p in side for f in p.glob("time*.txt")})
print(f"# Engine.del before/after: {bp} = {', '.join(p.name for p in passes[bp])}; {np_} = {', '.join(p.name for p in passes[np_])}\n")
for fname in files:
    data = defaultdict(lambda: defaultdict(list))  # (cell, variant) -> side -> [(pass, rec)]
    for side, plist in passes.items():
        for p in plist:
            for d in records(p / fname):
                cell = (d["dist"], d["warm"], d["op"], int(d["n"]), int(d["w0"]), int(d["m"]))
                data[(cell, d["variant"])][side].append((p.name, d))
    if not data:
        continue
    print(f"## {fname}\n")
    print("| cell (dist warm op n) | W0 (M) | arm | before ns (runs) | after ns (runs) | speedup | before allocs / B / frees | after allocs / B / frees | exact equal across passes |")
    print("|---|---|---|---|---|---|---|---|---|")
    for key in sorted(data, key=lambda k: (k[0][:4], k[0][4], ["prod_solo", "prod", "base", "suffix"].index(k[1]) if k[1] in ("prod_solo", "prod", "base", "suffix") else 9)):
        cell, v = key
        cols = []
        meds = {}
        exact = True
        for side in (bp, np_):
            recs = data[key].get(side, [])
            if not recs:
                cols += ["-", "-"]
                continue
            ns = [float(d["ns_op"]) for _, d in recs]
            per = defaultdict(list)
            for pn, d in recs:
                per[pn].append(float(d["ns_op"]))
            pm = [statistics.median(x) for x in per.values()]
            meds[side] = statistics.median(ns)
            cols.append(f"{meds[side]:.0f} ({min(pm):.0f}-{max(pm):.0f})")
            ab = {(d["allocs"], d["bytes"], d["frees"]) for _, d in recs}
            exact &= len(ab) == 1
            a = recs[0][1]
            cols.append(f"{float(a['allocs']):.2f} / {float(a['bytes']):.0f} / {float(a['frees']):.2f}")
        sp = f"{meds[bp] / meds[np_]:.2f}x" if bp in meds and np_ in meds else "-"
        print(f"| {cell[0]} {cell[1]} {cell[2]} {cell[3]} | {cell[4]} ({cell[5]}) | {v} | {cols[0]} | {cols[2] if len(cols) > 2 else '-'} | {sp} | {cols[1]} | {cols[3] if len(cols) > 3 else '-'} | {exact} |")
    print()
