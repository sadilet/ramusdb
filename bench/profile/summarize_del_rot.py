#!/usr/bin/env python3
"""Exclusive-DEL gate of Phase 6.4b: median (IQR, min-max) of Engine.del (unforked, or `fork w0=` cells) per binary and cell
from results/delcow/phase64b/rot/rot.txt (rot_excl.sh). usage: summarize_del_rot.py <rot.txt>"""
import statistics
import sys
from collections import defaultdict

rows = defaultdict(list)
for line in open(sys.argv[1]):
    if line.startswith("R time "):
        d = dict(x.split("=", 1) for x in line.split()[2:])
        rows[(d["n"], d["dist"], d["op"] + ("" if d["variant"] == "prod_solo" else f' fork w0={d["w0"]}'), d["bin"])].append(float(d["ns_op"]))
print("| cell (n dist op) | binary | runs | median ns | IQR | min-max | vs base |\n|---|---|---|---|---|---|---|")
for cell in sorted({k[:3] for k in rows}):
    base = statistics.median(rows[cell + ("base",)])
    for b in ("base", "new", "ctl", "probe"):
        if not rows.get(cell + (b,)):
            continue
        v = sorted(rows[cell + (b,)])
        q = statistics.quantiles(v, n=4)
        print(f"| {' '.join(cell)} | {b} | {len(v)} | {statistics.median(v):.1f} | {q[0]:.1f}-{q[2]:.1f} | {v[0]:.1f}-{v[-1]:.1f} | {statistics.median(v) / base:.3f} |")
