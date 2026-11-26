#!/usr/bin/env python3
"""Aggregate index-level harness runs (harness/set_profile, del_profile, update_profile).

  summarize_index.py DIR VARIANT           one variant: a table per size
  summarize_index.py DIR BEFORE AFTER      two variants side by side with after/before

Reads DIR/index-<variant>-<n>-run<k>.txt (what `index_bench.sh ab` and `index_bench.sh run`
write). Every cell is the median of the per-run medians (ns/op); the spread is
(max - min) / median over the runs and a spread above 10% is flagged `*` (noisy: do not
quote it as a difference). The allocation columns are per operation, from the run's own
allocator counters (median over runs); `in-place` shows the engine's in-place hit / miss /
fallback counts of the last variant when the harness prints them.
"""
import re
import statistics
import sys
from collections import defaultdict
from pathlib import Path

LINE = re.compile(r"^\s{2}(?P<label>\S.*?)\s{2,}(?P<ns>[\d.]+) ns/op")
ALLOC = re.compile(r"allocs (?P<a>[\d.]+)\s+frees (?P<f>[\d.]+)\s+bytes (?P<b>[\d.]+)\s+freed (?P<fb>[\d.]+)")
INPLACE = re.compile(r"inplace hit (\d+) miss (\d+) fallback (\d+)")


def parse(path):
    rows = {}
    for line in path.read_text().splitlines():
        m = LINE.match(line)
        if not m:
            continue
        a, ip = ALLOC.search(line), INPLACE.search(line)
        rows[m["label"].strip()] = {
            "ns": float(m["ns"]),
            "alloc": tuple(float(a[k]) for k in ("a", "f", "b", "fb")) if a else None,
            "ip": tuple(int(x) for x in ip.groups()) if ip else None,
        }
    return rows


def load(d, variant):
    """size -> list of runs (label -> row)"""
    runs = defaultdict(list)
    for p in sorted(d.glob(f"index-{variant}-*-run*.txt")):
        m = re.fullmatch(rf"index-{re.escape(variant)}-(\d+)-run(\d+)\.txt", p.name)
        if m:
            runs[int(m[1])].append(parse(p))
    return runs


def cell(runs, label):
    vals = [r[label]["ns"] for r in runs if label in r]
    if not vals:
        return None
    med = statistics.median(vals)
    allocs = [r[label]["alloc"] for r in runs if label in r and r[label]["alloc"]]
    alloc = tuple(statistics.median(a[i] for a in allocs) for i in range(4)) if allocs else None
    ips = [r[label]["ip"] for r in runs if label in r and r[label]["ip"]]
    return {"med": med, "spread": (max(vals) - min(vals)) / med * 100 if med else 0, "n": len(vals),
            "alloc": alloc, "ip": ips[0] if ips else None}


def fmt_alloc(c):
    if not c or not c["alloc"]:
        return "-"
    a = c["alloc"]
    return f"{a[0]:.2f}/{a[1]:.2f}/{a[2]:.0f}/{a[3]:.0f}"


def main():
    if len(sys.argv) not in (3, 4):
        sys.exit(__doc__)
    d, variants = Path(sys.argv[1]), sys.argv[2:]
    data = [load(d, v) for v in variants]
    sizes = sorted(set().union(*[set(x) for x in data]))
    if not sizes:
        sys.exit(f"no index-{variants[0]}-<n>-run<k>.txt files in {d}")
    for n in sizes:
        runs = [x.get(n, []) for x in data]
        labels = list(dict.fromkeys(l for rs in runs for r in rs for l in r))
        print(f"\n## n = {n:,}   runs: " + ", ".join(f"{v} {len(r)}" for v, r in zip(variants, runs)))
        two = len(variants) == 2
        head = f"{'operation':<72}" + "".join(f"{v + ' ns':>11}{'spread':>8}" for v in variants)
        print(head + (f"{'after/before':>14}" if two else f"{'ops/s':>13}") + "   allocs/frees/bytes/freed per op   in-place")
        for label in labels:
            cs = [cell(r, label) for r in runs]
            if not any(cs):
                continue
            row = f"{label[:71]:<72}"
            for c in cs:
                row += f"{'-':>19}" if not c else f"{c['med']:>11.1f}{c['spread']:>7.0f}%" + ("*" if c["spread"] > 10 else " ")
            if two:
                row += f"{cs[1]['med'] / cs[0]['med']:>13.2f}x" if cs[0] and cs[1] else f"{'-':>14}"
            else:
                row += f"{1e9 / cs[0]['med']:>13,.0f}"
            row += "   " + " -> ".join(fmt_alloc(c) for c in cs)
            last = cs[-1]
            row += f"   {last['ip'] if last and last['ip'] else '-'}"
            print(row)
    print("\n* spread over runs above 10%: noisy / inconclusive")


if __name__ == "__main__":
    main()
