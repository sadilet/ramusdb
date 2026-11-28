#!/usr/bin/env python3
"""Manual mutation survey of the shared-suffix SET (Phase 6.3b).

Applies one deliberately wrong edit at a time to src/engine/trie_index.zig, runs `zig build test`
(ReleaseSafe) and, if that passes, `zig build test-ownership -Dtier=regular` (ReleaseSafe), prints
whether the mutant was caught and by which step, and restores the file. Run from the repository
root with ZIG_GLOBAL_CACHE_DIR set. Takes about 5 minutes.
"""
import re
import shutil
import subprocess
import sys

SRC = "src/engine/trie_index.zig"
BAK = "bench/build/trie_index.zig.mutation-backup"

MUTANTS = [
    ("M1 skip releaseNode(shared)", "    self.releaseNode(shared, level); // shared: this only decrements, it never frees\n", ""),
    ("M2 release the shared table twice", "    self.releaseNode(shared, level); // shared: this only decrements, it never frees\n",
     "    self.releaseNode(shared, level);\n    self.releaseNode(shared, level);\n"),
    ("M3 root.len not updated on an insert", "    if (added) root.len += 1;\n    return if (added) .inserted else .updated;\n",
     "    return if (added) .inserted else .updated;\n"),
    ("M4 always report .updated", "    return if (added) .inserted else .updated;\n}\n\n/// Returns a new root equal to `root` without `key`.",
     "    return .updated;\n}\n\n/// Returns a new root equal to `root` without `key`."),
    ("M5 no errdefer freeEntry (leak on failure)", "    errdefer self.freeEntry(entry);\n\n    var added = false;\n    const suffix = try self.insertAt(shared",
     "    var added = false;\n    const suffix = try self.insertAt(shared"),
    ("M6 parent slot not written (suffix replaces the root)", "        p.node.slots(p.n)[p.pos] = .fromNode(suffix);\n        self.stats.suffix_writes += 1;\n",
     "        _ = p;\n        root.node = suffix;\n        self.stats.suffix_writes += 1;\n"),
    ("M7 walk treats refs == 2 as exclusive", "        if (node.refs != 1) {\n            self.stats.in_place_fallbacks += 1;\n            if (mode == .write) {",
     "        if (node.refs > 2) {\n            self.stats.in_place_fallbacks += 1;\n            if (mode == .write) {"),
    ("M8 suffix_writes counter not incremented", "        self.stats.suffix_writes += 1;\n    } else {\n        root.node = suffix;",
     "    } else {\n        root.node = suffix;"),
    ("M9 the shared table is released before the suffix is built",
     "    var added = false;\n    const suffix = try self.insertAt(shared, level, h, entry, &added);\n",
     "    var added = false;\n    self.releaseNode(shared, level);\n    const suffix = try self.insertAt(shared, level, h, entry, &added);\n"),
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
