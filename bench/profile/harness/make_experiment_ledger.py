#!/usr/bin/env python3
"""Generates the Phase 7 architecture-study trees (NOT production code).

Runs make_experiment_netdiff.py unchanged (bench/build/profile/netdiff/{ctl,origin}/, the Phase 7a
trees, so architecture A is exactly what 7a measured) and adds a third tree,
bench/build/profile/netdiff/ledger/: architecture B, a per-branch NET-CHANGE LEDGER.

ledger/ differs from production (src/engine/) as follows; everything else is verbatim:

  trie_index.zig  production + the 7a DIFF appendix (unused here) + a LEDGER appendix:
                  `EntryRef` (= *Entry), `getEntryExp` (a copy of `get` returning the entry instead
                  of its value), `entryKeyExp` / `entryValueExp` / `entryBytesExp`,
                  `retainEntryExp` / `releaseEntryExp` (the existing private retain/release),
                  `checkRefcountsExtraExp` (checkRefcounts with extra entry owners: the ledgers),
                  `pinnedEntriesExp` (bytes of extra-owned entries no root reaches).
                  No change to any existing function, the layout, Stats or the mutation paths.
  branch.zig      `Branch` gains `ledger: ?Ledger = null` (null = `main`, not a derivative).
                  `Ledger` = a hash map key -> Record{ baseline: ?EntryRef, kind }. A record exists
                  only while the key's current state differs from its fork-time state. `baseline` is
                  a RETAINED reference to the fork-time entry (key + value bytes), or null if the key
                  was absent at the fork. The map key is the baseline entry's own key bytes, or a
                  ledger-owned copy when the baseline is absent.
  engine.zig      * `createBranch` gives the new branch an empty ledger (no allocation);
                  * `Engine.set` / `Engine.del` route a derivative's writes to `ledgerSet` /
                    `ledgerDel` (noinline); `main` keeps the production path (one extra branch test);
                  * `deleteBranch` / `deinit` free the ledger (release baselines, free owned keys);
                  * `checkIndex` passes the ledgers' baseline references as extra owners;
                  * `diff(name, limit, ctx, emit)` enumerates the ledger (stored kinds), `diffByGet`
                    re-classifies each record with a lookup; `ledgerCheck`, `ledgerStats`,
                    `ledgerExtras` for the harness; `initWithOptions` (hash function, tests);
                  * ledger allocations go through `LedgerCounter` (an allocator wrapper that counts
                    the ledger's live bytes).

Reconciliation (atomicity by ordering; see BRANCH_NET_DIFF_LEDGER_RESEARCH.md):
  key has a record:   HAMT write first (may fail: nothing changed), then an infallible update or
                      removal of the record.
  key has no record:  the current entry IS the baseline (invariant). A same-value SET changes no net
                      state and creates no record. Otherwise: reserve map capacity and (absent
                      baseline) copy the key -- the only ledger allocations -- then retain the
                      baseline entry, then the HAMT write; on its failure the retain and the copy are
                      undone (infallible); on success the record is inserted with the reserved
                      capacity (infallible).

Every patch is anchored on an exact production string that must match once.
"""
from pathlib import Path

import make_experiment_netdiff as nd

