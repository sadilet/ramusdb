#!/usr/bin/env python3
"""Mutation survey for the Phase 7a net-DIFF prototype (experiment only).

Each mutant is one deliberate defect in the generated origin tree (bench/build/profile/netdiff/origin/,
which must exist: netdiff_bench.sh build). It is written to bench/build/profile/netdiff/mut/<name>/,
compiled ReleaseSafe with netdiff_profile.zig and run with a short selftest. A mutant counts as
caught if the selftest fails (error, panic or safety check). Production is never touched.
usage: netdiff_mutants.py [seeds] [ops]
"""
import shutil
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
ORIG = REPO / "bench" / "build" / "profile" / "netdiff" / "origin"
MUT = REPO / "bench" / "build" / "profile" / "netdiff" / "mut"
SEEDS = sys.argv[1] if len(sys.argv) > 1 else "20"
OPS = sys.argv[2] if len(sys.argv) > 2 else "500"

T, E = "trie_index.zig", "engine.zig"
MUTANTS = [
    ("value_never_compared", T,
     "            if (counting) w.c.value_bytes += x.value_len;\n            return std.mem.eql(u8, x.value(), y.value());",
     "            if (counting) w.c.value_bytes += x.value_len;\n            return true;"),
    ("entry_vs_table_match_ignores_value", T,
     "                    if (!same) try w.out(.updated, x.key());",
     "                    _ = same;"),
    ("bucket_by_pointer_only", T,
     "            for (group) |s| {\n                if (counting) w.c.bucket_key_cmps += 1;\n                if (w.keyEq(s.entry(), e)) return s.entry();\n            }",
     "            for (group) |s| {\n                if (counting) w.c.bucket_key_cmps += 1;\n                std.mem.doNotOptimizeAway(s);\n            }"),
    ("one_sided_wrong_kind", T,
     "                    try w.allSlot(x, level + 1, .removed);",
     "                    try w.allSlot(x, level + 1, .added);"),
    ("different_keys_forget_added", T,
     "                try w.out(.removed, x.key());\n                try w.out(.added, y.key());",
     "                try w.out(.removed, x.key());"),
    ("intersection_not_union", T,
     "            var bits = ta.bits | tb.bits;",
     "            var bits = ta.bits & tb.bits;"),
    ("skip_equal_tables_in_wrong_place", T,
     "                    if (x.raw == y.raw) {\n                        if (variant == .b0) continue;",
     "                    if (x.raw == y.raw or (x.isEntry() and y.isEntry())) {\n                        if (variant == .b0) continue;"),
    ("origin_not_retained", E,
     "    self.index.retain(source.root);\n    self.index.retain(source.root);\n",
     "    self.index.retain(source.root);\n"),
    ("origin_not_released_on_delete", E,
     "    self.index.release(removed.value.root);\n    if (removed.value.origin) |o| self.index.release(o);\n",
     "    self.index.release(removed.value.root);\n"),
    ("limit_off_by_one", E,
     "            if (l.left == 0) {",
     "            if (l.left <= 1) {"),
]


def main() -> None:
    caught = 0
    for name, fname, old, new in MUTANTS:
        d = MUT / name
        if d.exists():
            shutil.rmtree(d)
        shutil.copytree(ORIG, d)
        f = d / fname
        text = f.read_text()
        if text.count(old) != 1:
            raise SystemExit(f"{name}: anchor matched {text.count(old)} times")
        f.write_text(text.replace(old, new))
        exe = d / "nd_mut"
        b = subprocess.run(["zig", "build-exe", "-OReleaseSafe", "--dep", "engine",
                            "-Mroot=" + str(REPO / "bench/profile/harness/netdiff_profile.zig"),
                            "-Mengine=" + str(d / "engine.zig"), "-lc", "--name", "nd_mut",
                            "-femit-bin=" + str(exe)], capture_output=True, text=True)
        if b.returncode != 0:
            print(f"{name}: DOES NOT COMPILE (not counted)\n{b.stderr[:400]}")
            continue
        r = subprocess.run([str(exe), "selftest", "--seeds", SEEDS, "--ops", OPS, "--check-every", "25"],
                           capture_output=True, text=True)
        ok = r.returncode != 0
        caught += ok
        why = (r.stderr.strip().splitlines() or ["(no stderr)"])[-1][:120]
        print(f"{name}: {'CAUGHT' if ok else 'SURVIVED'} (exit {r.returncode}) {why}")
    print(f"caught {caught} / {len(MUTANTS)}")


if __name__ == "__main__":
    main()
