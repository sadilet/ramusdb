#!/usr/bin/env python3
"""Summarize the output of branch_bench.sh (Phase 6.2) as Markdown tables.

    python3 bench/profile/summarize_branch.py <dir>          # prints and writes <dir>/summary.md

Input: <dir>/{fork,diverge,insert,branches,branches-parent,discard-dev,discard-main}.txt, each a
list of `R <kind> key=value ...` records from branch_profile. Timings are medians over the
repetitions (spread = max/min - 1 over them); counts and bytes are exact and identical across
repetitions, so the median of them is the value. Python standard library only.
"""
import os
import statistics
import sys
from collections import defaultdict


def parse(path):
    recs = []
    if not os.path.exists(path):
        return recs
    for line in open(path):
        if not line.startswith("R "):
            continue
        parts = line.split()
        r = {"kind": parts[1]}
        for tok in parts[2:]:
            k, _, v = tok.partition("=")
            try:
                r[k] = int(v)
            except ValueError:
                try:
                    r[k] = float(v)
                except ValueError:
                    r[k] = v
        recs.append(r)
    return recs


def med(xs):
    return statistics.median(xs)


def spread(xs):
    return (max(xs) / min(xs) - 1.0) * 100 if min(xs) > 0 else float("nan")


def num(x, d=0):
    return f"{x:,.{d}f}"


def b(x):
    """bytes -> human"""
    x = float(x)
    for unit in ("B", "KiB", "MiB", "GiB"):
        if abs(x) < 1024 or unit == "GiB":
            return f"{x:,.0f} {unit}" if unit == "B" else f"{x:,.2f} {unit}"
        x /= 1024
    return str(x)


def count(n):
    return f"{n:,}"


def table(head, rows, align=None):
    align = align or ["l"] + ["r"] * (len(head) - 1)
    out = ["| " + " | ".join(head) + " |", "|" + "|".join("---:" if a == "r" else "---" for a in align) + "|"]
    for r in rows:
        out.append("| " + " | ".join(str(c) for c in r) + " |")
    return "\n".join(out)


def kfmt(n):
    n = int(n)
    if n >= 1_000_000 and n % 1_000_000 == 0:
        return f"{n // 1_000_000}M"
    if n >= 1000 and n % 1000 == 0:
        return f"{n // 1000}k"
    return str(n)


# ---------------------------------------------------------------------------------------------


def sec_fork(d):
    allr = [r for r in parse(os.path.join(d, "fork.txt")) if r["kind"] == "fork"]
    if not allr:
        return ""
    recs = [r for r in allr if r["pass"] == "time"]
    memr = {r["n"]: r for r in allr if r["pass"] == "mem"}
    by = defaultdict(list)
    for r in recs:
        by[r["n"]].append(r)
    rows = []
    for n in sorted(by):
        g = by[n]
        m = memr[n]
        rows.append([
            kfmt(n), count(len(g)),
            num(med([r["batch_ns_fork"] for r in g])), f"{spread([r['batch_ns_fork'] for r in g]):.0f}%",
            num(med([r["lat_p50"] for r in g])), num(med([r["lat_p99"] for r in g])),
            num(med([r["del_batch_ns_fork"] for r in g])),
            f"{m['eng_allocs_fork']:.2f}", f"{m['eng_mal_fork']:.0f}",
            f"{m['idx_allocs']}", f"{m['idx_live_delta']}", f"{m['root_refs']}",
        ])
    out = ["## 1. Cost of BRANCH vs index size\n"]
    out.append("Engine level (no network). Timings: plain allocator, median of the runs; allocations and bytes: "
               "counting-allocator pass.\n")
    out.append(table(
        ["keys", "runs", "fork ns (batch, median)", "spread", "single p50 ns", "single p99 ns",
         "DELBRANCH ns (undiverged)", "engine allocs/fork", "malloc B/fork", "index allocs", "index live Δ B", "root refs"],
        rows))
    sizes = sorted(by)
    big, small = sizes[-1], sizes[0]
    r_big = med([r["batch_ns_fork"] for r in by[big]])
    r_small = med([r["batch_ns_fork"] for r in by[small]])
    out.append(f"\nKeys grow {big // small:,}x ({kfmt(small)} to {kfmt(big)}); fork time (batch) changes "
               f"{r_big / r_small:.2f}x. Populate memory per key (malloc): "
               + ", ".join(f"{kfmt(n)}: {memr[n]['mal_per_key']:.1f} B" for n in sizes)
               + f". Clock-read pair costs {med([r['clock_pair_ns'] for r in recs]):.0f} ns "
               "(single-fork columns are quantized to the 24 MHz clock, about 41 ns).")
    return "\n".join(out)