LEDGER_TRIE_APPENDIX = r'''

// =====================================================================================
// Phase 7 architecture study, LEDGER EXPERIMENT (make_experiment_ledger.py). NOT production.
// Entry handles for an external net-change ledger; no change to any existing function.
// =====================================================================================

/// An entry (key + value, immutable) that an external owner may hold with `retainEntryExp`.
pub const EntryRef = *Entry;

/// As `get`, but returns the entry itself (null if absent).
pub fn getEntryExp(self: *const TrieIndex, root: Root, key: []const u8) ?*Entry {
    var node = root.node orelse return null;
    const h = self.hash_fn(self.seed, key);
    var level: u32 = 0;
    while (true) {
        if (level >= bucket_level) {
            for (node.slots(node.bits)) |slot| {
                const e = slot.entry();
                if (std.mem.eql(u8, e.key(), key)) return e;
            }
            return null;
        }
        const bit = @as(u32, 1) << fragment(h, level);
        if (node.bits & bit == 0) return null;
        const slot = node.slots(@popCount(node.bits))[@popCount(node.bits & (bit - 1))];
        if (slot.isEntry()) {
            const e = slot.entry();
            return if (std.mem.eql(u8, e.key(), key)) e else null;
        }
        node = slot.node();
        level += 1;
    }
}

pub fn entryKeyExp(e: *const Entry) []const u8 {
    return e.key();
}

pub fn entryValueExp(e: *const Entry) []const u8 {
    return e.value();
}

pub fn entryBytesExp(e: *const Entry) usize {
    return e.byteSize();
}

/// One more owner for `e` (an entry's own refs never affect in-place eligibility).
pub fn retainEntryExp(e: *Entry) void {
    retainEntry(e);
}

pub fn releaseEntryExp(self: *TrieIndex, e: *Entry) void {
    self.releaseEntry(e);
}

/// `checkRefcounts` with extra owners: every element of `extras` is one reference held outside
/// the trie (a ledger baseline). Refcounts must equal tree references plus extras, and live bytes
/// must equal what roots and extras reach.
pub fn checkRefcountsExtraExp(self: *const TrieIndex, roots: []const Root, extras: []const *Entry) CheckError!void {
    var checker: Checker = .{ .gpa = self.gpa };
    defer checker.deinit();
    for (roots) |root| {
        if (root.node) |node| try checker.visitNode(node, 0);
    }
    for (extras) |e| try checker.visitEntry(e);
    var reachable: usize = 0;
    var it = checker.map.valueIterator();
    while (it.next()) |tally| {
        if (tally.expected != tally.actual) return error.RefcountMismatch;
        reachable += tally.bytes;
    }
    if (reachable != self.stats.liveBytes()) return error.LiveBytesMismatch;
}

pub const PinnedExp = struct { entries: usize = 0, bytes: usize = 0 };

/// The distinct `extras` entries that no root reaches, and their bytes: memory kept alive only by
/// the ledgers. (Tables cannot be kept alive by a ledger: it holds no table references.)
pub fn pinnedEntriesExp(self: *const TrieIndex, roots: []const Root, extras: []const *Entry) Allocator.Error!PinnedExp {
    var census_result: Census = .{};
    var walker: CensusWalker = .{ .gpa = self.gpa, .census = &census_result };
    defer walker.deinit();
    for (roots) |root| {
        if (root.node) |node| {
            walker.seen_in_root.clearRetainingCapacity();
            try walker.walk(node, 0);
        }
    }
    var seen: AddrSet = .empty;
    defer seen.deinit(self.gpa);
    var r: PinnedExp = .{};
    for (extras) |e| {
        if (walker.entries.contains(@intFromPtr(e))) continue;
        if ((try seen.getOrPut(self.gpa, @intFromPtr(e))).found_existing) continue;
        r.entries += 1;
        r.bytes += e.byteSize();
    }
    return r;
}
'''

BRANCH_LEDGER = r'''
const std = @import("std");
const Index = @import("index.zig").Index;

/// (experiment) Net state of one key relative to the branch's fork point.
pub const Record = struct {
    /// The key's fork-time entry, retained by the ledger; null if the key was absent at the fork.
    baseline: ?Index.EntryRef,
    /// added (baseline null), updated (baseline and current present, values differ) or removed.
    kind: Index.DiffKind,
};

/// (experiment) Per-branch net-change ledger: only keys whose current state differs from the
/// fork-time state. Map keys: the baseline entry's key bytes, or a ledger-owned copy (baseline null).
pub const Ledger = struct {
    map: std.StringHashMapUnmanaged(Record) = .empty,
};
'''

