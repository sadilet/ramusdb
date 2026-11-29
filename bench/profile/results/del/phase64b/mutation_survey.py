#!/usr/bin/env python3
"""Manual mutation survey of the shared-suffix DEL (Phase 6.4b).

Applies one deliberately wrong edit at a time to src/engine/trie_index.zig, runs `zig build test`
(ReleaseSafe) and, if that passes, `zig build test-ownership -Dtier=regular` (ReleaseSafe), prints
whether the mutant was caught and by which step, and restores the file. Run from the repository
root. Same procedure as results/branch/phase63b/mutation_survey.py (Phase 6.3b).
"""
import re
import shutil
import subprocess
import sys

SRC = "src/engine/trie_index.zig"
BAK = "bench/build/trie_index.zig.mutation-backup"

REL = "    self.releaseNode(shared, level); // shared: this only decrements, it never frees\n    root.len -= 1;\n    self.stats.in_place_delete_fallbacks += 1;\n    self.stats.suffix_deletes += 1;\n"
MUTANTS = [
    ("M1 skip releaseNode(shared)", REL, REL.replace("    self.releaseNode(shared, level); // shared: this only decrements, it never frees\n", "")),
    ("M2 release the shared table twice", REL, "    self.releaseNode(shared, level);\n" + REL),
    ("M3 root.len not updated (suffix)", REL, REL.replace("    root.len -= 1;\n", "")),
    ("M4 no reference taken for the collapsed entry", "            retainEntry(e);\n            var top: u32 = level - 1;\n", "            var top: u32 = level - 1;\n"),
    ("M5 no climb over exclusive one-slot tables", "while (top > 0 and path[top].n == 1) top -= 1;", "while (false and top > 0 and path[top].n == 1) top -= 1;"),
    ("M6 climbed-over tables not freed", "            for (top + 1..level) |lvl| self.freeNode(path[lvl].node, path[lvl].n);\n", "            for (top + 1..level) |lvl| _ = lvl;\n"),
    ("M7 collapsed entry stored into the parent, not the climb target",
     "            path[top].node.slots(path[top].n)[path[top].pos] = .fromEntry(e);\n",
     "            path[level - 1].node.slots(path[level - 1].n)[path[level - 1].pos] = .fromEntry(e);\n"),
    ("M8 walk treats refs == 2 as exclusive", "        if (node.refs != 1) {\n            // `path[0..level]`", "        if (node.refs > 2) {\n            // `path[0..level]`"),
    ("M9 counter updated before the fallible removeAt",
     "    if (level == 0) return self.deleteWholePath(root, key, h);\n    switch (try self.removeAt(shared, level, h, key)) {\n        .not_found => {\n            self.stats.in_place_delete_fallbacks += 1;\n            return .absent;\n        },",
     "    if (level == 0) return self.deleteWholePath(root, key, h);\n    self.stats.in_place_delete_fallbacks += 1;\n    switch (try self.removeAt(shared, level, h, key)) {\n        .not_found => {\n            return .absent;\n        },"),
    ("M10 suffix_deletes not incremented", REL, REL.replace("    self.stats.suffix_deletes += 1;\n", "")),
    ("M11 shared table released before the suffix is built",
     "    if (level == 0) return self.deleteWholePath(root, key, h);\n    switch (try self.removeAt(shared, level, h, key)) {",
     "    if (level == 0) return self.deleteWholePath(root, key, h);\n    self.releaseNode(shared, level);\n    switch (try self.removeAt(shared, level, h, key)) {"),
    ("M12 whole-path route: old root not released", "    self.releaseNode(old, 0);\n    root.len -= 1;\n", "    root.len -= 1;\n"),
    ("M13 whole-path route: root.len not updated", "    self.releaseNode(old, 0);\n    root.len -= 1;\n", "    self.releaseNode(old, 0);\n"),
    ("M14 shared root taken as the parent of itself (no whole-path route)",
     "    if (level == 0) return self.deleteWholePath(root, key, h);\n", "    if (level == 0 and false) return self.deleteWholePath(root, key, h);\n"),
    ("M15 miss below a shared table reported as removed",
     "        .not_found => {\n            self.stats.in_place_delete_fallbacks += 1;\n            return .absent;\n        },\n        .empty => return self.deleteWholePath(root, key, h),",
     "        .not_found => {\n            self.stats.in_place_delete_fallbacks += 1;\n            return .removed;\n        },\n        .empty => return self.deleteWholePath(root, key, h),"),
]


def run(cmd):
    r = subprocess.run(cmd, capture_output=True, text=True)
    out = r.stdout + r.stderr
    m = re.findall(r"(\d+)/(\d+) tests? passed", out)
    return r.returncode, (m[-1] if m else None), out


def main():
    only = sys.argv[1:]  # optional mutant prefixes to run, e.g. M6
    shutil.copy(SRC, BAK)
    orig = open(SRC).read()
    results = []
    try:
        for name, a, b in MUTANTS:
            if only and not any(name.startswith(o) for o in only):
                continue
            if orig.count(a) != 1:
                print(f"{name}: PATTERN NOT UNIQUE ({orig.count(a)}), skipped")
                results.append((name, "skipped"))
                continue
            open(SRC, "w").write(orig.replace(a, b))
            rc, m, out = run(["zig", "build", "test", "-Doptimize=ReleaseSafe", "--summary", "all"])
            if rc != 0 and not m:
                results.append((name, "INVALID MUTANT (does not compile), not counted"))
            elif rc != 0:
                results.append((name, f"CAUGHT by zig build test (suite failed, {m[0]}/{m[1]} passed)"))
            else:
                rc2, m2, out2 = run(["zig", "build", "test-ownership", "-Dtier=regular", "-Doptimize=ReleaseSafe", "--summary", "all"])
                if rc2 != 0:
                    results.append((name, "caught only by test-ownership regular"))
                else:
                    results.append((name, "SURVIVED"))
            print(name, "->", results[-1][1], flush=True)
    finally:
        shutil.copy(BAK, SRC)
    print()
    for name, r in results:
        print(f"{name:62s} {r}")


main()
