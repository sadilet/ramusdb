#!/usr/bin/env python3
"""Generate docs/bench/readme-cow.svg, the copy-on-write chart in the top-level README.

Reads ONLY result files that are already in the repository (nothing is measured here):

  bench/profile/results/branch/phase63b/{base1,base2,new1,new2}/diverge.txt
      full `branch_bench.sh all` runs, order new, base, base, new; 5 repetitions each.
      Records `R win dist=uniform op=update arm=fork ...`: a forked branch writing existing
      keys (uniform) while `main` stays alive, 1M keys. "before" = base (the commit before the
      change), "after" = new (the integrated Engine.set).
      Records with `arm=base` are the same writes on a branch that was never forked (the
      reference "no fork"); it is taken from the `new` runs, i.e. the same binary as "after".

The chart draws only "on a fork" (after) and "no fork"; the "before" figures (commit before the
change) are still computed and cross-checked, they are quoted in the README text.

Each figure is the one in bench/profile/reports/COW_REPORT.md section 10.4 (medians over all
repetitions of both runs per window; "first 1k writes" is the write-weighted mean of the first
three windows; "whole run" is the median over repetitions of the write-weighted mean of the nine
windows). Every number drawn is cross-checked against the figures recorded there; a mismatch aborts.

Standard library only:  python3 bench/readme_cow_chart.py
"""
import statistics
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RES = ROOT / "bench/profile/results/branch/phase63b"
OUT = ROOT / "docs/bench/readme-cow.svg"

AFTER_COLOR = "#0f766e"
SOLO_COLOR = "#ca8a04"

# figures recorded in COW_REPORT.md section 10.4: (before, after)
RECORDED_NS = {"first 1k writes": (538, 360), "10k-30k writes": (522, 232), "whole 1M run": (289, 164)}
RECORDED_B = {"first 1k writes": (1063, 455), "10k-30k writes": (876, 200), "whole 1M run": (336, 104)}
# no-fork reference (same writes, branch never forked, `new` runs): COW_REPORT.md section 10.4
RECORDED_SOLO_NS = {"first 1k writes": 181, "10k-30k writes": 170, "whole 1M run": 176}
RECORDED_SOLO_B = {"first 1k writes": 92, "10k-30k writes": 92, "whole 1M run": 92}


def parse(path):
    recs = []
    for line in Path(path).read_text().splitlines():
        if not line.startswith("R win "):
            continue
        r = {}
        for tok in line.split()[2:]:
            k, _, v = tok.partition("=")
            try:
                r[k] = float(v) if "." in v else int(v)
            except ValueError:
                r[k] = v
        recs.append(r)
    return recs


def load(dirs, arm="fork"):
    out = []
    for d in dirs:
        recs = [r for r in parse(RES / d / "diverge.txt")
                if r["arm"] == arm and r["dist"] == "uniform" and r["op"] == "update"]
        if len(recs) != 45:
            sys.exit(f"{d}: expected 45 fork/uniform/update records (9 windows x 5 reps), found {len(recs)}")
        out.append(recs)
    return out


def window_median(runs, lo, hi, field):
    return statistics.median(r[field] for recs in runs for r in recs if (r["lo"], r["hi"]) == (lo, hi))


def figures(runs, field):
    wins = sorted({(r["lo"], r["hi"]) for r in runs[0]})
    if len(wins) != 9:
        sys.exit(f"expected 9 windows, found {len(wins)}")
    first = [w for w in wins if w[1] <= 1000]
    if len(first) != 3:
        sys.exit("expected 3 windows below 1k writes")
    wsum = sum(hi - lo for lo, hi in first)
    f1k = sum(window_median(runs, lo, hi, field) * (hi - lo) for lo, hi in first) / wsum
    mid = window_median(runs, 10000, 30000, field)
    per_rep = []
    for recs in runs:
        reps = {}
        for r in recs:
            reps.setdefault(r["rep"], []).append(r)
        for rr in reps.values():
            tot = sum(r["hi"] - r["lo"] for r in rr)
            per_rep.append(sum(r[field] * (r["hi"] - r["lo"]) for r in rr) / tot)
    return {"first 1k writes": f1k, "10k-30k writes": mid, "whole 1M run": statistics.median(per_rep)}


def check(label, got, want):
    if abs(got - want) > 1.0:
        sys.exit(f"MISMATCH {label}: computed {got:.2f}, recorded {want}")


