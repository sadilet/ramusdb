#!/usr/bin/env python3
"""Generate docs/bench/readme-snapshot.svg, the chart in the top-level README.

Reads ONLY result files that are already in the repository (nothing is measured here):

  GET       bench/results/mini-demo/raw/get_c8_p{16,1}_n100000_k16_v64_w1_d3_{ramus-fast,redis}_r{0,1,2}.json
            3 repetitions; median of ops_per_sec / of each repetition's latency percentile
            (the same aggregation as bench/report.py and bench/results/mini-demo/summary.csv)
  SET (new) bench/profile/results/set/inplace-ab/server/server-grow-1m-{new,redis}-c{1,8}-r{1..5}.json
            5 repetitions; median ops_per_sec ("new" = current tree, the "RamusDB after" column
            of bench/README.md)

Every number drawn is first cross-checked against the aggregates that were written next to the raw
runs (summary.csv for GET, the tables of bench/README.md for SET); a mismatch aborts the script.

Standard library only:  python3 bench/readme_chart.py
"""
import csv
import json
import statistics
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MINI = ROOT / "bench/results/mini-demo"
SET_DIR = ROOT / "bench/profile/results/set/inplace-ab/server"
OUT = ROOT / "docs/bench/readme-snapshot.svg"

RAMUS_COLOR = "#0f766e"
REDIS_COLOR = "#a8a29e"


def load(path):
    d = json.loads(Path(path).read_text())
    if not d.get("valid"):
        sys.exit(f"invalid run: {path}")
    return d["measure"]


def get_runs(pipeline, target):
    files = sorted((MINI / "raw").glob(f"get_c8_p{pipeline}_n100000_k16_v64_w1_d3_{target}_r*.json"))
    if len(files) != 3:
        sys.exit(f"expected 3 runs for get p{pipeline} {target}, found {len(files)}")
    return [load(f) for f in files]


def set_runs(tree, clients):
    files = sorted(SET_DIR.glob(f"server-grow-1m-{tree}-c{clients}-r*.json"))
    if len(files) != 5:
        sys.exit(f"expected 5 runs for set {tree} c{clients}, found {len(files)}")
    return [load(f) for f in files]


def med(values):
    return statistics.median(values)


def summary_row(workload, clients, pipeline, target):
    with open(MINI / "summary.csv", newline="") as fh:
        for row in csv.DictReader(fh):
            if (row["workload"], int(row["clients"]), int(row["pipeline"]), row["target"], int(row["keys"])) == (
                workload, clients, pipeline, target, 100000):
                return row
    sys.exit("summary.csv row not found")


def check(label, got, want, tol):
    if abs(got - want) > tol:
        sys.exit(f"MISMATCH {label}: computed {got}, recorded {want}")


def collect():
    data = {}
    # GET, 8 clients, pipeline 16: throughput
    thr = {}
    for t in ("redis", "ramus-fast"):
        thr[t] = med([m["ops_per_sec"] for m in get_runs(16, t)])
        check(f"get p16 {t} ops", thr[t], float(summary_row("get", 8, 16, t)["ops_median"]), 0.5)
    data["get_thr"] = thr
    # GET, 8 clients, pipeline 1: per-command latency
    lat = {}
    for t in ("redis", "ramus-fast"):
        runs = get_runs(1, t)
        lat[t] = {k: med([m["latency_us"][k] for m in runs]) for k in ("p50", "p99")}
        row = summary_row("get", 8, 1, t)
        check(f"get p1 {t} p50", lat[t]["p50"], float(row["lat_p50_us"]), 0.001)
        check(f"get p1 {t} p99", lat[t]["p99"], float(row["lat_p99_us"]), 0.001)
    data["get_lat"] = lat
    # SET of new keys into a 1M-key store, pipeline 16
    st = {}
    for c in (1, 8):
        for key, tree in (("ramus", "new"), ("redis", "redis")):
            st[(c, key)] = med([m["ops_per_sec"] for m in set_runs(tree, c)])
    # the figures printed in bench/README.md ("Results: in-place SET and DEL"), in thousands
    readme = {(1, "ramus"): 981, (1, "redis"): 709, (8, "ramus"): 1118, (8, "redis"): 1260}
    for k, v in readme.items():
        check(f"set {k}", round(st[k] / 1000), v, 0)
    data["set"] = st
    return data