ENGINE_APPENDIX = r'''

// --- (experiment) per-branch net-change ledger -----------------------------------------------

const Ledger = @import("branch.zig").Ledger;
const Record = @import("branch.zig").Record;

/// Allocator wrapper for the ledgers: counts their live bytes (map storage and owned key copies).
pub const LedgerCounter = struct {
    backing: Allocator,
    live_bytes: usize = 0,
    allocs: usize = 0,

    pub fn allocator(self: *LedgerCounter) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = lcAlloc, .resize = lcResize, .remap = lcRemap, .free = lcFree } };
    }
    fn lcAlloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *LedgerCounter = @ptrCast(@alignCast(ctx));
        const p = self.backing.rawAlloc(len, a, ra) orelse return null;
        self.live_bytes += len;
        self.allocs += 1;
        return p;
    }
    fn lcResize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *LedgerCounter = @ptrCast(@alignCast(ctx));
        if (!self.backing.rawResize(m, a, n, ra)) return false;
        self.live_bytes = self.live_bytes - m.len + n;
        return true;
    }
    fn lcRemap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *LedgerCounter = @ptrCast(@alignCast(ctx));
        const p = self.backing.rawRemap(m, a, n, ra) orelse return null;
        self.live_bytes = self.live_bytes - m.len + n;
        self.allocs += 1;
        return p;
    }
    fn lcFree(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *LedgerCounter = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(m, a, ra);
        self.live_bytes -= m.len;
    }
};

/// SET on a derivative branch. Ordering (no rollback beyond infallible undo):
///   record exists -> HAMT write (fallible, atomic) -> update / remove the record (infallible);
///   no record     -> same-value write: HAMT only; else reserve capacity + copy key (fallible,
///                    nothing visible changed) -> retain baseline -> HAMT write (on failure: release,
///                    free) -> insert the record into reserved capacity (infallible).
noinline fn ledgerSet(self: *Engine, b: *Branch, key: []const u8, value: []const u8) Error!void {
    const l = &b.ledger.?;
    if (l.map.getPtr(key)) |rec| {
        _ = try self.index.setConsuming(&b.root, key, value);
        if (rec.baseline) |base| {
            if (std.mem.eql(u8, Index.entryValueExp(base), value)) return self.ledgerDrop(l, key);
            rec.kind = .updated;
        } else rec.kind = .added;
        return;
    }
    // No record: the key's current state is its fork-time state.
    const base = self.index.getEntryExp(b.root, key);
    if (base) |e| {
        if (std.mem.eql(u8, Index.entryValueExp(e), value)) {
            _ = try self.index.setConsuming(&b.root, key, value);
            return;
        }
    }
    const la = self.ledger_counter.allocator();
    try l.map.ensureUnusedCapacity(la, 1);
    const owned: ?[]u8 = if (base == null) try la.dupe(u8, key) else null;
    errdefer if (owned) |k| la.free(k);
    if (base) |e| Index.retainEntryExp(e);
    errdefer if (base) |e| self.index.releaseEntryExp(e);
    _ = try self.index.setConsuming(&b.root, key, value);
    const k: []const u8 = if (base) |e| Index.entryKeyExp(e) else owned.?;
    l.map.putAssumeCapacityNoClobber(k, .{ .baseline = base, .kind = if (base == null) .added else .updated });
}

/// DEL on a derivative branch; same ordering as `ledgerSet`.
noinline fn ledgerDel(self: *Engine, b: *Branch, key: []const u8) Error!bool {
    const l = &b.ledger.?;
    if (l.map.getPtr(key)) |rec| {
        if ((try self.index.deleteConsuming(&b.root, key)) != .removed) return false;
        if (rec.baseline == null) self.ledgerDrop(l, key) else rec.kind = .removed;
        return true;
    }
    const base = self.index.getEntryExp(b.root, key) orelse return false; // a miss changes nothing
    try l.map.ensureUnusedCapacity(self.ledger_counter.allocator(), 1);
    Index.retainEntryExp(base);
    errdefer self.index.releaseEntryExp(base);
    const r = try self.index.deleteConsuming(&b.root, key);
    std.debug.assert(r == .removed);
    l.map.putAssumeCapacityNoClobber(Index.entryKeyExp(base), .{ .baseline = base, .kind = .removed });
    return true;
}

/// Removes the record of `key` (the current state equals the baseline again). Infallible.
fn ledgerDrop(self: *Engine, l: *Ledger, key: []const u8) void {
    const kv = l.map.fetchRemove(key).?;
    if (kv.value.baseline) |e| self.index.releaseEntryExp(e) else self.ledger_counter.allocator().free(@constCast(kv.key));
}

/// Releases every baseline and owned key, then the map. Infallible.
fn ledgerFree(self: *Engine, l: *Ledger) void {
    const la = self.ledger_counter.allocator();
    var it = l.map.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.baseline) |base| self.index.releaseEntryExp(base) else la.free(@constCast(e.key_ptr.*));
    }
    l.map.deinit(la);
}

/// Net changes of `name` since its fork point: at most `limit`, passed to `emit(ctx, kind, key)`.
/// Returns `more`. Enumerates the ledger with the stored kinds; no trie access, no allocation.
pub fn diff(
    self: *const Engine,
    name: []const u8,
    limit: usize,
    ctx: anytype,
    comptime emit: fn (@TypeOf(ctx), Index.DiffKind, []const u8) void,
) Error!bool {
    const b = self.branches.getPtr(name) orelse return error.BranchNotFound;
    const l = &(b.ledger orelse return error.NotDerivative);
    var left = limit;
    var it = l.map.iterator();
    while (it.next()) |e| {
        if (left == 0) return true;
        left -= 1;
        emit(ctx, e.value_ptr.kind, e.key_ptr.*);
    }
    return false;
}

/// As `diff`, but classifies each record by looking the key up in the current root (what a ledger
/// without stored kinds would cost).
pub fn diffByGet(
    self: *const Engine,
    name: []const u8,
    limit: usize,
    ctx: anytype,
    comptime emit: fn (@TypeOf(ctx), Index.DiffKind, []const u8) void,
) Error!bool {
    const b = self.branches.getPtr(name) orelse return error.BranchNotFound;
    const l = &(b.ledger orelse return error.NotDerivative);
    var left = limit;
    var it = l.map.iterator();
    while (it.next()) |e| {
        if (left == 0) return true;
        left -= 1;
        const cur = self.index.getEntryExp(b.root, e.key_ptr.*);
        const kind: Index.DiffKind = if (e.value_ptr.baseline == null) .added else if (cur == null) .removed else .updated;
        emit(ctx, kind, e.key_ptr.*);
    }
    return false;
}

pub const LedgerStats = struct { records: usize, bytes: usize, allocs: usize };

pub fn ledgerStats(self: *const Engine) LedgerStats {
    var n: usize = 0;
    var it = self.branches.valueIterator();
    while (it.next()) |b| {
        if (b.ledger) |l| n += l.map.count();
    }
    return .{ .records = n, .bytes = self.ledger_counter.live_bytes, .allocs = self.ledger_counter.allocs };
}

/// Every baseline reference held by any ledger (one element per reference). Caller frees.
pub fn ledgerExtras(self: *const Engine) Allocator.Error![]Index.EntryRef {
    var n: usize = 0;
    var it0 = self.branches.valueIterator();
    while (it0.next()) |b| {
        if (b.ledger) |l| {
            var vi = l.map.valueIterator();
            while (vi.next()) |r| n += @intFromBool(r.baseline != null);
        }
    }
    const out = try self.gpa.alloc(Index.EntryRef, n);
    var i: usize = 0;
    var it = self.branches.valueIterator();
    while (it.next()) |b| {
        if (b.ledger) |l| {
            var vi = l.map.valueIterator();
            while (vi.next()) |r| {
                if (r.baseline) |e| {
                    out[i] = e;
                    i += 1;
                }
            }
        }
    }
    return out;
}

/// Invariant check for tests: every record differs from the current state, with the right kind,
/// and a record with a baseline is keyed by the baseline's own key.
pub fn ledgerCheck(self: *const Engine) error{LedgerInvariant}!void {
    var it = self.branches.valueIterator();
    while (it.next()) |b| {
        const l = b.ledger orelse continue;
        var mi = l.map.iterator();
        while (mi.next()) |e| {
            const cur = self.index.getEntryExp(b.root, e.key_ptr.*);
            const r = e.value_ptr.*;
            if (r.baseline) |base| {
                if (!std.mem.eql(u8, Index.entryKeyExp(base), e.key_ptr.*)) return error.LedgerInvariant;
                if (Index.entryKeyExp(base).ptr != e.key_ptr.*.ptr) return error.LedgerInvariant;
                if (cur) |c| {
                    if (r.kind != .updated or std.mem.eql(u8, Index.entryValueExp(c), Index.entryValueExp(base))) return error.LedgerInvariant;
                } else if (r.kind != .removed) return error.LedgerInvariant;
            } else {
                if (cur == null or r.kind != .added) return error.LedgerInvariant;
            }
        }
    }
}
'''


