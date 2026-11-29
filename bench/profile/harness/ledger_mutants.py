#!/usr/bin/env python3
"""Mutation survey for the net-change ledger prototype (Phase 7 architecture study; experiment only).

Each mutant is one deliberate defect in the generated ledger tree (bench/build/profile/netdiff/ledger/,
which must exist: archstudy_bench.sh build), written to bench/build/profile/netdiff/lmut/<name>/,
compiled ReleaseSafe with archstudy_profile.zig and run with a short selftest (random allocation
failures included) and a short allocation-failure sweep. Caught = either fails. Production is never
touched.   usage: ledger_mutants.py [seeds] [ops] [tree: ledger | ledger_arr]
"""
import shutil
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
SEEDS = sys.argv[1] if len(sys.argv) > 1 else "20"
OPS = sys.argv[2] if len(sys.argv) > 2 else "500"
TREE = sys.argv[3] if len(sys.argv) > 3 else "ledger"  # or ledger_arr (variant B')
LED = REPO / "bench" / "build" / "profile" / "netdiff" / TREE
MUT = REPO / "bench" / "build" / "profile" / "netdiff" / ("lmut_" + TREE)
E = "engine.zig"

MUTANTS = [
    ("revert_record_not_dropped", [(E,
        "            if (std.mem.eql(u8, Index.entryValueExp(base), value)) return self.ledgerDrop(l, key);\n            rec.kind = .updated;",
        "            _ = base;\n            rec.kind = .updated;")]),
    ("kind_not_updated_after_remove", [(E,
        "            if (std.mem.eql(u8, Index.entryValueExp(base), value)) return self.ledgerDrop(l, key);\n            rec.kind = .updated;",
        "            if (std.mem.eql(u8, Index.entryValueExp(base), value)) return self.ledgerDrop(l, key);")]),
    ("insert_delete_not_dropped", [(E,
        "        if (rec.baseline == null) self.ledgerDrop(l, key) else rec.kind = .removed;",
        "        rec.kind = .removed;")]),
    ("baseline_not_retained", [(E,
        "    if (base) |e| Index.retainEntryExp(e);\n    errdefer if (base) |e| self.index.releaseEntryExp(e);\n    _ = try self.index.setConsuming(&b.root, key, value);",
        "    _ = try self.index.setConsuming(&b.root, key, value);")]),
    ("baseline_read_after_write", [(E,
        "    // No record: the key's current state is its fork-time state.\n    const base = self.index.getEntryExp(b.root, key);",
        "    // No record: the key's current state is its fork-time state.\n    _ = try self.index.setConsuming(&b.root, key, value);\n    const base = self.index.getEntryExp(b.root, key);")]),
    ("drop_does_not_release", [(E,
        "    if (kv.value.baseline) |e| self.index.releaseEntryExp(e) else self.ledger_counter.allocator().free(@constCast(kv.key));",
        "    if (kv.value.baseline == null) self.ledger_counter.allocator().free(@constCast(kv.key));")]),
    ("no_undo_on_hamt_failure_set", [(E,
        "    if (base) |e| Index.retainEntryExp(e);\n    errdefer if (base) |e| self.index.releaseEntryExp(e);\n",
        "    if (base) |e| Index.retainEntryExp(e);\n")]),
    ("no_undo_on_hamt_failure_del", [(E,
        "    Index.retainEntryExp(base);\n    errdefer self.index.releaseEntryExp(base);\n",
        "    Index.retainEntryExp(base);\n")]),
    ("reserve_after_hamt_write", [(E,
        "    const la = self.ledger_counter.allocator();\n    try l.map.ensureUnusedCapacity(la, 1);\n",
        "    const la = self.ledger_counter.allocator();\n"),
        (E,
        "    _ = try self.index.setConsuming(&b.root, key, value);\n    const k: []const u8 = if (base) |e| Index.entryKeyExp(e) else owned.?;",
        "    _ = try self.index.setConsuming(&b.root, key, value);\n    try l.map.ensureUnusedCapacity(la, 1);\n    const k: []const u8 = if (base) |e| Index.entryKeyExp(e) else owned.?;")]),
    ("owned_key_leaked_on_failure", [(E,
        "    errdefer if (owned) |k| la.free(k);\n",
        "")]),
    ("ledger_not_freed_on_delete_branch", [(E,
        "    var gone = removed.value;\n    if (gone.ledger) |*l| self.ledgerFree(l);\n",
        "")]),
    ("limit_off_by_one", [(E,
        "    var it = l.map.iterator();\n    while (it.next()) |e| {\n        if (left == 0) return true;\n        left -= 1;\n        emit(ctx, e.value_ptr.kind, e.key_ptr.*);",
        "    var it = l.map.iterator();\n    while (it.next()) |e| {\n        if (left <= 1) return true;\n        left -= 1;\n        emit(ctx, e.value_ptr.kind, e.key_ptr.*);")]),
]


def main() -> None:
    caught = 0
    for name, edits in MUTANTS:
        d = MUT / name
        if d.exists():
            shutil.rmtree(d)
        shutil.copytree(LED, d)
        for fname, old, new in edits:
            f = d / fname
            text = f.read_text()
            if text.count(old) != 1:
                raise SystemExit(f"{name}: anchor matched {text.count(old)} times")
            f.write_text(text.replace(old, new))
        exe = d / "as_mut"
        b = subprocess.run(["zig", "build-exe", "-OReleaseSafe", "--dep", "engine",
                            "-Mroot=" + str(REPO / "bench/profile/harness/archstudy_profile.zig"),
                            "-Mengine=" + str(d / "engine.zig"), "-lc", "--name", "as_mut",
                            "-femit-bin=" + str(exe)], capture_output=True, text=True)
        if b.returncode != 0:
            print(f"{name}: DOES NOT COMPILE (not counted)\n{b.stderr[:600]}")
            continue
        r1 = subprocess.run([str(exe), "selftest", "--seeds", SEEDS, "--ops", OPS, "--check-every", "25", "--fail-pct", "10"],
                            capture_output=True, text=True)
        r2 = subprocess.run([str(exe), "sweep", "--seeds", "3", "--ops", "30"], capture_output=True, text=True)
        ok = r1.returncode != 0 or r2.returncode != 0
        caught += ok
        why = []
        for tag, r in (("selftest", r1), ("sweep", r2)):
            if r.returncode != 0:
                lines = [l for l in r.stderr.strip().splitlines() if l.startswith("error:") or "changed" in l or "mismatch" in l]
                why.append(f"{tag}: {(lines or ['exit %d' % r.returncode])[0][:90]}")
        print(f"{name}: {'CAUGHT' if ok else 'SURVIVED'} {'; '.join(why)}")
    print(f"caught {caught} / {len(MUTANTS)}")


if __name__ == "__main__":
    main()
