#!/usr/bin/env python3
"""Least-squares attribution of the measured ns/write (cow_profile `time`) to the counted events
(cow_profile `counts`). One row per (dist, stage, variant in base|suffix); the counts are averages
over the same write window. Two fits:
  A: ns ~ c0 + c2*(slots copied and retained by copyRetain)
  B: ns ~ c0 + c1*(allocator calls: allocs+frees) + c2*(slots copied) + c3*(release calls)
The events are collinear (a path copy produces all of them together), so B cannot separate
them (it assigns a NEGATIVE cost to allocator calls); only A is reported as a result. See
COW_REPORT.md.   usage: fit_cow_cost.py <counts.txt> <time.txt>"""
import statistics
import sys
from collections import defaultdict

def solve(A, b):
    n = len(b)
    M = [row[:] + [b[i]] for i, row in enumerate(A)]
    for i in range(n):
        p = max(range(i, n), key=lambda r: abs(M[r][i]))
        M[i], M[p] = M[p], M[i]
        for r in range(n):
            if r != i:
                f = M[r][i] / M[i][i]
                M[r] = [x - f * y for x, y in zip(M[r], M[i])]
    return [M[i][n] / M[i][i] for i in range(n)]

cnt = {}
for l in open(sys.argv[1]):
    if l.startswith("R cnt"):
        d = dict(x.split("=") for x in l.split()[2:])
        if d["k"] == "99":
            cnt[(d["dist"], int(d["w0"]), d["variant"])] = {k: float(v) for k, v in d.items() if k not in ("variant", "dist", "op")}
tt = defaultdict(list)
for l in open(sys.argv[2]):
    if l.startswith("R time"):
        d = dict(x.split("=") for x in l.split()[2:])
        tt[(d["dist"], int(d["w0"]), d["variant"])].append(float(d["ns_op"]))

def fit(feats_fn, names):
    X, y, keys = [], [], []
    for k, c in cnt.items():
        if k in tt:
            X.append(feats_fn(c)); y.append(statistics.median(tt[k])); keys.append(k)
    p = len(X[0])
    A = [[sum(r[i] * r[j] for r in X) for j in range(p)] for i in range(p)]
    b = [sum(r[i] * yy for r, yy in zip(X, y)) for i in range(p)]
    coef = solve(A, b)
    pred = [sum(c * f for c, f in zip(coef, r)) for r in X]
    ybar = sum(y) / len(y)
    r2 = 1 - sum((a - q) ** 2 for a, q in zip(y, pred)) / sum((a - ybar) ** 2 for a in y)
    rmse = (sum((a - q) ** 2 for a, q in zip(y, pred)) / len(y)) ** 0.5
    print("rows=%d  ns = " % len(y) + " + ".join(f"{c:.2f}*{n}" for c, n in zip(coef, names)) + f"   R^2={r2:.3f} rmse={rmse:.1f} ns")
    return coef, X, y, keys

print("fit A (reported):")
coef, X, y, keys = fit(lambda c: [1.0, c["slots_copied"]], ["1", "slots_copied"])
print("fit B (collinear, NOT reported):")
fit(lambda c: [1.0, c["allocs"] + c["frees"], c["slots_copied"], c["release_node"] + c["release_entry"]], ["1", "alloc+free", "slots_copied", "releases"])
print("\n| dist | W0 | variant | measured ns | fit A ns | slots copied/write |\n|---|---|---|---|---|---|")
for k, r, yy in zip(keys, X, y):
    if k[0] == "uniform" and k[1] in (0, 1000, 10000, 100000, 300000, 1000000):
        print(f"| {k[0]} | {k[1]} | {k[2]} | {yy:.0f} | {coef[0] + coef[1] * r[1]:.0f} | {r[1]:.1f} |")