def engine_ledger(src: str) -> str:
    p = nd.patch
    s = src
    s = p(s, "    BranchNotFound,\n    BranchAlreadyExists,\n} || Allocator.Error;",
          "    BranchNotFound,\n    BranchAlreadyExists,\n    /// (experiment) DIFF on a branch without a ledger (`main`).\n    NotDerivative,\n} || Allocator.Error;",
          "error set")
    s = p(s, "gpa: Allocator,\nindex: *Index,\n",
          "gpa: Allocator,\nindex: *Index,\n/// (experiment) Counts the ledgers' allocations; heap-allocated so the Engine value can move.\nledger_counter: *LedgerCounter,\n",
          "fields")
    s = p(s, "pub fn init(gpa: Allocator) Allocator.Error!Engine {\n    var engine: Engine = .{\n        .gpa = gpa,\n        .index = try Index.create(gpa),\n        .branches = .empty,\n    };",
          "pub fn init(gpa: Allocator) Allocator.Error!Engine {\n    return initWithOptions(gpa, .{});\n}\n\n"
          "/// (experiment) As `init`, with index options (hash function) for collision tests.\n"
          "pub fn initWithOptions(gpa: Allocator, options: Index.Options) Allocator.Error!Engine {\n"
          "    const counter = try gpa.create(LedgerCounter);\n    errdefer gpa.destroy(counter);\n    counter.* = .{ .backing = gpa };\n"
          "    var engine: Engine = .{\n        .gpa = gpa,\n        .index = try Index.createWithOptions(gpa, options),\n        .branches = .empty,\n        .ledger_counter = counter,\n    };",
          "init")
    s = p(s, "        self.index.release(branch.root);\n        self.gpa.free(branch.name);\n    }\n    self.branches.deinit(self.gpa);\n    self.index.deinit();\n",
          "        self.index.release(branch.root);\n        if (branch.ledger) |*l| self.ledgerFree(l);\n        self.gpa.free(branch.name);\n    }\n"
          "    self.branches.deinit(self.gpa);\n    self.index.deinit();\n    // (experiment) leak check of the ledgers, as Index.deinit checks the index\n    std.debug.assert(self.ledger_counter.live_bytes == 0);\n    self.gpa.destroy(self.ledger_counter);\n",
          "deinit")
    s = p(s, ".{ .name = owned_name, .root = source.root });",
          ".{ .name = owned_name, .root = source.root, .ledger = .{} });",
          "createBranch")
    s = p(s, "    self.index.release(removed.value.root);\n",
          "    self.index.release(removed.value.root);\n    var gone = removed.value;\n    if (gone.ledger) |*l| self.ledgerFree(l);\n",
          "deleteBranch")
    s = p(s, "    const b = self.branches.getPtr(branch) orelse return error.BranchNotFound;\n    _ = try self.index.setConsuming(&b.root, key, value);\n",
          "    const b = self.branches.getPtr(branch) orelse return error.BranchNotFound;\n    if (b.ledger != null) return self.ledgerSet(b, key, value);\n    _ = try self.index.setConsuming(&b.root, key, value);\n",
          "set")
    s = p(s, "    const b = self.branches.getPtr(branch) orelse return error.BranchNotFound;\n    return (try self.index.deleteConsuming(&b.root, key)) == .removed;\n",
          "    const b = self.branches.getPtr(branch) orelse return error.BranchNotFound;\n    if (b.ledger != null) return self.ledgerDel(b, key);\n    return (try self.index.deleteConsuming(&b.root, key)) == .removed;\n",
          "del")
    s = p(s, "    const roots = try self.collectRoots();\n    defer self.gpa.free(roots);\n    return self.index.checkRefcounts(roots);\n",
          "    const roots = try self.collectRoots();\n    defer self.gpa.free(roots);\n    const extras = try self.ledgerExtras();\n    defer self.gpa.free(extras);\n    return self.index.checkRefcountsExtraExp(roots, extras);\n",
          "checkIndex")
    return s + ENGINE_APPENDIX