def kfmt(v):
    return f"{round(v / 1000):,}k"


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


def panel(svg, x0, title, sub, note, groups, label_fn, bar_max=130):
    """groups: [(group label or None, redis value, ramus value)] drawn as horizontal bar pairs."""
    pad = 16
    svg.text(x0 + pad, 30, title, 14, "700")
    svg.text(x0 + pad, 47, sub, 10.5, fill="#57534e")
    svg.text(x0 + pad, 62, note, 10.5, fill="#57534e")
    vmax = max(max(r, m) for _, r, m in groups)
    y = 84
    bh, gap = 16, 4
    for glabel, redis_v, ramus_v in groups:
        if glabel:
            svg.text(x0 + pad, y, glabel, 10.5, "600", "#44403c")
            y += 7
        for name, v, color in (("Redis", redis_v, REDIS_COLOR), ("RamusDB", ramus_v, RAMUS_COLOR)):
            w = bar_max * v / vmax
            svg.rect(x0 + pad, y, w, bh, color)
            svg.text(x0 + pad + w + 5, y + 12, label_fn(v), 10.5, "600")
            y += bh + gap
        y += 14


def build(data):
    W, H, PW = 800, 232, 266
    svg = Svg()
    svg.add(f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" '
            f'font-family="-apple-system,BlinkMacSystemFont,\'Segoe UI\',Helvetica,Arial,sans-serif" role="img" '
            f'aria-label="RamusDB vs Redis: GET throughput, GET latency, SET of new keys">')
    svg.add(f'<rect x="0.5" y="0.5" width="{W - 1}" height="{H - 1}" rx="8" fill="#ffffff" stroke="#d6d3d1"/>')
    for i in (1, 2):
        svg.add(f'<line x1="{i * PW + 1}" y1="14" x2="{i * PW + 1}" y2="{H - 38}" stroke="#e7e5e4"/>')

    g = data["get_thr"]
    panel(svg, 0, "GET throughput", "8 clients, pipeline 16, 100k keys", "ops/s, higher is better",
          [(None, g["redis"], g["ramus-fast"])], kfmt)

    l = data["get_lat"]
    panel(svg, PW + 1, "GET latency", "8 clients, no pipelining, 100k keys", "\u00b5s per command, lower is better",
          [("median (p50)", l["redis"]["p50"], l["ramus-fast"]["p50"]),
           ("p99", l["redis"]["p99"], l["ramus-fast"]["p99"])],
          lambda v: f"{round(v)} \u00b5s")

    s = data["set"]
    panel(svg, 2 * PW + 2, "SET of new keys", "into a 1M-key store, pipeline 16", "ops/s, higher is better",
          [("1 client", s[(1, "redis")], s[(1, "ramus")]), ("8 clients", s[(8, "redis")], s[(8, "ramus")])], kfmt)

    ly = H - 14
    svg.rect(16, ly - 9, 10, 10, REDIS_COLOR)
    svg.text(31, ly, "Redis 8.12.0 (1 I/O thread, persistence off)", 10.5, fill="#57534e")
    svg.rect(268, ly - 9, 10, 10, RAMUS_COLOR)
    svg.text(283, ly, "RamusDB (ReleaseFast)", 10.5, fill="#57534e")
    svg.text(W - 16, ly, "preliminary \u00b7 one laptop \u00b7 medians of 3 (GET) / 5 (SET) runs", 10.5,
             fill="#57534e", anchor="end")
    svg.add("</svg>")
    return "\n".join(svg.parts) + "\n"


def main():
    data = collect()
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(build(data))
    print(f"wrote {OUT.relative_to(ROOT)}")
    print("GET p16 ops/s :", {k: round(v) for k, v in data["get_thr"].items()})
    print("GET p1 latency:", data["get_lat"])
    print("SET 1M ops/s  :", {f"c{c}-{k}": round(v) for (c, k), v in data["set"].items()})


if __name__ == "__main__":
    main()
