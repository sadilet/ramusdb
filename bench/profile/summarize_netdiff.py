#!/usr/bin/env python3
"""Summarizes a netdiff_bench.sh run (Phase 7a) into Markdown tables.  usage: summarize_netdiff.py <dir>"""
import statistics as st
import sys
from collections import defaultdict
from pathlib import Path

D = Path(sys.argv[1])


def recs(name, kind):
    p = D / name
    if not p.exists():
        return []
    out = []
    for line in p.read_text().splitlines():
        if not line.startswith("R " + kind + " ") and line != "R " + kind:
            continue
        f = {}
        parts = line.split()[2:]
        if parts and "=" not in parts[0]:
            f["label"] = parts[0]
            parts = parts[1:]
        for kv in parts:
            k, _, v = kv.partition("=")
            f[k] = v
        out.append(f)
    return out


def us(ns):
    ns = float(ns)
    if ns < 1000:
        return f"{ns:.0f} ns"
    if ns < 1e6:
        return f"{ns/1e3:.1f} µs"
    return f"{ns/1e6:.2f} ms"


def mb(b):
    return f"{int(b)/1e6:.2f}"


# --- selftest ---------------------------------------------------------------------------
print("## Selftest\n")
for r in recs("selftest.txt", "selftest_directed"):
    print(f"- directed, hash {r['hash']}: ok")
for r in recs("selftest.txt", "selftest_cov"):
    print(f"- {r['part']}: " + ", ".join(f"{k}={v}" for k, v in r.items() if k != "part"))
print()

# --- DIFF timing ------------------------------------------------------------------------
def diff_tables(fname, title):
    t = recs(fname, "difftime")
    w = recs(fname, "diffwork")
    if not t:
        return
    print(f"## {title}\n")
    by = defaultdict(dict)
    order = []
    for r in t:
        key = (r["label"], int(r["n"]), r["scen"])
        if key not in order:
            order.append(key)
        by[key][(r["variant"], r["cold"])] = r
    work = {(r["label"], int(r["n"]), r["scen"], r["variant"]): r for r in w}
    variants = sorted({v for d in by.values() for (v, _) in d})
    for cold in ("1", "0"):
        print(f"### {'cold' if cold == '1' else 'warm'} (median)\n")
        hdr = "| set | n | scenario | changes | " + " | ".join(variants) + " | b2/b0 | " + ("b3/b0 |" if "b3" in variants else "")
        print(hdr)
        print("|" + "---|" * (hdr.count("|") - 1))
        for key in order:
            d = by[key]
            if ("b0", cold) not in d:
                continue
            ch = d[("b0", cold)]["changes"]
            cells = [us(d[(v, cold)]["ns_med"]) if (v, cold) in d else "" for v in variants]
            b0 = max(float(d[("b0", cold)]["ns_med"]), 1)
            r2 = f"{float(d[('b2', cold)]['ns_med'])/b0:,.1f}x" if ("b2", cold) in d else ""
            r3 = (f"{float(d[('b3', cold)]['ns_med'])/b0:,.1f}x |" if ("b3", cold) in d else " |") if "b3" in variants else ""
            print(f"| {key[0]} | {key[1]:,} | {key[2]} | {int(ch):,} | " + " | ".join(cells) + f" | {r2} | {r3}")
        print()
    print("### work (b0 vs b2) and allocations during DIFF\n")
    print("| set | n | scenario | b0 table pairs | b0 slots | b0 entry pairs | b0 value bytes | b2 table pairs | b2 entry pairs | allocs (b0, b2) |")
    print("|---|---|---|---:|---:|---:|---:|---:|---:|---|")
    for key in order:
        a = work.get(key + ("b0",))
        b = work.get(key + ("b2",))
        if not a or not b:
            continue
        print(f"| {key[0]} | {key[1]:,} | {key[2]} | {int(a['table_pairs']):,} | {int(a['slots']):,} | {int(a['entry_pairs']):,} | {int(a['value_bytes']):,} | {int(b['table_pairs']):,} | {int(b['entry_pairs']):,} | {a['allocs']}+{a['index_allocs']}, {b['allocs']}+{b['index_allocs']} |")
    print()
    lim = recs(fname, "difflimit")
    if lim:
        print("### LIMIT (cold, median)\n")
        print("| n | scenario | limit | reported | more | time |")
        print("|---|---|---:|---:|---|---:|")
        for r in lim:
            print(f"| {int(r['n']):,} | {r['scen']} | {int(r['limit']):,} | {int(r['reported']):,} | {r['more']} | {us(r['ns_med'])} |")
        print()