ARMS = ["base", "fork", "forkmain", "drop"]


def windows(recs):
    """(dist, op) -> arm -> (lo, hi) -> list of records over reps"""
    t = defaultdict(lambda: defaultdict(lambda: defaultdict(list)))
    for r in recs:
        if r["kind"] == "win":
            t[(r["dist"], r["op"])][r["arm"]][(r["lo"], r["hi"])].append(r)
    return t


def cow_pct(r):
    tot = r["inplace"] + r["cow"]
    return 100.0 * r["cow"] / tot if tot else 0.0


def sec_diverge(d, fname, title, n_sec):
    recs = parse(os.path.join(d, fname))
    if not recs:
        return ""
    t = windows(recs)
    out = [f"## {n_sec}. {title}\n"]
    for (dist, op) in sorted(t):
        arms = t[(dist, op)]
        some = next(iter(arms["base"].values()))[0]
        n = some["n"]
        reps = len(next(iter(arms["base"].values())))
        wins = sorted(arms["base"])
        out.append(f"### {dist} {op}, {kfmt(n)} keys, {reps} repetitions (arm order rotated)\n")
        out.append("ns/op per window of writes (median; spread = max/min over repetitions). "
                   "`uniq` = distinct keys written up to the end of the window.\n")
        rows = []
        for w in wins:
            base = med([r["ns_op"] for r in arms["base"][w]])
            row = [f"{kfmt(w[0])}-{kfmt(w[1])}", count(arms["base"][w][0]["uniq"]), num(base, 0)]
            for a in ("fork", "forkmain", "drop"):
                if a in arms and w in arms[a]:
                    v = med([r["ns_op"] for r in arms[a][w]])
                    row += [num(v, 0), f"{v / base:.2f}x", f"{spread([r['ns_op'] for r in arms[a][w]]):.0f}%"]
                else:
                    row += ["", "", ""]
            rows.append(row)
        out.append(table(["writes", "uniq", "base ns", "fork ns", "x base", "spread", "write-on-main ns", "x base", "spread",
                          "drop-parent ns", "x base", "spread"], rows))
        out.append("")
        out.append("Mutation path of the forked branch per window (exact counts), against the unforked baseline "
                   "(baseline is always 100% in place, 1 alloc / 92 B per update):\n")
        rows = []
        for w in wins:
            f = arms["fork"][w][0]
            ops = w[1] - w[0]
            row = [f"{kfmt(w[0])}-{kfmt(w[1])}", f"{100 - cow_pct(f):.1f}%", f"{cow_pct(f):.1f}%",
                   f"{f['allocs_op']:.2f}", f"{f['bytes_op']:.0f}", f"{f['frees_op']:.2f}",
                   f"{f['freed_op']:.0f}"]
            if "forkmain" in arms and w in arms["forkmain"]:
                fm = arms["forkmain"][w][0]
                row.append(f"{100 - cow_pct(fm):.1f}%")
            else:
                row.append("")
            rows.append(row)
        out.append(table(["writes", "in place", "COW", "allocs/op", "bytes alloc/op", "frees/op", "bytes freed/op", "in place (write on main)"], rows))
        out.append("")
        if "drop" in arms:
            drops = [r for r in recs if r["kind"] == "drop" and r["dist"] == dist and r["op"] == op]
            if drops:
                at = drops[0]["at"]
                drop_arm = arms["drop"]
                after = ", ".join(f"{kfmt(w[0])}-{kfmt(w[1])}: {100 - cow_pct(drop_arm[w][0]):.0f}%" for w in wins if w[0] >= at)
                out.append(f"Parent dropped after {kfmt(at)} writes (`drop` arm): DELBRANCH of the parent took "
                           f"{med([r['ns'] for r in drops]) / 1000:,.0f} us, freed {b(drops[0]['freed_idx'])} in {count(drops[0]['frees'])} frees "
                           f"(median over {len(drops)} runs of the time pass). Share of writes in place in the windows after the drop: {after}.\n")
    return "\n".join(out)