def branch_ledger(src: str) -> str:
    s = nd.patch(src, "const Root = @import(\"index.zig\").Root;\n",
                 "const Root = @import(\"index.zig\").Root;\n" + BRANCH_LEDGER, "branch imports")
    return nd.patch(s, "    root: Root,\n};",
                    "    root: Root,\n    /// (experiment) Net changes since the fork; null for `main` (not a derivative).\n    ledger: ?Ledger = null,\n};",
                    "Branch struct")


def main() -> None:
    nd.main()
    files = {name: (nd.SRC / name).read_text() for name in ("engine.zig", "branch.zig", "index.zig", "trie_index.zig")}
    d = nd.OUT / "ledger"
    d.mkdir(parents=True, exist_ok=True)
    (d / "index.zig").write_text(files["index.zig"])
    (d / "trie_index.zig").write_text(files["trie_index.zig"] + nd.DIFF_APPENDIX + LEDGER_TRIE_APPENDIX)
    (d / "engine.zig").write_text(engine_ledger(files["engine.zig"]))
    (d / "branch.zig").write_text(branch_ledger(files["branch.zig"]))
    print(f"wrote {d}")
    # Variant B' (ledger_arr/): the same ledger on std.StringArrayHashMapUnmanaged (swap-remove, no
    # tombstones) instead of std.StringHashMapUnmanaged. Design and ordering are unchanged.
    a = nd.OUT / "ledger_arr"
    a.mkdir(parents=True, exist_ok=True)
    for name in ("index.zig", "trie_index.zig"):
        (a / name).write_text((d / name).read_text())
    (a / "branch.zig").write_text(nd.patch((d / "branch.zig").read_text(),
        "map: std.StringHashMapUnmanaged(Record) = .empty,", "map: std.StringArrayHashMapUnmanaged(Record) = .empty,", "array map type"))
    e = (d / "engine.zig").read_text()
    e = nd.patch(e, "    const kv = l.map.fetchRemove(key).?;", "    const kv = l.map.fetchSwapRemove(key).?;", "swap remove")
    e = nd.patch(e, "            var vi = l.map.valueIterator();\n            while (vi.next()) |r| n += @intFromBool(r.baseline != null);",
                 "            for (l.map.values()) |r| n += @intFromBool(r.baseline != null);", "extras count")
    e = nd.patch(e, "            var vi = l.map.valueIterator();\n            while (vi.next()) |r| {\n                if (r.baseline) |e| {",
                 "            for (l.map.values()) |r| {\n                if (r.baseline) |e| {", "extras fill")
    (a / "engine.zig").write_text(e)
    print(f"wrote {a}")


if __name__ == "__main__":
    main()