diff_tables("diff.txt", "DIFF latency: 100k and 1M keys")
diff_tables("diff_10m.txt", "DIFF latency: 10M keys")
diff_tables("diffcol.txt", "DIFF latency: collision-heavy hashes")

# --- memory -----------------------------------------------------------------------------
print("## Memory retention (bytes, exact)\n")
ctl = {(r["scen"], r["step"]): r for r in recs("mem_ctl.txt", "mem")}
org = recs("mem_origin.txt", "mem")
print("| scenario | step | branches | live ctl (MB) | live origin (MB) | origin − ctl (MB) | pinned only by origins (MB) | M2 equal | reach = live |")
print("|---|---|---:|---:|---:|---:|---:|---|---|")
m2_ok = True
for r in org:
    c = ctl.get((r["scen"], r["step"]))
    if c is None:
        continue
    delta = int(r["live"]) - int(c["live"])
    pinned = int(r["pinned_by_origins"])
    eq = delta == pinned
    m2_ok &= eq
    print(f"| {r['scen']} | {r['step']} | {r['branches']} | {mb(c['live'])} | {mb(r['live'])} | {delta/1e6:.2f} | {pinned/1e6:.2f} | {'yes' if eq else '**NO**'} | {r['live_matches_reach']}/{c['live_matches_reach']} |")
print(f"\nM2 (origin − ctl == census-pinned) in every row: {'yes' if m2_ok else 'NO'}\n")

# --- fork cost --------------------------------------------------------------------------
fc = defaultdict(list)
for r in recs("forkcost.txt", "forkcost"):
    fc[r["eng"]].append(float(r["ns_per_pair_med"]))
if fc:
    print("## BRANCH + DELBRANCH pair (1M keys)\n")
    print("| engine | runs | ns per pair (median of runs) |")
    print("|---|---:|---:|")
    for e, xs in fc.items():
        print(f"| {e} | {len(xs)} | {st.median(xs):.1f} |")
    print()

# --- write path -------------------------------------------------------------------------
for op in ("update", "delete"):
    rows = recs(f"write_{op}.txt", "win")
    if not rows:
        continue
    g = defaultdict(list)
    meta = {}
    for r in rows:
        k = (r["arm"], int(r["lo"]), int(r["hi"]), r["eng"])
        g[k].append(float(r["ns_op"]))
        meta.setdefault(k, []).append((r["allocs_op"], r["bytes_op"], r["inplace_pct"]))
    print(f"## Write path: {op} (ns/op median over processes; allocs, bytes and in-place % per engine)\n")
    print("| arm | window | prod | ctl | origin | prod/ctl | origin/ctl | allocs ctl → origin | bytes ctl → origin | in-place % ctl → origin | counts identical |")
    print("|---|---|---:|---:|---:|---:|---:|---|---|---|---|")
    arms = []
    for (arm, lo, hi, e) in g:
        if (arm, lo, hi) not in arms:
            arms.append((arm, lo, hi))
    for arm, lo, hi in arms:
        def m(e):
            xs = g.get((arm, lo, hi, e))
            return st.median(xs) if xs else float("nan")
        p, c, o = m("prod"), m("ctl"), m("origin")
        mc = meta.get((arm, lo, hi, "ctl"), [("?", "?", "?")])[0]
        mo = meta.get((arm, lo, hi, "origin"), [("?", "?", "?")])[0]
        ident = "yes" if mc == mo else "no"
        print(f"| {arm} | {lo:,}-{hi:,} | {p:.1f} | {c:.1f} | {o:.1f} | {p/c:.3f} | {o/c:.3f} | {mc[0]} → {mo[0]} | {mc[1]} → {mo[1]} | {mc[2]} → {mo[2]} | {ident} |")
    print()