def sec_memory(d, fname, n_sec, title):
    recs = [r for r in parse(os.path.join(d, fname)) if r["kind"] == "mem"]
    if not recs:
        return ""
    out = [f"## {n_sec}. {title}\n"]
    groups = defaultdict(list)
    for r in recs:
        groups[(r["dist"], r["op"], r["arm"])].append(r)
    dists = sorted({(k[0], k[1]) for k in groups})
    for dist, op in dists:
        fork = groups.get((dist, op, "fork"))
        base = groups.get((dist, op, "base"))
        if not fork or not base:
            continue
        n = fork[0]["n"]
        out.append(f"### {dist} {op}, {kfmt(n)} keys\n")
        f0 = fork[0]
        rows = []
        all_ok = all(r["all_matches_live"] == 1 for rs in groups.values() for r in rs)
        for r, bs in zip(fork, base):
            at, uq = r["at"], r["uniq"]
            d_idx = r["live_idx"] - f0["live_idx"]
            d_mal = r["mal_live"] - f0["mal_live"]
            shared = r["main_bytes"] + r["dev_bytes"] - r["all_bytes"]
            dev_only = r["dev_bytes"] - shared
            main_only = r["main_bytes"] - shared
            full = r["main_bytes"] + r["dev_bytes"]
            d_base = bs["live_idx"] - base[0]["live_idx"]
            rows.append([
                count(at), count(uq),
                b(d_idx), b(d_mal), b(d_base),
                f"{d_idx / uq:,.0f}" if uq else "-", f"{d_idx / at:,.0f}" if at else "-",
                b(dev_only), b(main_only), b(shared),
                f"{100.0 * r['all_bytes'] / full:.1f}%",
                f"{100.0 * (r['main_tables'] + r['dev_tables'] - r['all_tables']) / r['dev_tables']:.1f}%",
            ])
        out.append(table(
            ["writes", "uniq keys", "Δ live (index)", "Δ live (malloc)", "Δ live, unforked", "B / unique key", "B / write",
             "dev only", "main only", "shared", "live / 2 full copies", "tables shared"], rows))
        out.append("")
        out.append(f"Reading: `Δ live` is memory added since the fork; the unforked baseline adds "
                   f"{'nothing (an update replaces an entry of the same size)' if op == 'update' else 'only the new keys'}. "
                   f"`dev only` / `main only` are bytes reachable from one branch alone, `shared` from both (census). "
                   f"Index live bytes equal the census total at every row: {'yes' if all_ok else 'NO'}.\n")
    return "\n".join(out)


def by_rep(recs):
    g = defaultdict(list)
    for r in recs:
        g[r["rep"]].append(r)
    return [g[k] for k in sorted(g)]


def load_branches(path):
    cfgs = defaultdict(lambda: defaultdict(list))
    for r in parse(path):
        key = (r.get("k"), r.get("w"))
        if r["kind"] in ("br_step", "br_del", "br_final"):
            cfgs[key][f"{r['kind']}_{r['pass']}"].append(r)
        elif r["kind"] == "mem":
            cfgs[key]["mem_" + r["step"]] = r
    return cfgs


