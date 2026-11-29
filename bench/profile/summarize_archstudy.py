#!/usr/bin/env python3
"""Summarizes an archstudy_bench.sh run (Phase 7 architecture study).  usage: summarize_archstudy.py <dir>"""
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
        if not line.startswith("R " + kind + " "):
            continue
        f = {}
        for kv in line.split()[2:]:
            k, _, v = kv.partition("=")
            f[k] = v
        out.append(f)
    return out


def t(ns):
    ns = float(ns)
    if ns < 1000:
        return f"{ns:.0f} ns"
    if ns < 1e6:
        return f"{ns/1e3:.1f} µs"
    return f"{ns/1e6:.2f} ms"


def mb(b):
    return f"{int(b)/1e6:.2f}"


print("## Correctness\n")
for r in recs("selftest.txt", "selftest_directed"):
    print(f"- directed {r['eng']} {r['hash']}: ok")
for r in recs("selftest.txt", "selftest_cov"):
    print(f"- selftest {r['eng']} {r['part']}: " + ", ".join(f"{k}={v}" for k, v in r.items() if k not in ("eng", "part")))
for r in recs("sweep.txt", "sweep"):
    print(f"- sweep {r['eng']}: " + ", ".join(f"{k}={v}" for k, v in r.items() if k != "eng"))
print()

