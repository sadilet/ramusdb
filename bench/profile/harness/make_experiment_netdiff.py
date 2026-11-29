#!/usr/bin/env python3
"""Generates the Phase 7a net-DIFF experiment copies of the engine (NOT production code).

Production is never modified. Two module trees are written to bench/build/profile/netdiff/
(git-ignored), each holding engine.zig, branch.zig, index.zig and trie_index.zig:

  ctl/     control: all four files verbatim from src/engine/, except that trie_index.zig has the
           experiment DIFF code APPENDED (nothing in ctl calls it; Zig compiles only what is
           referenced, so the ctl binary's engine code is the production code).
  origin/  experiment: trie_index.zig and index.zig as in ctl; branch.zig gains a field
           `origin: ?Root`; engine.zig is patched so that
             * `BRANCH` stores the source's root as the new branch's origin and retains it a
               second time (one reference for `root`, one for `origin`);
             * the default branch `main` has no origin (`null`): `diff` returns NotDerivative;
             * `deleteBranch` and `deinit` release the origin as well;
             * `collectRoots` (used by checkIndex / census) returns roots AND origins, so the
               exact refcount and leak checks count the origins as owners;
             * `initWithOptions` lets the harness choose the hash function (collision tests);
             * `diffRoots` / `diff` resolve a branch name to (origin, current) and run the
               experiment traversal with LIMIT semantics (stop at the (limit+1)-th change).
           `Engine.set`, `Engine.del`, `Index.*` mutation code, `Stats` and the node layout are
           untouched in both trees.

Appended to trie_index.zig (both trees): `diffExp` (variants b0 structural / b1 no table skip /
b2 no pointer equality), `diffLookupExp` (enumerate + `get`, the lookup baseline), `DiffKind`,
`DiffVariant`, `DiffCounts`.

Every patch is anchored on an exact string of the production source that must match exactly once.
"""
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
SRC = REPO / "src" / "engine"
OUT = REPO / "bench" / "build" / "profile" / "netdiff"


def patch(text: str, old: str, new: str, what: str) -> str:
    n = text.count(old)
    if n != 1:
        raise SystemExit(f"anchor for {what!r} matched {n} times (expected 1): production changed?")
    return text.replace(old, new)