def sec_branches(d):
    cfgs = load_branches(os.path.join(d, "branches.txt"))
    if not cfgs:
        return ""
    some = next(iter(cfgs.values()))
    n = some["mem_base"]["all_bytes"] // 105  # only used for the label below
    n = some["br_final_mem"][0]["n"]
    out = ["## 5. Many branches: memory per branch and per diverged key\n"]
    out.append(f"{kfmt(n)} keys in `main`; K branches forked from it, then **each branch writes its own w distinct keys** "
               "(disjoint sets, each key once, uniform random). Index = exact bytes the trie requested; malloc = bytes libc reserved.\n")
    rows = []
    for (k, w) in sorted(cfgs):
        c = cfgs[(k, w)]
        base, forked, div = c["mem_base"], c["mem_forked"], c["mem_diverged"]
        steps = c["br_step_mem"]
        d_idx = [s["d_idx"] for s in steps]
        d_mal = [s["d_mal"] for s in steps]
        added = div["live_idx"] - base["live_idx"]
        full_copies = (k + 1) * base["all_bytes"]
        rows.append([
            k, count(w),
            b(forked["live_idx"] - base["live_idx"]), f"{(forked['mal_live'] - base['mal_live']) / k:.0f}",
            b(med(d_idx)), f"{b(min(d_idx))} - {b(max(d_idx))}",
            f"{med(d_idx) / w:,.0f}", f"{med(d_mal) / w:,.0f}",
            b(added), f"{added / (k * w):,.0f}",
            f"{100.0 * added / base['live_idx']:.1f}%",
            f"{100.0 * div['live_idx'] / full_copies:.2f}%",
            b(div["live_idx"] - div["all_bytes"]) if div["live_idx"] != div["all_bytes"] else "0",
        ])
    out.append(table(
        ["K", "w / branch", "Δ live after K forks", "malloc B / fork", "Δ per branch (median)", "min - max",
         "B / diverged key (index)", "B / diverged key (malloc)", "total added", "B / key over all", "added vs base size",
         "live vs (K+1) full copies", "index - census"], rows))
    out.append("\nTime and mutation path of the divergence writes themselves (plain allocator, median over the runs; "
               "every branch starts shared with `main` and K-1 others, so the early writes are COW):\n")
    rows = []
    for (k, w) in sorted(cfgs):
        c = cfgs[(k, w)]
        st = c["br_step_time"]
        sm = c["br_step_mem"]
        per_rep = by_rep(st)
        cow = sum(s["cow"] for s in sm)
        inpl = sum(s["inplace"] for s in sm)
        first = med([r[0]["ns_op"] for r in per_rep])
        last = med([r[-1]["ns_op"] for r in per_rep])
        rows.append([k, count(w), num(med([s["ns_op"] for s in st])), f"{first:.0f} / {last:.0f}",
                     f"{1e9 / med([s['ns_op'] for s in st]) / 1e3:,.0f}k",
                     f"{100.0 * cow / (cow + inpl):.1f}%", f"{med([s['allocs_op'] for s in sm]):.2f}"])
    out.append(table(["K", "w / branch", "ns/op (median branch)", "first / last branch", "writes/s", "COW share", "allocs/op"], rows))
    out.append("")
    out.append("Discarding the branches one by one in creation order, `main` kept (times: plain allocator, median over runs):\n")
    rows = []
    for (k, w) in sorted(cfgs):
        c = cfgs[(k, w)]
        dm = c["br_del_mem"]
        dt = c["br_del_time"]
        fin = c["br_final_mem"][0]
        steps = c["br_step_mem"]
        match = all(x["freed_idx"] == y["d_idx"] for x, y in zip(dm, steps))
        med_us = med([x["ns"] for x in dt]) / 1000
        rows.append([k, count(w), num(med_us, 1), num(max(x["ns"] for x in dt) / 1000, 1),
                     b(med([x["freed_idx"] for x in dm])),
                     f"{med([x['ns'] for x in dt]) / max(med([x['frees'] for x in dm]), 1):.0f}",
                     "yes" if match else "NO",
                     "yes" if fin["live_idx"] == fin["main_bytes"] else "NO"])
    out.append(table(["K", "w / branch", "DELBRANCH median us", "max us", "freed (median)", "ns / freed block",
                      "freed = what the branch added", "live back to base"], rows))
    return "\n".join(out)