# --- DIFF ---------------------------------------------------------------------------------
for fname in ("diff.txt", "diff_10m.txt"):
    rows = recs(fname, "difftime")
    if not rows:
        continue
    by = defaultdict(dict)
    order = []
    for r in rows:
        key = (int(r["n"]), r["scen"])
        if key not in order:
            order.append(key)
        by[key][(r["variant"], r["cold"])] = r
    for cold in ("1", "0"):
        print(f"## DIFF {fname} ({'cold' if cold == '1' else 'warm'}, median)\n")
        print("| n | scenario | net changes | B records | A b0 | A b2 (naive) | B lg | B lgg | A b0 / B lg | apply ns/write A | apply ns/write B | A pinned MB | B pinned MB | B ledger MB |")
        print("|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
        for key in order:
            d = by[key]
            g = lambda v: d.get((v, cold))
            a0, a2, l, lg = g("b0"), g("b2"), g("lg"), g("lgg")
            ch = (a0 or l)["changes"]
            ratio = f"{float(a0['ns_med'])/max(float(l['ns_med']),1):,.1f}x" if a0 and l else ""
            print(f"| {key[0]:,} | {key[1]} | {int(ch):,} | {l['records'] if l else ''} | {t(a0['ns_med']) if a0 else ''} | {t(a2['ns_med']) if a2 else ''} | {t(l['ns_med']) if l else ''} | {t(lg['ns_med']) if lg else ''} | {ratio} | {a0['apply_ns_per_write'] if a0 else ''} | {l['apply_ns_per_write'] if l else ''} | {mb(a0['pinned']) if a0 else ''} | {mb(l['pinned']) if l else ''} | {mb(l['ledger_bytes']) if l else ''} |")
        print()
    lim = recs(fname, "difflimit")
    if lim:
        print(f"### LIMIT ({fname}, cold, median)\n")
        print("| engine | n | scenario | limit | reported | more | time |")
        print("|---|---:|---|---:|---:|---|---:|")
        for r in lim:
            print(f"| {r['eng']} | {int(r['n']):,} | {r['scen']} | {int(r['limit']):,} | {int(r['reported']):,} | {r['more']} | {t(r['ns_med'])} |")
        print()

# --- memory -------------------------------------------------------------------------------
mem = recs("mem.txt", "mem")
if mem:
    print("## Memory (bytes exact; pinned = live index bytes not reachable from any current root)\n")
    by = defaultdict(dict)
    order = []
    engs = []
    for r in mem:
        key = (r["scen"], r["step"])
        if key not in order:
            order.append(key)
        if r["eng"] not in engs:
            engs.append(r["eng"])
        by[key][r["eng"]] = r
    diff_engs = [e for e in engs if e != "plain"]
    hdr = "| scenario | step | ctl live MB | " + " | ".join(f"{e} pinned MB | {e} ledger MB | {e} extra MB" for e in diff_engs) + " | exact | delete ns (" + " / ".join(engs) + ") |"
    print(hdr)
    print("|---|---|" + "---:|" * (1 + 3 * len(diff_engs)) + "---|---|")
    for key in order:
        d = by[key]
        if not all(e in d for e in engs):
            continue
        c = d.get("plain")
        cells = []
        for e in diff_engs:
            x = d[e]
            cells.append(f"{mb(x['pinned'])} | {mb(x['ledger_bytes'])} | {mb(x['extra_total'])}")
        ex = "/".join(d[e]["exact"] for e in engs)
        dn = " / ".join(d[e]["del_ns"] for e in engs) if any(d[e]["del_ns"] != "0" for e in engs) else ""
        print(f"| {key[0]} | {key[1]} | {mb(c['live_idx']) if c else ''} | " + " | ".join(cells) + f" | {ex} | {dn} |")
    print()

# --- lifecycle ----------------------------------------------------------------------------
life = recs("life.txt", "life")
if life:
    print("## Lifecycle (median over processes)\n")
    g = defaultdict(list)
    for r in life:
        k = (r["what"], r.get("k", ""))
        vals = {kk: vv for kk, vv in r.items() if kk not in ("eng", "what", "k")}
        g[(k, r["eng"])].append(vals)
    whats = []
    for (k, e) in g:
        if k not in whats:
            whats.append(k)
    print("| measure | k | " + " | ".join(("prod", "ctl", "origin", "ledger", "ledgerarr")) + " |")
    print("|---|---:|---:|---:|---:|---:|---:|")
    for k in whats:
        cells = []
        for e in ("prod", "ctl", "origin", "ledger", "ledgerarr"):
            xs = g.get((k, e), [])
            if not xs:
                cells.append("")
                continue
            fields = list(xs[0].keys())
            cells.append(", ".join(f"{f}={st.median(float(x[f]) for x in xs):.0f}" for f in fields))
        print(f"| {k[0]} | {k[1]} | " + " | ".join(cells) + " |")
    print()

# --- write path ---------------------------------------------------------------------------
ENG_ORDER = ["prod", "ctl", "origin", "ledger", "ledgerarr"]
for op in ("update", "delete"):
    rows = recs(f"write_{op}.txt", "win")
    if not rows:
        continue
    g = defaultdict(list)
    meta = {}
    present = set()
    for r in rows:
        k = (r["arm"], int(r["lo"]), int(r["hi"]), r["eng"])
        g[k].append(float(r["ns_op"]))
        present.add(r["eng"])
        meta.setdefault(k, (r["allocs_op"], r["bytes_op"], r["inplace_pct"], r["ledger_bytes"]))
    engs = [e for e in ENG_ORDER if e in present]
    others = [e for e in engs if e != "ctl"]
    arms = []
    for (arm, lo, hi, _e) in g:
        if (arm, lo, hi) not in arms:
            arms.append((arm, lo, hi))
    print(f"## Write path: {op} (ns/op median over processes)\n")
    print("| arm | window | " + " | ".join(engs) + " | " + " | ".join(f"{e}/ctl" for e in others) + " | in-place % " + " / ".join(engs) + " | allocs " + " / ".join(engs) + " | index counts = ctl (" + ", ".join(others) + ") |")
    print("|---|---|" + "---:|" * (len(engs) + len(others)) + "---|---|---|")
    for arm, lo, hi in arms:
        def m(e):
            xs = g.get((arm, lo, hi, e))
            return st.median(xs) if xs else float("nan")
        c = m("ctl")
        mc = meta.get((arm, lo, hi, "ctl"), ("?",) * 4)
        same = ", ".join("yes" if meta.get((arm, lo, hi, e), ("?",) * 4)[:3] == mc[:3] else "no" for e in others)
        ip = " / ".join(meta.get((arm, lo, hi, e), ("?",) * 4)[2] for e in engs)
        al = " / ".join(meta.get((arm, lo, hi, e), ("?",) * 4)[0] for e in engs)
        print(f"| {arm} | {lo:,}-{hi:,} | " + " | ".join(f"{m(e):.1f}" for e in engs) + " | " + " | ".join(f"{m(e)/c:.3f}" for e in others) + f" | {ip} | {al} | {same} |")
    print()

# --- latency ------------------------------------------------------------------------------
for op in ("update", "delete"):
    rows = recs(f"lat_{op}.txt", "win")
    if not rows:
        continue
    g = defaultdict(lambda: defaultdict(list))
    for r in rows:
        k = (r["arm"], int(r["lo"]), int(r["hi"]))
        for q in ("p50", "p90", "p99", "p999", "max"):
            g[(k, r["eng"])][q].append(float(r[q]))
    keys = []
    for (k, e) in g:
        if k not in keys:
            keys.append(k)
    print(f"## Per-op latency: {op} (ns, median over processes; timer quantum ~41 ns)\n")
    print("| arm | window | ctl p50 / p99 / p99.9 | A origin | B ledger | B' ledger (array map) |")
    print("|---|---|---|---|---|---|")
    for k in keys:
        cells = []
        for e in ("ctl", "origin", "ledger", "ledgerarr"):
            d = g.get((k, e))
            cells.append(" / ".join(f"{st.median(d[q]):.0f}" for q in ("p50", "p99", "p999")) if d else "")
        print(f"| {k[0]} | {k[1]:,}-{k[2]:,} | " + " | ".join(cells) + " |")
    print()