def collect():
    base = load(["base1", "base2"])
    new = load(["new1", "new2"])
    data = {}
    for key, field, rec in (("ns", "ns_op", RECORDED_NS), ("bytes", "bytes_op", RECORDED_B)):
        b, n = figures(base, field), figures(new, field)
        for g, (wb, wn) in rec.items():
            check(f"{key} before {g}", b[g], wb)
            check(f"{key} after {g}", n[g], wn)
        solo = figures(load(["new1", "new2"], "base"), field)
        for g, want in (RECORDED_SOLO_NS if key == "ns" else RECORDED_SOLO_B).items():
            check(f"{key} no fork {g}", solo[g], want)
        data[key] = (b, n, solo)
    return data


class Svg:
    def __init__(self):
        self.parts = []

    def add(self, s):
        self.parts.append(s)

    def text(self, x, y, s, size=11, weight="400", fill="#292524", anchor="start"):
        self.add(f'<text x="{x}" y="{y}" font-size="{size}" font-weight="{weight}" fill="{fill}" '
                 f'text-anchor="{anchor}">{s}</text>')

    def rect(self, x, y, w, h, fill, rx=2):
        self.add(f'<rect x="{x}" y="{y}" width="{w:.1f}" height="{h}" rx="{rx}" fill="{fill}"/>')


def panel(svg, x0, title, sub, note, groups, label_fn, bar_max=220):
    """groups: [(label, on a fork, no fork)] drawn as two horizontal bars."""
    pad = 16
    svg.text(x0 + pad, 30, title, 14, "700")
    svg.text(x0 + pad, 47, sub, 10.5, fill="#57534e")
    svg.text(x0 + pad, 62, note, 10.5, fill="#57534e")
    vmax = max(max(a, z) for _, a, z in groups)
    y = 84
    bh, gap = 16, 4
    for glabel, after_v, solo_v in groups:
        svg.text(x0 + pad, y, glabel, 10.5, "600", "#44403c")
        y += 7
        for v, color in ((after_v, AFTER_COLOR), (solo_v, SOLO_COLOR)):
            w = bar_max * v / vmax
            svg.rect(x0 + pad, y, w, bh, color)
            svg.text(x0 + pad + w + 5, y + 12, label_fn(v), 10.5, "600")
            y += bh + gap
        y += 14


def build(data):
    W, H, PW = 800, 290, 400
    svg = Svg()
    svg.add(f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" '
            f'font-family="-apple-system,BlinkMacSystemFont,\'Segoe UI\',Helvetica,Arial,sans-serif" role="img" '
            f'aria-label="Overhead of writing on a forked branch compared with a branch that was never forked: time and bytes per write">')
    svg.add(f'<rect x="0.5" y="0.5" width="{W - 1}" height="{H - 1}" rx="8" fill="#ffffff" stroke="#d6d3d1"/>')
    svg.add(f'<line x1="{PW + 1}" y1="14" x2="{PW + 1}" y2="{H - 38}" stroke="#e7e5e4"/>')

    order = ["first 1k writes", "10k-30k writes", "whole 1M run"]
    _, ns_a, ns_z = data["ns"]
    panel(svg, 0, "Time per write on a fork", "1M keys, existing keys, uniform", "ns per write, lower is better",
          [(g, ns_a[g], ns_z[g]) for g in order], lambda v: f"{round(v)} ns")
    _, by_a, by_z = data["bytes"]
    panel(svg, PW + 1, "Memory allocated per write", "same runs", "bytes per write, lower is better",
          [(g, by_a[g], by_z[g]) for g in order], lambda v: f"{round(v):,} B")

    ly = H - 14
    svg.rect(16, ly - 9, 10, 10, AFTER_COLOR)
    svg.text(31, ly, "write on a fork", 10.5, fill="#57534e")
    svg.rect(150, ly - 9, 10, 10, SOLO_COLOR)
    svg.text(165, ly, "write on a branch that was never forked", 10.5, fill="#57534e")
    svg.text(W - 16, ly, "one laptop \u00b7 2 x 5 runs", 10.5, fill="#57534e", anchor="end")
    svg.add("</svg>")
    return "\n".join(svg.parts) + "\n"


def main():
    data = collect()
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(build(data))
    print(f"wrote {OUT.relative_to(ROOT)}")
    for key in ("ns", "bytes"):
        b, a, z = data[key]
        print(key, {g: (round(b[g]), round(a[g]), round(z[g])) for g in b})


if __name__ == "__main__":
    main()