def sec_branches_parent(d):
    cfgs = load_branches(os.path.join(d, "branches-parent.txt"))
    if not cfgs:
        return ""
    out = ["### Discarding `main` first (parent first), then the branches\n"]
    rows = []
    for (k, w) in sorted(cfgs):
        c = cfgs[(k, w)]
        dm = c["br_del_mem"]
        reps = by_rep(c["br_del_time"])
        parent, kids = dm[0], dm[1:]
        total = c["mem_diverged"]["live_idx"]
        rows.append([k, count(w), num(med([r[0]["ns"] for r in reps]) / 1000, 1), b(parent["freed_idx"]),
                     f"{100.0 * parent['freed_idx'] / total:.2f}%",
                     b(kids[0]["freed_idx"]), b(kids[-1]["freed_idx"]),
                     num(med([r[-1]["ns"] for r in reps]) / 1000, 0),
                     b(total), "0" if c["br_final_mem"][0]["live_idx"] == 0 else str(c["br_final_mem"][0]["live_idx"])])
    out.append(table(["K", "w / branch", "DELBRANCH main us", "freed by main", "of live", "freed by 1st branch",
                      "freed by last branch", "last branch us", "live before", "live at the end"], rows))
    return "\n".join(out)


def sec_discard(d):
    out = []
    for who, fname in (("dev", "discard-dev.txt"), ("main", "discard-main.txt")):
        allr = [r for r in parse(os.path.join(d, fname)) if r["kind"] == "dsc"]
        if not allr:
            continue
        by = defaultdict(list)
        memr = {}
        for r in allr:
            if r["pass"] == "time":
                by[r["w"]].append(r)
            else:
                memr[r["w"]] = r
        if not out:
            out.append("## 6. Discarding a diverged branch\n")
            out.append(f"`main` with {kfmt(allr[0]['n'])} keys, `dev` forked, `dev` receives w uniform random updates, "
                       "then one of the two is deleted. Everything the deleted branch exclusively held is freed in one "
                       "synchronous call (L35). Times: plain allocator, median of the runs; bytes: counting pass.\n")
        rows = []
        for w in sorted(by):
            g = by[w]
            m = memr[w]
            ns = med([r["ns"] for r in g])
            rows.append([kfmt(w), count(m["uniq"]), count(len(g)), num(ns / 1000, 0), f"{spread([r['ns'] for r in g]):.0f}%",
                         count(m["frees"]), b(m["freed_idx"]), b(m["freed_mal"]),
                         f"{ns / m['frees']:.0f}", "yes" if m["back_to_base"] == 1 else "no"])
        out.append(f"Deleting `{who}`:\n")
        out.append(table(["w", "uniq keys", "runs", "DELBRANCH us", "spread", "frees", "freed (index)", "freed (malloc)",
                          "ns / free", "live == base"], rows))
        out.append("")
    return "\n".join(out)


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    d = sys.argv[1]
    env = open(os.path.join(d, "env.txt")).read().strip() if os.path.exists(os.path.join(d, "env.txt")) else ""
    parts = ["# Branch economics: summary\n", "```\n" + env + "\n```\n",
             sec_fork(d),
             sec_diverge(d, "diverge.txt", "Write divergence after a fork: update of existing keys", 2),
             sec_memory(d, "diverge.txt", 3, "Memory of a diverging fork (update of existing keys)"),
             sec_diverge(d, "insert.txt", "Write divergence after a fork: insert of new keys", 4),
             sec_memory(d, "insert.txt", "4b", "Memory of a fork that inserts new keys"),
             sec_branches(d), sec_branches_parent(d), sec_discard(d)]
    text = "\n\n".join(p for p in parts if p) + "\n"
    open(os.path.join(d, "summary.md"), "w").write(text)
    print(text)


if __name__ == "__main__":
    main()
