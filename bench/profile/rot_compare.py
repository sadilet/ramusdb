#!/usr/bin/env python3
"""Compare several set_profile binaries run in rotation (Phase 6.3b control experiments).

    python3 bench/profile/rot_compare.py <dir> <variant> [<variant> ...]

<dir> holds <variant>-run<k>.txt, each one `set_profile_<variant> timing 1000000 libc` output.
For a list of rows it prints median, min, max and every run, so that bimodal results are
visible (a median alone hides them). Python standard library only.
"""
import re
import statistics
import sys

ROWS = [
    "GET existing (Engine.get)",
    "GET miss, fresh key (traversal only)",
    "UPDATE existing (Engine.set, exclusive, in place)",
    "UPDATE existing, Index.tryUpdateInPlace (old walk, A/B)",
    "UPDATE existing, Index.trySetInPlace (combined walk, A/B)",
    "INSERT new key, exclusive (Engine.set)",
    "INSERT new key, fully shared root (1 SET per fork)",
    "INSERT new key, sustained on a fork (parent alive)",
    "INSERT new key, parent after branching (fork alive)",
    "INSERT new key, after dropping the fork (exclusive again)",
]


def runs(d, v):
    k = 1
    while True:
        try:
            yield k, open(f"{d}/{v}-run{k}.txt").read().splitlines()
        except FileNotFoundError:
            return
        k += 1


def main():
    d, variants = sys.argv[1], sys.argv[2:]
    for row in ROWS:
        print("##", row)
        for v in variants:
            xs = []
            for _, lines in runs(d, v):
                for ln in lines:
                    if ln.strip().startswith(row):
                        m = re.search(r"([\d.]+) ns/op", ln)
                        if m:
                            xs.append(float(m.group(1)))
                        break
            if not xs:
                continue
            print(
                f"  {v:6s} n={len(xs):2d} median {statistics.median(xs):6.1f}  min {min(xs):6.1f}  max {max(xs):6.1f}  | "
                + " ".join(f"{x:.0f}" for x in xs)
            )


main()