DIFF_APPENDIX = r'''

// =====================================================================================
// Phase 7a EXPERIMENT (bench/profile/harness/make_experiment_netdiff.py). NOT production.
// Read-only comparison of two roots of this index. No allocation, no reference-count write.
// =====================================================================================

pub const DiffKind = enum { added, updated, removed };

pub const DiffVariant = enum {
    /// Structural: skip equal table pointers and equal raw slots.
    b0,
    /// Skip equal raw *entry* slots, but descend into equal tables (isolates table sharing).
    b1,
    /// No pointer equality at all: every entry pair is byte-compared (aligned naive comparison).
    b2,
};

/// Work counters, filled only when `counting` is true.
pub const DiffCounts = struct {
    table_pairs: u64 = 0,
    slots: u64 = 0,
    entry_pairs: u64 = 0,
    key_bytes: u64 = 0,
    value_bytes: u64 = 0,
    one_sided_tables: u64 = 0,
    entry_vs_table_a: u64 = 0,
    entry_vs_table_b: u64 = 0,
    bucket_pairs: u64 = 0,
    bucket_key_cmps: u64 = 0,
    emitted: u64 = 0,

    pub fn add(self: *DiffCounts, o: DiffCounts) void {
        inline for (comptime std.meta.fieldNames(DiffCounts)) |name| @field(self, name) += @field(o, name);
    }
};

pub const DiffStop = error{Stop};

/// Calls `emit(ctx, kind, key)` once per logical difference from `a` to `b` (kinds relative to
/// `a`: `added` = only in `b`). Unspecified order. `emit` may return `error.Stop` to end the walk.
pub fn diffExp(
    self: *const TrieIndex,
    a: Root,
    b: Root,
    comptime variant: DiffVariant,
    comptime counting: bool,
    counts: *DiffCounts,
    ctx: anytype,
    comptime emit: fn (@TypeOf(ctx), DiffKind, []const u8) DiffStop!void,
) DiffStop!void {
    _ = self;
    const W = DiffWalker(@TypeOf(ctx), variant, counting, emit);
    var w: W = .{ .ctx = ctx, .c = counts };
    if (variant != .b2 and a.node == b.node) return;
    const na = a.node orelse {
        if (b.node) |nb| try w.allNode(nb, 0, .added);
        return;
    };
    const nb = b.node orelse return w.allNode(na, 0, .removed);
    try w.tables(na, nb, 0);
}

fn DiffWalker(
    comptime Ctx: type,
    comptime variant: DiffVariant,
    comptime counting: bool,
    comptime emit: fn (Ctx, DiffKind, []const u8) DiffStop!void,
) type {
    return struct {
        ctx: Ctx,
        c: *DiffCounts,

        const W = @This();

        fn out(w: *W, kind: DiffKind, key: []const u8) DiffStop!void {
            if (counting) w.c.emitted += 1;
            try emit(w.ctx, kind, key);
        }

        /// Every entry under `s`; a table in `s` is at `level`.
        fn allSlot(w: *W, s: Slot, level: u32, kind: DiffKind) DiffStop!void {
            if (s.isEntry()) return w.out(kind, s.entry().key());
            return w.allNode(s.node(), level, kind);
        }

        fn allNode(w: *W, node: *Node, level: u32, kind: DiffKind) DiffStop!void {
            if (counting) w.c.one_sided_tables += 1;
            const n = node.slotCount(level);
            for (node.slots(n)) |s| try w.allSlot(s, level + 1, kind);
        }

        fn keyEq(w: *W, x: *Entry, y: *Entry) bool {
            if (counting) w.c.key_bytes += x.key_len;
            return std.mem.eql(u8, x.key(), y.key());
        }

        fn sameKey(w: *W, x: *Entry, y: *Entry) bool {
            if (variant != .b2 and x == y) return true;
            return w.keyEq(x, y);
        }

        fn valueEq(w: *W, x: *Entry, y: *Entry) bool {
            if (variant != .b2 and x == y) return true;
            if (counting) w.c.value_bytes += x.value_len;
            return std.mem.eql(u8, x.value(), y.value());
        }

        fn entries(w: *W, x: *Entry, y: *Entry) DiffStop!void {
            if (counting) w.c.entry_pairs += 1;
            if (w.sameKey(x, y)) {
                if (!w.valueEq(x, y)) try w.out(.updated, y.key());
            } else {
                try w.out(.removed, x.key());
                try w.out(.added, y.key());
            }
        }

        const Match = struct { e: *Entry, e_in_a: bool, found: bool = false };

        /// The single entry `e` (side a if `e_in_a`) against the table `node` at `level` (other side).
        fn entryVsTable(w: *W, e: *Entry, node: *Node, level: u32, e_in_a: bool) DiffStop!void {
            if (counting) {
                if (e_in_a) w.c.entry_vs_table_a += 1 else w.c.entry_vs_table_b += 1;
            }
            var m: Match = .{ .e = e, .e_in_a = e_in_a };
            try w.matchWalk(&m, node, level);
            if (!m.found) try w.out(if (e_in_a) .removed else .added, e.key());
        }

        fn matchWalk(w: *W, m: *Match, node: *Node, level: u32) DiffStop!void {
            const n = node.slotCount(level);
            for (node.slots(n)) |s| {
                if (!s.isEntry()) {
                    try w.matchWalk(m, s.node(), level + 1);
                    continue;
                }
                const x = s.entry();
                if (!m.found and w.sameKey(x, m.e)) {
                    m.found = true;
                    const same = if (m.e_in_a) w.valueEq(m.e, x) else w.valueEq(x, m.e);
                    if (!same) try w.out(.updated, x.key());
                } else {
                    try w.out(if (m.e_in_a) .added else .removed, x.key());
                }
            }
        }

        fn findIn(w: *W, group: []Slot, e: *Entry) ?*Entry {
            if (variant != .b2) {
                for (group) |s| {
                    if (s.entry() == e) return e;
                }
            }
            for (group) |s| {
                if (counting) w.c.bucket_key_cmps += 1;
                if (w.keyEq(s.entry(), e)) return s.entry();
            }
            return null;
        }

        /// Hash-exhausted buckets: sets of entries with one full hash; order is history-dependent.
        fn buckets(w: *W, ba: *Node, bb: *Node) DiffStop!void {
            if (counting) w.c.bucket_pairs += 1;
            const sa = ba.slots(ba.bits);
            const sb = bb.slots(bb.bits);
            for (sa) |s| {
                const x = s.entry();
                const y = w.findIn(sb, x) orelse {
                    try w.out(.removed, x.key());
                    continue;
                };
                if (!w.valueEq(x, y)) try w.out(.updated, y.key());
            }
            for (sb) |s| {
                const y = s.entry();
                if (w.findIn(sa, y) == null) try w.out(.added, y.key());
            }
        }

        fn tables(w: *W, ta: *Node, tb: *Node, level: u32) DiffStop!void {
            if (variant == .b0 and ta == tb) return;
            if (level >= bucket_level) return w.buckets(ta, tb);
            if (counting) w.c.table_pairs += 1;
            const sa = ta.slots(@popCount(ta.bits));
            const sb = tb.slots(@popCount(tb.bits));
            var bits = ta.bits | tb.bits;
            var ia: usize = 0;
            var ib: usize = 0;
            while (bits != 0) {
                const bit = @as(u32, 1) << @intCast(@ctz(bits));
                bits &= bits - 1;
                const in_a = ta.bits & bit != 0;
                const in_b = tb.bits & bit != 0;
                if (counting) w.c.slots += 1;
                if (in_a and in_b) {
                    const x = sa[ia];
                    const y = sb[ib];
                    ia += 1;
                    ib += 1;
                    if (x.raw == y.raw) {
                        if (variant == .b0) continue;
                        if (variant == .b1 and x.isEntry()) continue;
                    }
                    try w.pair(x, y, level + 1);
                } else if (in_a) {
                    const x = sa[ia];
                    ia += 1;
                    try w.allSlot(x, level + 1, .removed);
                } else {
                    const y = sb[ib];
                    ib += 1;
                    try w.allSlot(y, level + 1, .added);
                }
            }
        }

        fn pair(w: *W, x: Slot, y: Slot, level: u32) DiffStop!void {
            if (x.isEntry() and y.isEntry()) return w.entries(x.entry(), y.entry());
            if (x.isEntry()) return w.entryVsTable(x.entry(), y.node(), level, true);
            if (y.isEntry()) return w.entryVsTable(y.entry(), x.node(), level, false);
            return w.tables(x.node(), y.node(), level);
        }
    };
}

/// Lookup baseline: enumerate `a` and `get` every key in `b`, then enumerate `b` and `get` in `a`.
pub fn diffLookupExp(
    self: *const TrieIndex,
    a: Root,
    b: Root,
    ctx: anytype,
    comptime emit: fn (@TypeOf(ctx), DiffKind, []const u8) DiffStop!void,
) DiffStop!void {
    if (a.node) |n| try self.lookupWalk(n, 0, b, true, ctx, emit);
    if (b.node) |n| try self.lookupWalk(n, 0, a, false, ctx, emit);
}

fn lookupWalk(
    self: *const TrieIndex,
    node: *Node,
    level: u32,
    other: Root,
    a_side: bool,
    ctx: anytype,
    comptime emit: fn (@TypeOf(ctx), DiffKind, []const u8) DiffStop!void,
) DiffStop!void {
    const n = node.slotCount(level);
    for (node.slots(n)) |s| {
        if (!s.isEntry()) {
            try self.lookupWalk(s.node(), level + 1, other, a_side, ctx, emit);
            continue;
        }
        const e = s.entry();
        const v = self.get(other, e.key());
        if (a_side) {
            if (v) |vv| {
                if (!std.mem.eql(u8, vv, e.value())) try emit(ctx, .updated, e.key());
            } else try emit(ctx, .removed, e.key());
        } else if (v == null) try emit(ctx, .added, e.key());
    }
}
'''


def engine_origin(src: str) -> str:
    s = src
    s = patch(s, "    BranchNotFound,\n    BranchAlreadyExists,\n} || Allocator.Error;",
              "    BranchNotFound,\n    BranchAlreadyExists,\n    /// (experiment) DIFF on a branch without an origin (`main`).\n    NotDerivative,\n} || Allocator.Error;",
              "error set")
    s = patch(s, "pub fn init(gpa: Allocator) Allocator.Error!Engine {\n    var engine: Engine = .{\n        .gpa = gpa,\n        .index = try Index.create(gpa),",
              "pub fn init(gpa: Allocator) Allocator.Error!Engine {\n    return initWithOptions(gpa, .{});\n}\n\n"
              "/// (experiment) As `init`, with index options (hash function) for collision tests.\n"
              "pub fn initWithOptions(gpa: Allocator, options: Index.Options) Allocator.Error!Engine {\n    var engine: Engine = .{\n        .gpa = gpa,\n        .index = try Index.createWithOptions(gpa, options),",
              "init")
    s = patch(s, "try engine.branches.putNoClobber(gpa, name, .{ .name = name, .root = root });",
              "try engine.branches.putNoClobber(gpa, name, .{ .name = name, .root = root, .origin = null });",
              "init main branch")
    s = patch(s, "        self.index.release(branch.root);\n        self.gpa.free(branch.name);",
              "        self.index.release(branch.root);\n        if (branch.origin) |o| self.index.release(o);\n        self.gpa.free(branch.name);",
              "deinit")
    s = patch(s, "    try self.branches.putNoClobber(self.gpa, owned_name, .{ .name = owned_name, .root = source.root });\n    self.index.retain(source.root);\n",
              "    try self.branches.putNoClobber(self.gpa, owned_name, .{ .name = owned_name, .root = source.root, .origin = source.root });\n"
              "    // (experiment) one reference for `root`, one for the immutable fork-point `origin`.\n"
              "    self.index.retain(source.root);\n    self.index.retain(source.root);\n",
              "createBranch")
    s = patch(s, "    self.index.release(removed.value.root);\n",
              "    self.index.release(removed.value.root);\n    if (removed.value.origin) |o| self.index.release(o);\n",
              "deleteBranch")
    s = patch(s,
              "    const roots = try self.gpa.alloc(index_mod.Root, self.branches.count());\n"
              "    var it = self.branches.valueIterator();\n"
              "    var i: usize = 0;\n"
              "    while (it.next()) |branch| : (i += 1) roots[i] = branch.root;\n"
              "    return roots;\n",
              "    // (experiment) origins are owners too.\n"
              "    var count: usize = 0;\n"
              "    var it0 = self.branches.valueIterator();\n"
              "    while (it0.next()) |branch| count += 1 + @as(usize, @intFromBool(branch.origin != null));\n"
              "    const roots = try self.gpa.alloc(index_mod.Root, count);\n"
              "    var it = self.branches.valueIterator();\n"
              "    var i: usize = 0;\n"
              "    while (it.next()) |branch| {\n"
              "        roots[i] = branch.root;\n"
              "        i += 1;\n"
              "        if (branch.origin) |o| {\n"
              "            roots[i] = o;\n"
              "            i += 1;\n"
              "        }\n"
              "    }\n"
              "    return roots;\n",
              "collectRoots")
    s += r'''

// --- (experiment) net DIFF of a derivative branch ----------------------------------------

pub const DiffRoots = struct { origin: index_mod.Root, current: index_mod.Root };

/// The fork-point snapshot and the current root of `name`. `main` (no origin): NotDerivative.
pub fn diffRoots(self: *const Engine, name: []const u8) Error!DiffRoots {
    const b = self.branches.get(name) orelse return error.BranchNotFound;
    const o = b.origin orelse return error.NotDerivative;
    return .{ .origin = o, .current = b.root };
}

/// Net changes of `name` since its fork point, at most `limit` of them, passed to
/// `emit(ctx, kind, key)`. Returns `more`: true if at least one further change exists. The
/// walk stops at the (limit+1)-th change. Read-only, no allocation.
pub fn diff(
    self: *const Engine,
    name: []const u8,
    limit: usize,
    ctx: anytype,
    comptime emit: fn (@TypeOf(ctx), Index.DiffKind, []const u8) void,
) Error!bool {
    const r = try self.diffRoots(name);
    const Lim = struct {
        inner: @TypeOf(ctx),
        left: usize,
        more: bool = false,
        fn cb(l: *@This(), kind: Index.DiffKind, key: []const u8) Index.DiffStop!void {
            if (l.left == 0) {
                l.more = true;
                return error.Stop;
            }
            l.left -= 1;
            emit(l.inner, kind, key);
        }
    };
    var l: Lim = .{ .inner = ctx, .left = limit };
    var counts: Index.DiffCounts = .{};
    self.index.diffExp(r.origin, r.current, .b0, false, &counts, &l, Lim.cb) catch |e| switch (e) {
        error.Stop => {},
    };
    return l.more;
}
'''
    return s


def branch_origin(src: str) -> str:
    return patch(src,
                 "    root: Root,\n};",
                 "    root: Root,\n"
                 "    /// (experiment) Immutable fork-point snapshot, retained by this branch; null for `main`.\n"
                 "    origin: ?Root,\n};",
                 "Branch struct")


def main() -> None:
    files = {name: (SRC / name).read_text() for name in ("engine.zig", "branch.zig", "index.zig", "trie_index.zig")}
    trie = files["trie_index.zig"] + DIFF_APPENDIX
    for tree in ("ctl", "origin"):
        d = OUT / tree
        d.mkdir(parents=True, exist_ok=True)
        (d / "index.zig").write_text(files["index.zig"])
        (d / "trie_index.zig").write_text(trie)
        if tree == "ctl":
            (d / "engine.zig").write_text(files["engine.zig"])
            (d / "branch.zig").write_text(files["branch.zig"])
        else:
            (d / "engine.zig").write_text(engine_origin(files["engine.zig"]))
            (d / "branch.zig").write_text(branch_origin(files["branch.zig"]))
    print(f"wrote {OUT}/ctl and {OUT}/origin")


if __name__ == "__main__":
    main()
