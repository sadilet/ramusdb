//! Correctness of the ownership-aware in-place INSERT (`Index.tryInsertInPlace` and
//! `Index.trySetInPlace`, the latter used by `Engine.set`).
//!
//! Covers: every structural case (empty root, free slot, split, nested split, split down
//! to a hash-exhausted bucket, bucket append) with exact allocator accounting; the same
//! shape as the persistent `Index.set` after every insertion, in several orders;
//! eligibility at every depth of a shared path, shared roots / children / siblings,
//! branch and snapshot isolation, regained exclusivity; refcounts and shutdown;
//! out-of-memory at EVERY allocation point of EVERY shape (the tree must be unchanged,
//! temporaries freed); a randomized multi-branch model against a reference; and
//! regression tests that the persistent `Index.set` is untouched.
//!
//! Shapes are built exactly with `hexHash`: the first 16 hex digits of a key ARE its
//! 64-bit hash, so a test chooses which 5-bit fragment a key takes at every level.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Engine = @import("../engine/engine.zig");
const index = @import("../engine/index.zig");

const Index = index.Index;
const Root = index.Root;
const main = Engine.default_branch;

// Sizes of the allocations, as laid out in `trie_index.zig` (used for exact byte checks).
const node_header = 8; // refs + bits
const slot_size = @sizeOf(usize);
const entry_header = 12; // refs + key_len + value_len

fn tableBytes(n_slots: usize) usize {
    return node_header + n_slots * slot_size;
}

fn entryBytes(key: []const u8, value: []const u8) usize {
    return entry_header + key.len + value.len;
}

// --- hash functions ------------------------------------------------------------------

/// The first 16 hex digits of the key are the hash. Keys that differ only after them
/// collide completely and end up in a bucket.
fn hexHash(seed: u64, key: []const u8) u64 {
    _ = seed;
    if (key.len < 16) return 0;
    return std.fmt.parseUnsigned(u64, key[0..16], 16) catch 0;
}

/// Every key has the same hash: all entries end up in one bucket.
fn collideAll(seed: u64, key: []const u8) u64 {
    _ = seed;
    _ = key;
    return 0x1234_5678_9abc_def0;
}

/// Only 12 bits of hash: deep single-child chains and many complete collisions.
fn weakHash(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0xFFF;
}

/// Only 3 bits of hash: practically everything collides.
fn tinyHash(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0x7;
}

/// A key described by the hash fragment it takes at each level (level 0 first, at most
/// 13 values; level 12 only has 4 bits, so its value must be below 16; levels not
/// listed are 0). `tag` tells apart keys with the same fragments (same hash).
const Spec = struct {
    frags: []const u5,
    tag: u8 = 'a',
};

fn specKey(buf: *[24]u8, s: Spec) []const u8 {
    var h: u64 = 0;
    for (s.frags, 0..) |f, level| {
        std.debug.assert(level < 13 and (level < 12 or f < 16));
        h |= @as(u64, f) << @intCast(level * 5);
    }
    return std.fmt.bufPrint(buf, "{x:0>16}#{c}", .{ h, s.tag }) catch unreachable;
}

// --- helpers ---------------------------------------------------------------------------

fn keyFor(buf: []u8, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, "key:{d}", .{i}) catch unreachable;
}

fn valueFor(buf: []u8, v: usize) []const u8 {
    return std.fmt.bufPrint(buf, "val:{d}", .{v}) catch unreachable;
}

fn expectValue(engine: *const Engine, branch: []const u8, key: []const u8, expected: []const u8) !void {
    const got = (try engine.get(branch, key)) orelse return error.KeyMissing;
    try testing.expectEqualStrings(expected, got);
}

fn expectAbsent(engine: *const Engine, branch: []const u8, key: []const u8) !void {
    try testing.expect((try engine.get(branch, key)) == null);
}

fn rootOf(engine: *const Engine, name: []const u8) Root {
    return engine.branches.get(name).?.root;
}

/// What a window of operations cost in allocator calls.
const Delta = struct {
    allocs: usize,
    frees: usize,
    alloc_bytes: usize,
    freed_bytes: usize,

    fn between(before: Index.Stats, after: Index.Stats) Delta {
        return .{
            .allocs = after.allocs - before.allocs,
            .frees = after.frees - before.frees,
            .alloc_bytes = after.alloc_bytes - before.alloc_bytes,
            .freed_bytes = after.freed_bytes - before.freed_bytes,
        };
    }
};

/// `Engine.init` with a chosen hash function (the engine itself always uses the
/// default one). Mirrors `Engine.init`.
fn initEngine(gpa: Allocator, options: Index.Options) !Engine {
    var engine: Engine = .{
        .gpa = gpa,
        .index = try Index.createWithOptions(gpa, options),
        .branches = .empty,
    };
    errdefer engine.deinit();
    const name = try gpa.dupe(u8, main);
    errdefer gpa.free(name);
    const root = engine.index.emptyRoot();
    errdefer engine.index.release(root);
    try engine.branches.putNoClobber(gpa, name, .{ .name = name, .root = root });
    return engine;
}

/// A bare index and one root, for tests below the engine.
const Fixture = struct {
    idx: *Index,
    root: Root,

    fn init(gpa: Allocator, options: Index.Options) !Fixture {
        const idx = try Index.createWithOptions(gpa, options);
        return .{ .idx = idx, .root = idx.emptyRoot() };
    }

    fn deinit(f: *Fixture) void {
        f.idx.release(f.root);
        f.idx.deinit();
    }

    /// Persistent `set`, releasing the superseded version (the new root is exclusive).
    fn put(f: *Fixture, key: []const u8, value: []const u8) !void {
        const next = try f.idx.set(f.root, key, value);
        f.idx.release(f.root);
        f.root = next;
    }

    fn putSpecs(f: *Fixture, specs: []const Spec) !void {
        var kb: [24]u8 = undefined;
        for (specs) |s| try f.put(specKey(&kb, s), "v");
    }

    fn insert(f: *Fixture, s: Spec) !Index.SetInPlaceResult {
        var kb: [24]u8 = undefined;
        return f.idx.tryInsertInPlace(&f.root, specKey(&kb, s), "v");
    }

    fn has(f: *const Fixture, s: Spec) bool {
        var kb: [24]u8 = undefined;
        return f.idx.get(f.root, specKey(&kb, s)) != null;
    }
};

fn expectSameShape(a: Index.Census, b: Index.Census) !void {
    try testing.expectEqual(b.entries, a.entries);
    try testing.expectEqual(b.tables, a.tables);
    try testing.expectEqual(b.rows, a.rows);
    try testing.expectEqual(b.table_bytes, a.table_bytes);
    try testing.expectEqual(b.liveBytes(), a.liveBytes());
}

// --- structural cases ------------------------------------------------------------------
// Fragments are written level 0 first. Each case lists a whole key set; the tests below
// insert it in several orders, and remove each key to insert it last.

const Case = struct { name: []const u8, specs: []const Spec };

const same12 = [_]u5{ 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3 };
const same12_b = [_]u5{ 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 5 };
const same12_c = [_]u5{ 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 6 };
const near12 = [_]u5{ 3, 3, 3, 3, 3, 3, 4 };

const wide_root = blk: {
    var out: [32]Spec = undefined;
    for (&out, 0..) |*s, i| s.* = .{ .frags = &.{@as(u5, @intCast(i))} };
    break :blk out;
};

const cases = [_]Case{
    .{ .name = "single key", .specs = &.{.{ .frags = &.{0} }} },
    .{ .name = "two root entries", .specs = &.{ .{ .frags = &.{0} }, .{ .frags = &.{1} } } },
    .{ .name = "split one level down, root has another key", .specs = &.{
        .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1 } }, .{ .frags = &.{1} },
    } },
    .{ .name = "split one level down, root has one slot", .specs = &.{
        .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1 } },
    } },
    .{ .name = "nested split through a chain of one-slot tables", .specs = &.{
        .{ .frags = &.{ 0, 0, 0, 0, 0 } }, .{ .frags = &.{ 0, 0, 0, 0, 1 } }, .{ .frags = &.{1} },
    } },
    .{ .name = "chain with branches at several depths", .specs = &.{
        .{ .frags = &.{ 0, 0, 0, 0, 0 } }, .{ .frags = &.{ 0, 0, 0, 0, 1 } },
        .{ .frags = &.{ 0, 0, 1 } },       .{ .frags = &.{1} },
    } },
    .{ .name = "leaf with three entries", .specs = &.{
        .{ .frags = &.{ 0, 0, 0 } }, .{ .frags = &.{ 0, 0, 1 } }, .{ .frags = &.{ 0, 0, 2 } },
    } },
    .{ .name = "two-slot table whose sibling is a table", .specs = &.{
        .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1, 0 } }, .{ .frags = &.{ 0, 1, 1 } }, .{ .frags = &.{1} },
    } },
    .{ .name = "staircase", .specs = &.{
        .{ .frags = &.{ 0, 0, 0, 0 } }, .{ .frags = &.{ 0, 0, 0, 1 } }, .{ .frags = &.{ 0, 0, 1 } },
        .{ .frags = &.{ 0, 1 } },       .{ .frags = &.{1} },
    } },
    .{ .name = "bucket of two", .specs = &.{
        .{ .frags = &same12, .tag = 'a' }, .{ .frags = &same12, .tag = 'b' },
    } },
    .{ .name = "bucket of two next to a root entry", .specs = &.{
        .{ .frags = &same12, .tag = 'a' }, .{ .frags = &same12, .tag = 'b' }, .{ .frags = &.{4} },
    } },
    .{ .name = "bucket of three", .specs = &.{
        .{ .frags = &same12, .tag = 'a' }, .{ .frags = &same12, .tag = 'b' }, .{ .frags = &same12, .tag = 'c' },
    } },
    .{ .name = "bucket of four next to a deep partial chain", .specs = &.{
        .{ .frags = &same12, .tag = 'a' }, .{ .frags = &same12, .tag = 'b' },
        .{ .frags = &same12, .tag = 'c' }, .{ .frags = &same12, .tag = 'd' },
        .{ .frags = &near12 },             .{ .frags = &.{4} },
    } },
    .{ .name = "two buckets under one level-12 table", .specs = &.{
        .{ .frags = &same12_b, .tag = 'a' }, .{ .frags = &same12_b, .tag = 'b' },
        .{ .frags = &same12_c, .tag = 'a' }, .{ .frags = &same12_c, .tag = 'b' },
        .{ .frags = &.{4} },
    } },
    .{ .name = "bucket of three beside a bucket of two", .specs = &.{
        .{ .frags = &same12_b, .tag = 'a' }, .{ .frags = &same12_b, .tag = 'b' }, .{ .frags = &same12_b, .tag = 'c' },
        .{ .frags = &same12_c, .tag = 'a' }, .{ .frags = &same12_c, .tag = 'b' },
    } },
    .{ .name = "wide root (all 32 slots)", .specs = &wide_root },
};

fn keysWithout(specs: []const Spec, skip: usize, out: *[40]Spec) []const Spec {
    var n: usize = 0;
    for (specs, 0..) |s, i| {
        if (i == skip) continue;
        out[n] = s;
        n += 1;
    }
    return out[0..n];
}

// --- basic insertion ---------------------------------------------------------------------

test "insert into an empty tree creates a one-slot root table" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try testing.expect(f.root.node == null);

    var kb: [24]u8 = undefined;
    const key = specKey(&kb, .{ .frags = &.{7} });
    const before = f.idx.stats;
    try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.idx.tryInsertInPlace(&f.root, key, "v"));
    const d = Delta.between(before, f.idx.stats);

    try testing.expect(f.root.node != null);
    try testing.expectEqual(@as(usize, 1), f.root.len);
    try testing.expectEqual(@as(usize, 2), d.allocs);
    try testing.expectEqual(@as(usize, 0), d.frees);
    try testing.expectEqual(entryBytes(key, "v") + tableBytes(1), d.alloc_bytes);
    try testing.expectEqual(@as(usize, 1), f.idx.stats.in_place_inserts);
    try testing.expectEqualStrings("v", f.idx.get(f.root, key).?);
    try f.idx.checkRefcounts(&.{f.root});
}

test "free slot in the root table: one entry and one table allocated, the old table freed" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{0} }, .{ .frags = &.{2} } });

    var kb: [24]u8 = undefined;
    const key = specKey(&kb, .{ .frags = &.{1} }); // lands between the two: slot order matters
    const before = f.idx.stats;
    const old_root = f.root.node;
    try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.idx.tryInsertInPlace(&f.root, key, "v"));
    const d = Delta.between(before, f.idx.stats);

    try testing.expect(f.root.node != old_root); // the (terminal = root) table was replaced
    try testing.expectEqual(@as(usize, 3), f.root.len);
    try testing.expectEqual(@as(usize, 2), d.allocs);
    try testing.expectEqual(@as(usize, 1), d.frees);
    try testing.expectEqual(entryBytes(key, "v") + tableBytes(3), d.alloc_bytes);
    try testing.expectEqual(tableBytes(2), d.freed_bytes);
    try testing.expectEqual(before.root_refs_acquired, f.idx.stats.root_refs_acquired);
    try testing.expectEqual(before.root_refs_released, f.idx.stats.root_refs_released);
    for ([_]u5{ 0, 1, 2 }) |i| try testing.expect(f.has(.{ .frags = &.{i} }));
    try f.idx.checkRefcounts(&.{f.root});
}

test "free slot at a deeper level replaces only that table; the root table stays" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1 } }, .{ .frags = &.{1} } });

    var kb: [24]u8 = undefined;
    const key = specKey(&kb, .{ .frags = &.{ 0, 2 } });
    const before = f.idx.stats;
    const old_root = f.root.node;
    try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.idx.tryInsertInPlace(&f.root, key, "v"));
    const d = Delta.between(before, f.idx.stats);

    try testing.expect(f.root.node == old_root);
    try testing.expectEqual(@as(usize, 4), f.root.len);
    try testing.expectEqual(@as(usize, 2), d.allocs);
    try testing.expectEqual(@as(usize, 1), d.frees);
    try testing.expectEqual(entryBytes(key, "v") + tableBytes(3), d.alloc_bytes);
    try testing.expectEqual(tableBytes(2), d.freed_bytes);
    try f.idx.checkRefcounts(&.{f.root});
}

test "split of a root slot: the pair table is the only table allocated; the root keeps its size" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{1} } });

    var kb: [24]u8 = undefined;
    const key = specKey(&kb, .{ .frags = &.{ 0, 1 } });
    const before = f.idx.stats;
    const old_root = f.root.node;
    try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.idx.tryInsertInPlace(&f.root, key, "v"));
    const d = Delta.between(before, f.idx.stats);

    try testing.expect(f.root.node == old_root);
    try testing.expectEqual(@as(usize, 3), f.root.len);
    try testing.expectEqual(@as(usize, 2), d.allocs);
    try testing.expectEqual(@as(usize, 0), d.frees);
    try testing.expectEqual(entryBytes(key, "v") + tableBytes(2), d.alloc_bytes);
    try testing.expect(f.has(.{ .frags = &.{ 0, 0 } }));
    try testing.expect(f.has(.{ .frags = &.{ 0, 1 } }));
    try f.idx.checkRefcounts(&.{f.root});
}

test "nested split: a one-slot table per agreeing fragment, then the pair" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{ 0, 0, 0 } }, .{ .frags = &.{1} } });

    var kb: [24]u8 = undefined;
    const key = specKey(&kb, .{ .frags = &.{ 0, 0, 1 } });
    const before = f.idx.stats;
    try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.idx.tryInsertInPlace(&f.root, key, "v"));
    const d = Delta.between(before, f.idx.stats);

    // entry + one-slot table (level 1) + pair (level 2).
    try testing.expectEqual(@as(usize, 3), d.allocs);
    try testing.expectEqual(@as(usize, 0), d.frees);
    try testing.expectEqual(entryBytes(key, "v") + tableBytes(1) + tableBytes(2), d.alloc_bytes);
    try testing.expect(f.has(.{ .frags = &.{ 0, 0, 0 } }));
    try testing.expect(f.has(.{ .frags = &.{ 0, 0, 1 } }));
    try f.idx.checkRefcounts(&.{f.root});
}

test "split of two keys with the same hash builds twelve one-slot tables and a bucket" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &same12, .tag = 'a' }, .{ .frags = &.{4} } });

    var kb: [24]u8 = undefined;
    const key = specKey(&kb, .{ .frags = &same12, .tag = 'b' });
    const before = f.idx.stats;
    try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.idx.tryInsertInPlace(&f.root, key, "v"));
    const d = Delta.between(before, f.idx.stats);

    // entry + tables at levels 1..12 (one slot each) + the bucket (two entries).
    try testing.expectEqual(@as(usize, 1 + 12 + 1), d.allocs);
    try testing.expectEqual(@as(usize, 0), d.frees);
    try testing.expectEqual(entryBytes(key, "v") + 12 * tableBytes(1) + tableBytes(2), d.alloc_bytes);
    try testing.expect(f.has(.{ .frags = &same12, .tag = 'a' }));
    try testing.expect(f.has(.{ .frags = &same12, .tag = 'b' }));
    try f.idx.checkRefcounts(&.{f.root});
}

test "bucket append: one entry and one bucket with one more entry; the old bucket is freed" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &same12, .tag = 'a' }, .{ .frags = &same12, .tag = 'b' } });

    var kb: [24]u8 = undefined;
    const key = specKey(&kb, .{ .frags = &same12, .tag = 'c' });
    const before = f.idx.stats;
    const old_root = f.root.node;
    try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.idx.tryInsertInPlace(&f.root, key, "v"));
    const d = Delta.between(before, f.idx.stats);

    try testing.expect(f.root.node == old_root);
    try testing.expectEqual(@as(usize, 3), f.root.len);
    try testing.expectEqual(@as(usize, 2), d.allocs);
    try testing.expectEqual(@as(usize, 1), d.frees);
    try testing.expectEqual(entryBytes(key, "v") + tableBytes(3), d.alloc_bytes);
    try testing.expectEqual(tableBytes(2), d.freed_bytes);
    for ([_]u8{ 'a', 'b', 'c' }) |t| try testing.expect(f.has(.{ .frags = &same12, .tag = t }));
    try f.idx.checkRefcounts(&.{f.root});
}

test "a hash-exhausted bucket takes new keys in place, in any order, and keeps finding every key" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = collideAll });
    defer f.deinit();
    var kb: [32]u8 = undefined;
    for (0..40) |i| {
        try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.idx.tryInsertInPlace(&f.root, keyFor(&kb, i), "v"));
        try testing.expectEqual(i + 1, f.root.len);
    }
    try testing.expectEqual(@as(usize, 40), f.idx.stats.in_place_inserts);
    for (0..40) |i| try testing.expect(f.idx.get(f.root, keyFor(&kb, i)) != null);
    try testing.expect(f.idx.get(f.root, "absent") == null);
    try f.idx.checkRefcounts(&.{f.root});
}

// --- same shape as the persistent insert --------------------------------------------------

test "inserting every key last matches the persistent set and the from-scratch shape" {
    var rest: [40]Spec = undefined;
    for (cases) |case| {
        for (0..case.specs.len) |victim| {
            errdefer std.debug.print("case '{s}', victim {d}\n", .{ case.name, victim });
            var kb: [24]u8 = undefined;
            const victim_key = specKey(&kb, case.specs[victim]);

            var a = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
            defer a.deinit();
            try a.putSpecs(keysWithout(case.specs, victim, &rest));
            var b = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
            defer b.deinit();
            try b.putSpecs(keysWithout(case.specs, victim, &rest));
            var c = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
            defer c.deinit();
            try c.putSpecs(case.specs);

            const before = a.idx.stats;
            try testing.expectEqual(Index.SetInPlaceResult.inserted, try a.idx.tryInsertInPlace(&a.root, victim_key, "v"));
            try testing.expectEqual(@as(usize, 1), a.idx.stats.in_place_inserts);
            try testing.expectEqual(@as(usize, 0), a.idx.stats.in_place_fallbacks);
            // No root reference was acquired or released.
            try testing.expectEqual(before.root_refs_acquired, a.idx.stats.root_refs_acquired);
            try testing.expectEqual(before.root_refs_released, a.idx.stats.root_refs_released);
            // The persistent insert is cheaper in nothing: it always allocates at least as much.
            const in_place = Delta.between(before, a.idx.stats);
            const before_b = b.idx.stats;
            try b.put(victim_key, "v");
            const persistent = Delta.between(before_b, b.idx.stats);
            try testing.expect(in_place.allocs <= persistent.allocs);
            try testing.expect(in_place.alloc_bytes <= persistent.alloc_bytes);

            try testing.expectEqual(c.idx.len(c.root), a.idx.len(a.root));
            var kb2: [24]u8 = undefined;
            for (case.specs) |s| {
                try testing.expectEqualStrings("v", a.idx.get(a.root, specKey(&kb2, s)) orelse return error.KeyMissing);
            }
            try expectSameShape(try a.idx.census(&.{a.root}), try b.idx.census(&.{b.root}));
            try expectSameShape(try a.idx.census(&.{a.root}), try c.idx.census(&.{c.root}));
            try a.idx.checkRefcounts(&.{a.root});
        }
    }
}

test "building every shape in place, in several orders, equals the persistent build at every step" {
    for (cases) |case| {
        for (0..4) |order| {
            errdefer std.debug.print("case '{s}', order {d}\n", .{ case.name, order });
            var a = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
            defer a.deinit();
            var b = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
            defer b.deinit();

            const n = case.specs.len;
            var ids: [40]usize = undefined;
            for (0..n) |i| ids[i] = i;
            switch (order) {
                0 => {},
                1 => std.mem.reverse(usize, ids[0..n]),
                else => {
                    var prng = std.Random.DefaultPrng.init(n + order);
                    prng.random().shuffle(usize, ids[0..n]);
                },
            }
            var kb: [24]u8 = undefined;
            for (ids[0..n], 0..) |id, step| {
                const key = specKey(&kb, case.specs[id]);
                try testing.expectEqual(Index.SetInPlaceResult.inserted, try a.idx.tryInsertInPlace(&a.root, key, "v"));
                try b.put(key, "v");
                try testing.expectEqual(step + 1, a.idx.len(a.root));
                try expectSameShape(try a.idx.census(&.{a.root}), try b.idx.census(&.{b.root}));
                try a.idx.checkRefcounts(&.{a.root});
                var kb2: [24]u8 = undefined;
                for (ids[0 .. step + 1]) |seen| {
                    try testing.expect(a.idx.get(a.root, specKey(&kb2, case.specs[seen])) != null);
                }
            }
            // Every insert was in place: the whole history never used the fallback.
            try testing.expectEqual(n, a.idx.stats.in_place_inserts);
            try testing.expectEqual(@as(usize, 0), a.idx.stats.in_place_fallbacks);
        }
    }
}

test "a large random tree built in place equals the persistent build (default and weak hashes)" {
    for ([_]Index.Options{ .{}, .{ .hash_fn = weakHash } }) |options| {
        var a = try Fixture.init(testing.allocator, options);
        defer a.deinit();
        var b = try Fixture.init(testing.allocator, options);
        defer b.deinit();
        var kb: [32]u8 = undefined;
        for (0..4000) |i| {
            const key = keyFor(&kb, i);
            try testing.expectEqual(Index.SetInPlaceResult.inserted, try a.idx.tryInsertInPlace(&a.root, key, "v"));
            try b.put(key, "v");
            if (i % 500 == 0) {
                try expectSameShape(try a.idx.census(&.{a.root}), try b.idx.census(&.{b.root}));
                try a.idx.checkRefcounts(&.{a.root});
            }
        }
        try expectSameShape(try a.idx.census(&.{a.root}), try b.idx.census(&.{b.root}));
        try a.idx.checkRefcounts(&.{a.root});
        for (0..4000) |i| try testing.expect(a.idx.get(a.root, keyFor(&kb, i)) != null);
        // The persistent build needs several times the allocations and bytes.
        try testing.expect(a.idx.stats.allocs < b.idx.stats.allocs);
    }
}

// --- trySetInPlace and tryInsertInPlace contracts ------------------------------------------

test "trySetInPlace reports inserted for a new key and updated for an existing one" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    var kb: [24]u8 = undefined;
    const key = specKey(&kb, .{ .frags = &.{ 3, 4 } });
    try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.idx.trySetInPlace(&f.root, key, "one"));
    try testing.expectEqual(Index.SetInPlaceResult.updated, try f.idx.trySetInPlace(&f.root, key, "two"));
    try testing.expectEqualStrings("two", f.idx.get(f.root, key).?);
    try testing.expectEqual(@as(usize, 1), f.root.len);
    try testing.expectEqual(@as(usize, 1), f.idx.stats.in_place_inserts);
    try testing.expectEqual(@as(usize, 1), f.idx.stats.in_place_updates);
    try testing.expectEqual(@as(usize, 0), f.idx.stats.in_place_fallbacks);
    try f.idx.checkRefcounts(&.{f.root});
}

test "an update through trySetInPlace allocates exactly like tryUpdateInPlace" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1 } }, .{ .frags = &.{1} } });
    var kb: [24]u8 = undefined;
    const key = specKey(&kb, .{ .frags = &.{ 0, 1 } });

    var before = f.idx.stats;
    try testing.expectEqual(Index.InPlaceResult.done, try f.idx.tryUpdateInPlace(f.root, key, "u1"));
    const old_way = Delta.between(before, f.idx.stats);
    before = f.idx.stats;
    try testing.expectEqual(Index.SetInPlaceResult.updated, try f.idx.trySetInPlace(&f.root, key, "u2"));
    const new_way = Delta.between(before, f.idx.stats);
    try testing.expectEqual(old_way.allocs, new_way.allocs);
    try testing.expectEqual(old_way.frees, new_way.frees);
    try testing.expectEqual(@as(usize, 1), new_way.allocs);
    try testing.expectEqualStrings("u2", f.idx.get(f.root, key).?);
    try f.idx.checkRefcounts(&.{f.root});
}

test "an update in a hash-exhausted bucket works at every position" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = collideAll });
    defer f.deinit();
    var kb: [32]u8 = undefined;
    for (0..6) |i| try f.put(keyFor(&kb, i), "old");
    for (0..6) |i| {
        try testing.expectEqual(Index.SetInPlaceResult.updated, try f.idx.trySetInPlace(&f.root, keyFor(&kb, i), "new"));
    }
    for (0..6) |i| try testing.expectEqualStrings("new", f.idx.get(f.root, keyFor(&kb, i)).?);
    try testing.expectEqual(@as(usize, 6), f.root.len);
    try f.idx.checkRefcounts(&.{f.root});
}

test "tryInsertInPlace reports exists for a present key and changes nothing" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1 } }, .{ .frags = &same12, .tag = 'a' }, .{ .frags = &same12, .tag = 'b' } });
    var kb: [24]u8 = undefined;
    const node = f.root.node;
    const before = f.idx.stats;
    for ([_]Spec{
        .{ .frags = &.{ 0, 0 } },
        .{ .frags = &.{ 0, 1 } },
        .{ .frags = &same12, .tag = 'a' },
        .{ .frags = &same12, .tag = 'b' },
    }) |s| {
        try testing.expectEqual(Index.SetInPlaceResult.exists, try f.idx.tryInsertInPlace(&f.root, specKey(&kb, s), "other"));
        try testing.expectEqualStrings("v", f.idx.get(f.root, specKey(&kb, s)).?);
    }
    try testing.expect(f.root.node == node);
    try testing.expectEqual(@as(usize, 4), f.root.len);
    try testing.expectEqual(before.allocs, f.idx.stats.allocs);
    try testing.expectEqual(before.frees, f.idx.stats.frees);
    try testing.expectEqual(@as(usize, 0), f.idx.stats.in_place_inserts);
    try testing.expectEqual(@as(usize, 0), f.idx.stats.in_place_fallbacks);
    try f.idx.checkRefcounts(&.{f.root});
}

test "keys that share a hash prefix but differ in the tag or fragments are told apart" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    const specs = [_]Spec{
        .{ .frags = &.{ 0, 0 }, .tag = 'a' },
        .{ .frags = &.{ 0, 0 }, .tag = 'b' }, // same hash as the first
        .{ .frags = &.{ 0, 1 }, .tag = 'a' },
        .{ .frags = &.{ 1, 0 }, .tag = 'a' },
    };
    for (specs) |s| try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.insert(s));
    for (specs) |s| try testing.expectEqual(Index.SetInPlaceResult.exists, try f.insert(s));
    try testing.expectEqual(@as(usize, 4), f.root.len);
    try f.idx.checkRefcounts(&.{f.root});
}

test "a value of any size and an empty key or value are stored" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    const big: [5000]u8 = @splat('x');
    try engine.set(main, "", "empty-key");
    try engine.set(main, "empty-value", "");
    try engine.set(main, "big", &big);
    try expectValue(&engine, main, "", "empty-key");
    try expectValue(&engine, main, "empty-value", "");
    try expectValue(&engine, main, "big", &big);
    try testing.expectEqual(@as(usize, 3), engine.index.stats.in_place_inserts);
    try engine.checkIndex();
}

// --- ownership and fallback ---------------------------------------------------------------

test "shared root: ineligible for new and existing keys, nothing is mutated" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1 } }, .{ .frags = &.{1} } });
    f.idx.retain(f.root); // a second holder: the root table has refs == 2
    const second = f.root;
    const node = f.root.node;
    const before = f.idx.stats;

    var kb: [24]u8 = undefined;
    for ([_]Spec{
        .{ .frags = &.{5} }, // free slot in the root
        .{ .frags = &.{ 0, 2 } }, // free slot below
        .{ .frags = &.{ 1, 1 } }, // would split the root slot
        .{ .frags = &.{ 0, 0 } }, // existing key
    }) |s| {
        try testing.expectEqual(Index.SetInPlaceResult.ineligible, try f.idx.trySetInPlace(&f.root, specKey(&kb, s), "x"));
        try testing.expectEqual(Index.SetInPlaceResult.ineligible, try f.idx.tryInsertInPlace(&f.root, specKey(&kb, s), "x"));
    }
    try testing.expect(f.root.node == node and second.node == node);
    try testing.expectEqual(@as(usize, 3), f.root.len);
    try testing.expectEqual(before.allocs, f.idx.stats.allocs);
    try testing.expectEqual(before.frees, f.idx.stats.frees);
    try testing.expectEqual(@as(usize, 8), f.idx.stats.in_place_fallbacks);
    try testing.expectEqual(@as(usize, 0), f.idx.stats.in_place_inserts);
    try testing.expectEqual(@as(usize, 0), f.idx.stats.in_place_updates);
    try f.idx.checkRefcounts(&.{ f.root, second });
    f.idx.release(second);
}

test "exclusive root, shared child: only keys whose walk stays in exclusive tables are eligible" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1 } }, .{ .frags = &.{1} } });
    // `v2` copies the root table and shares the level-1 table with `f.root`.
    const v2 = try f.idx.set(f.root, "00000000000000cc#z", "x");
    defer f.idx.release(v2);
    try testing.expectEqual(@as(u32, 1), f.root.node.?.refs);

    var kb: [24]u8 = undefined;
    // Below the shared child: free slot there, and a key there: ineligible.
    try testing.expectEqual(Index.SetInPlaceResult.ineligible, try f.insert(.{ .frags = &.{ 0, 2 } }));
    try testing.expectEqual(Index.SetInPlaceResult.ineligible, try f.idx.trySetInPlace(&f.root, specKey(&kb, .{ .frags = &.{ 0, 0 } }), "u"));
    try testing.expect(!f.has(.{ .frags = &.{ 0, 2 } }));
    try testing.expectEqualStrings("v", f.idx.get(f.root, specKey(&kb, .{ .frags = &.{ 0, 0 } })).?);

    // Terminal table is the exclusive root: free slot, and a split of a root slot, are fine.
    try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.insert(.{ .frags = &.{5} }));
    try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.insert(.{ .frags = &.{ 1, 1 } }));
    try testing.expect(f.has(.{ .frags = &.{5} }));
    try testing.expect(f.has(.{ .frags = &.{ 1, 1 } }));
    try testing.expect(f.has(.{ .frags = &.{1} }));

    // The other version is exactly what it was.
    try testing.expectEqual(@as(usize, 4), v2.len);
    try testing.expect(f.idx.get(v2, specKey(&kb, .{ .frags = &.{5} })) == null);
    try testing.expect(f.idx.get(v2, specKey(&kb, .{ .frags = &.{ 1, 1 } })) == null);
    try testing.expect(f.idx.get(v2, "00000000000000cc#z") != null);
    try f.idx.checkRefcounts(&.{ f.root, v2 });
}

test "a shared table at every depth of a chain makes exactly the keys below it ineligible" {
    // A chain of one-slot tables ending in a pair at level 5.
    const chain = [_]Spec{ .{ .frags = &.{ 0, 0, 0, 0, 0, 0 } }, .{ .frags = &.{ 0, 0, 0, 0, 0, 1 } } };
    for (0..5) |d| {
        errdefer std.debug.print("depth {d}\n", .{d});
        var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
        defer f.deinit();
        try f.putSpecs(&chain);

        // Path-copies levels 0..d (the new key takes a free slot at level d) and so
        // shares the level d+1 table with `f.root`.
        var frags: [6]u5 = @splat(0);
        frags[d] = 1;
        var kb: [24]u8 = undefined;
        const v2 = try f.idx.set(f.root, specKey(&kb, .{ .frags = frags[0 .. d + 1], .tag = 'z' }), "x");
        defer f.idx.release(v2);

        // Terminal at the shared level d+1: ineligible.
        var below: [6]u5 = @splat(0);
        below[d + 1] = 2;
        try testing.expectEqual(Index.SetInPlaceResult.ineligible, try f.insert(.{ .frags = below[0 .. d + 2], .tag = 'b' }));
        // Terminal at the exclusive level d: eligible.
        var above: [6]u5 = @splat(0);
        above[d] = 3;
        try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.insert(.{ .frags = above[0 .. d + 1], .tag = 'c' }));

        try testing.expect(f.has(.{ .frags = above[0 .. d + 1], .tag = 'c' }));
        try testing.expect(!f.has(.{ .frags = below[0 .. d + 2], .tag = 'b' }));
        try testing.expect(f.idx.get(v2, specKey(&kb, .{ .frags = above[0 .. d + 1], .tag = 'c' })) == null);
        try f.idx.checkRefcounts(&.{ f.root, v2 });
    }
}

test "entries shared with another version survive an in-place split and stay correct there" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{1} }, .{ .frags = &.{2} } });
    // Every entry now has refs == 2 (one per version); the roots are different tables.
    const v2 = try f.idx.set(f.root, "00000000000000cc#z", "x");
    defer f.idx.release(v2);

    var kb: [24]u8 = undefined;
    // Split the root slot of the shared entry {0,0}; free slot next to the shared ones.
    try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.insert(.{ .frags = &.{ 0, 1 } }));
    try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.insert(.{ .frags = &.{9} }));
    try testing.expectEqual(@as(usize, 5), f.root.len);
    for ([_]Spec{ .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1 } }, .{ .frags = &.{1} }, .{ .frags = &.{2} }, .{ .frags = &.{9} } }) |s| {
        try testing.expect(f.has(s));
    }
    // v2 is untouched.
    try testing.expectEqual(@as(usize, 4), v2.len);
    try testing.expectEqualStrings("v", f.idx.get(v2, specKey(&kb, .{ .frags = &.{ 0, 0 } })).?);
    try testing.expect(f.idx.get(v2, specKey(&kb, .{ .frags = &.{ 0, 1 } })) == null);
    try testing.expect(f.idx.get(v2, specKey(&kb, .{ .frags = &.{9} })) == null);
    try f.idx.checkRefcounts(&.{ f.root, v2 });
}

test "exclusivity is regained when the other holder is released" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{0} }, .{ .frags = &.{1} } });
    f.idx.retain(f.root);
    const second = f.root;
    try testing.expectEqual(Index.SetInPlaceResult.ineligible, try f.insert(.{ .frags = &.{2} }));
    f.idx.release(second);
    try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.insert(.{ .frags = &.{2} }));
    try testing.expectEqual(@as(usize, 3), f.root.len);
    try f.idx.checkRefcounts(&.{f.root});
}

test "after a persistent copy the new root is exclusive and later inserts are in place" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{0} }, .{ .frags = &.{1} } });
    f.idx.retain(f.root);
    const snap = f.root;
    defer f.idx.release(snap);

    // The shared root forces one persistent copy ...
    var kb: [24]u8 = undefined;
    try f.put(specKey(&kb, .{ .frags = &.{2} }), "v");
    // ... and the copy is exclusive again.
    try testing.expectEqual(@as(u32, 1), f.root.node.?.refs);
    try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.insert(.{ .frags = &.{3} }));
    try testing.expectEqual(@as(usize, 2), snap.len);
    try testing.expect(f.idx.get(snap, specKey(&kb, .{ .frags = &.{2} })) == null);
    try testing.expect(f.idx.get(snap, specKey(&kb, .{ .frags = &.{3} })) == null);
    try f.idx.checkRefcounts(&.{ f.root, snap });
}

// --- engine level: branches and snapshots -----------------------------------------------------

test "Engine.set of new keys on an exclusive branch is entirely in place" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    const n = 2000;
    const start = engine.index.stats;
    for (0..n) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    const s = engine.index.stats;
    // Not one root reference was acquired or released along the way.
    try testing.expectEqual(start.root_refs_acquired, s.root_refs_acquired);
    try testing.expectEqual(start.root_refs_released, s.root_refs_released);
    try testing.expectEqual(@as(usize, n), s.in_place_inserts);
    try testing.expectEqual(@as(usize, 0), s.in_place_fallbacks);
    try testing.expectEqual(@as(usize, 0), s.in_place_updates);
    // The persistent path allocates entry + a full path copy per key (several allocations);
    // in place it is the entry, one table, and the occasional split.
    try testing.expect(s.allocs < 4 * n);
    for (0..n) |i| try expectValue(&engine, main, keyFor(&kb, i), valueFor(&vb, i));
    try testing.expectEqual(@as(usize, n), try engine.dbsize(main));
    try engine.checkIndex();
}

test "insert into a fresh fork copies the path once, then continues in place" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    for (0..100) |i| try engine.set(main, keyFor(&kb, i), "v");
    try engine.createBranch("dev", main);

    const start = engine.index.stats;
    const before = start;
    try engine.set("dev", "new-key-1", "d");
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_fallbacks - before.in_place_fallbacks);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_inserts - before.in_place_inserts);
    try testing.expect(!Index.sameVersion(rootOf(&engine, main), rootOf(&engine, "dev")));

    // Now dev's root is its own; a key landing in the same (copied) leaf table is in place.
    // Whatever the shape, the totals add up and both branches stay correct.
    for (0..100) |i| {
        var nb: [32]u8 = undefined;
        const k = std.fmt.bufPrint(&nb, "dev-extra:{d}", .{i}) catch unreachable;
        try engine.set("dev", k, "d");
    }
    const end = engine.index.stats;
    try testing.expect(end.in_place_inserts > start.in_place_inserts);
    try testing.expect(end.in_place_fallbacks > start.in_place_fallbacks);
    // Every one of the 101 writes went one way or the other.
    try testing.expectEqual(@as(usize, 101), (end.in_place_inserts - start.in_place_inserts) +
        (end.in_place_fallbacks - start.in_place_fallbacks));
    try testing.expectEqual(@as(usize, 100), try engine.dbsize(main));
    try testing.expectEqual(@as(usize, 201), try engine.dbsize("dev"));
    try expectAbsent(&engine, main, "new-key-1");
    try expectValue(&engine, "dev", "new-key-1", "d");
    try engine.checkIndex();
}

test "a snapshot never changes while the other branch inserts a lot" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..1000) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    try engine.createBranch("snap", main);

    for (1000..3000) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    // Mixed: the first writes path-copy, later ones land in tables main already owns.
    const s = engine.index.stats;
    try testing.expect(s.in_place_inserts > 0);
    try testing.expect(s.in_place_fallbacks > 0);

    try testing.expectEqual(@as(usize, 1000), try engine.dbsize("snap"));
    try testing.expectEqual(@as(usize, 3000), try engine.dbsize(main));
    for (0..1000) |i| try expectValue(&engine, "snap", keyFor(&kb, i), valueFor(&vb, i));
    for (1000..3000) |i| try expectAbsent(&engine, "snap", keyFor(&kb, i));
    for (0..3000) |i| try expectValue(&engine, main, keyFor(&kb, i), valueFor(&vb, i));
    try engine.checkIndex();
}

test "branch isolation: inserts on either side never show up on the other" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    for (0..300) |i| try engine.set(main, keyFor(&kb, i), "base");
    try engine.createBranch("a", main);
    try engine.createBranch("b", "a");

    for (0..300) |i| {
        var nb: [32]u8 = undefined;
        try engine.set("a", std.fmt.bufPrint(&nb, "only-a:{d}", .{i}) catch unreachable, "a");
        try engine.set("b", std.fmt.bufPrint(&nb, "only-b:{d}", .{i}) catch unreachable, "b");
        try engine.set(main, std.fmt.bufPrint(&nb, "only-main:{d}", .{i}) catch unreachable, "m");
    }
    for (0..300) |i| {
        var nb: [32]u8 = undefined;
        for ([_][]const u8{ main, "a", "b" }, [_][]const u8{ "only-main", "only-a", "only-b" }) |branch, prefix| {
            for ([_][]const u8{ main, "a", "b" }, [_][]const u8{ "only-main", "only-a", "only-b" }) |other, other_prefix| {
                const k = std.fmt.bufPrint(&nb, "{s}:{d}", .{ other_prefix, i }) catch unreachable;
                if (std.mem.eql(u8, branch, other)) {
                    try expectValue(&engine, branch, k, if (std.mem.eql(u8, prefix, "only-main")) "m" else if (std.mem.eql(u8, prefix, "only-a")) "a" else "b");
                } else {
                    try expectAbsent(&engine, branch, k);
                }
            }
        }
    }
    try testing.expectEqual(@as(usize, 600), try engine.dbsize(main));
    try testing.expectEqual(@as(usize, 600), try engine.dbsize("a"));
    try testing.expectEqual(@as(usize, 600), try engine.dbsize("b"));
    try engine.checkIndex();
}

test "after the sharing branch is deleted, exclusivity returns and inserts are in place" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    try engine.set(main, "k", "v0");
    try engine.createBranch("snap", main);
    const start = engine.index.stats;
    try engine.set(main, "k2", "v"); // shared root: persistent copy
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_inserts - start.in_place_inserts);
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_fallbacks - start.in_place_fallbacks);

    try engine.deleteBranch("snap");
    const before = engine.index.stats;
    try engine.set(main, "k3", "v");
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_inserts - before.in_place_inserts);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_fallbacks - before.in_place_fallbacks);
    try expectValue(&engine, main, "k3", "v");
    try engine.checkIndex();
}

test "an insert on a fork regains exclusivity when the parent branch is dropped" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    for (0..50) |i| try engine.set(main, keyFor(&kb, i), "v");
    try engine.createBranch("fork", main);
    try engine.deleteBranch(main);

    // fork is now the only holder of everything.
    const before = engine.index.stats;
    try engine.set("fork", "fresh", "x");
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_inserts - before.in_place_inserts);
    try testing.expectEqual(@as(usize, 51), try engine.dbsize("fork"));
    try engine.checkIndex();
}

test "SET on an unknown branch fails and changes nothing" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    try engine.set(main, "k", "v");
    const before = engine.index.stats;
    try testing.expectError(error.BranchNotFound, engine.set("nope", "k2", "v"));
    try testing.expectEqual(before, engine.index.stats);
    try testing.expectEqual(@as(usize, 1), try engine.dbsize(main));
}

test "exclusive branch: SET of an existing key is still an update, a new key an insert" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    try engine.set(main, "a", "1");
    try engine.set(main, "b", "2");
    try engine.set(main, "a", "3");
    const s = engine.index.stats;
    try testing.expectEqual(@as(usize, 2), s.in_place_inserts);
    try testing.expectEqual(@as(usize, 1), s.in_place_updates);
    try testing.expectEqual(@as(usize, 0), s.in_place_fallbacks);
    try expectValue(&engine, main, "a", "3");
    try expectValue(&engine, main, "b", "2");
}

// --- allocator accounting and lifecycle --------------------------------------------------------

test "every entry and table is freed exactly once: allocations and frees balance after a full drain" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    for (0..1500) |i| try engine.set(main, keyFor(&kb, i), "value");
    try engine.createBranch("copy", main);
    for (1500..1800) |i| try engine.set(main, keyFor(&kb, i), "value");
    for (0..1800) |i| _ = try engine.del(main, keyFor(&kb, i));
    try engine.deleteBranch("copy");
    const s = engine.index.stats;
    try testing.expectEqual(@as(usize, 0), s.liveBytes());
    try testing.expectEqual(@as(usize, 0), s.liveAllocs());
    try testing.expectEqual(s.allocs, s.frees);
    try testing.expectEqual(s.alloc_bytes, s.freed_bytes);
}

test "shutdown with multiple roots after in-place and persistent inserts frees everything" {
    var engine = try Engine.init(testing.allocator);
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..300) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    try engine.createBranch("a", main);
    try engine.createBranch("b", "a");
    try engine.createBranch("empty", main);
    for (0..300) |i| _ = try engine.del("empty", keyFor(&kb, i));
    for (300..600) |i| {
        if (i % 2 == 0) try engine.set("a", keyFor(&kb, i), valueFor(&vb, i));
        if (i % 3 == 0) try engine.set("b", keyFor(&kb, i), valueFor(&vb, i));
        if (i % 5 == 0) try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
        if (i % 7 == 0) try engine.set("empty", keyFor(&kb, i), valueFor(&vb, i)); // empty root
    }
    try engine.checkIndex();
    try testing.expect(engine.index.stats.in_place_inserts > 0);
    try testing.expect(engine.index.stats.in_place_fallbacks > 0);
    // deinit asserts that every root reference is given back and no byte is left.
    engine.deinit();
}

test "an emptied branch accepts in-place inserts again" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    for (0..40) |i| try engine.set(main, keyFor(&kb, i), "v");
    for (0..40) |i| _ = try engine.del(main, keyFor(&kb, i));
    try testing.expect(rootOf(&engine, main).node == null);
    const before = engine.index.stats;
    try engine.set(main, "again", "v");
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_inserts - before.in_place_inserts);
    try testing.expectEqual(@as(usize, 2), engine.index.stats.allocs - before.allocs);
    try engine.checkIndex();
}

// --- out-of-memory ------------------------------------------------------------------------

/// Everything observable about a fixture, to prove an operation changed nothing.
const Snapshot = struct {
    node: ?*anyopaque,
    len: usize,
    live_bytes: usize,
    live_allocs: usize,
    census: Index.Census,

    fn take(f: *const Fixture) !Snapshot {
        return .{
            .node = if (f.root.node) |n| @ptrCast(n) else null,
            .len = f.root.len,
            .live_bytes = f.idx.stats.liveBytes(),
            .live_allocs = f.idx.stats.liveAllocs(),
            .census = try f.idx.census(&.{f.root}),
        };
    }

    fn expectSame(a: Snapshot, f: *const Fixture) !void {
        const b = try take(f);
        try testing.expect(a.node == b.node);
        try testing.expectEqual(a.len, b.len);
        try testing.expectEqual(a.live_bytes, b.live_bytes);
        try testing.expectEqual(a.live_allocs, b.live_allocs);
        try expectSameShape(b.census, a.census);
    }
};

test "tryInsertInPlace is atomic when ANY of its allocations fails, for every key of every shape" {
    var most_points: usize = 0;
    var rest: [40]Spec = undefined;
    for (cases) |case| {
        for (0..case.specs.len) |victim| {
            // Fail the 0th, 1st, 2nd ... allocation of the insert, until it succeeds.
            var point: usize = 0;
            while (true) : (point += 1) {
                errdefer std.debug.print("case '{s}', victim {d}, failing allocation {d}\n", .{ case.name, victim, point });
                var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
                var f = try Fixture.init(failing.allocator(), .{ .hash_fn = hexHash });
                defer f.deinit();
                try f.putSpecs(keysWithout(case.specs, victim, &rest));
                var kb: [24]u8 = undefined;
                const key = specKey(&kb, case.specs[victim]);

                const snap = try Snapshot.take(&f);
                const stats_before = f.idx.stats;
                failing.fail_index = failing.alloc_index + point;
                const result = f.idx.tryInsertInPlace(&f.root, key, "v");
                if (result) |r| {
                    try testing.expectEqual(Index.SetInPlaceResult.inserted, r);
                    try testing.expect(!failing.has_induced_failure);
                    most_points = @max(most_points, point);
                    failing.fail_index = std.math.maxInt(usize);
                    try f.idx.checkRefcounts(&.{f.root});
                    break;
                } else |err| {
                    try testing.expectEqual(error.OutOfMemory, err);
                    try testing.expect(failing.has_induced_failure);
                    failing.fail_index = std.math.maxInt(usize);
                    // Temporaries are gone; the tree, root handle, counters of success are unchanged.
                    try snap.expectSame(&f);
                    try testing.expectEqual(stats_before.in_place_inserts, f.idx.stats.in_place_inserts);
                    try f.idx.checkRefcounts(&.{f.root});
                    try testing.expect(!f.has(case.specs[victim]));
                    var kb2: [24]u8 = undefined;
                    for (case.specs, 0..) |s, i| {
                        if (i == victim) continue;
                        try testing.expect(f.idx.get(f.root, specKey(&kb2, s)) != null);
                    }
                    // And the insert works once memory is available.
                    try testing.expectEqual(Index.SetInPlaceResult.inserted, try f.idx.tryInsertInPlace(&f.root, key, "v"));
                    try f.idx.checkRefcounts(&.{f.root});
                }
            }
        }
    }
    // The deepest split (entry + twelve tables + a bucket) makes 14 allocations: failing
    // any of the 14 is survived, and the first success is at point 14.
    try testing.expectEqual(@as(usize, 14), most_points);
}

test "OOM on the insert into an empty tree: entry, then table" {
    for (0..3) |point| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
        var f = try Fixture.init(failing.allocator(), .{ .hash_fn = hexHash });
        defer f.deinit();
        failing.fail_index = failing.alloc_index + point;
        const r = f.idx.trySetInPlace(&f.root, "00000000000000aa#k", "v");
        if (point < 2) {
            try testing.expectError(error.OutOfMemory, r);
            try testing.expect(f.root.node == null);
            try testing.expectEqual(@as(usize, 0), f.root.len);
            try testing.expectEqual(@as(usize, 0), f.idx.stats.liveBytes());
        } else {
            try testing.expectEqual(Index.SetInPlaceResult.inserted, try r);
        }
    }
}

test "OOM on the entry allocation of an update through trySetInPlace changes nothing" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var f = try Fixture.init(failing.allocator(), .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1 } } });
    var kb: [24]u8 = undefined;
    const key = specKey(&kb, .{ .frags = &.{ 0, 1 } });
    const snap = try Snapshot.take(&f);
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, f.idx.trySetInPlace(&f.root, key, "new"));
    failing.fail_index = std.math.maxInt(usize);
    try snap.expectSame(&f);
    try testing.expectEqualStrings("v", f.idx.get(f.root, key).?);
    try f.idx.checkRefcounts(&.{f.root});
}

test "ineligible and exists results need no allocation, even when every allocation fails" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var f = try Fixture.init(failing.allocator(), .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1 } } });
    f.idx.retain(f.root);
    const second = f.root;
    defer f.idx.release(second);

    failing.fail_index = failing.alloc_index;
    try testing.expectEqual(Index.SetInPlaceResult.ineligible, try f.insert(.{ .frags = &.{5} }));
    failing.fail_index = std.math.maxInt(usize);
    try testing.expect(!failing.has_induced_failure);
}

test "Engine.set under allocation failure leaves the branch unchanged" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var engine = try Engine.init(failing.allocator());
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    for (0..30) |i| try engine.set(main, keyFor(&kb, i), "v");
    const live = engine.index.stats.liveBytes();
    const inserts = engine.index.stats.in_place_inserts;

    var point: usize = 0;
    while (true) : (point += 1) {
        failing.fail_index = failing.alloc_index + point;
        if (engine.set(main, "brand-new", "v")) |_| break else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            failing.fail_index = std.math.maxInt(usize);
            try testing.expectEqual(live, engine.index.stats.liveBytes());
            try testing.expectEqual(inserts, engine.index.stats.in_place_inserts);
            try expectAbsent(&engine, main, "brand-new");
            try testing.expectEqual(@as(usize, 30), try engine.dbsize(main));
            try engine.checkIndex();
        }
    }
    failing.fail_index = std.math.maxInt(usize);
    try expectValue(&engine, main, "brand-new", "v");
    try testing.expect(point >= 1);
    try engine.checkIndex();
}

// --- randomized multi-branch model ------------------------------------------------------

const n_branches = 4;
const n_keys = 64;
const branch_names = [n_branches][]const u8{ "main", "b1", "b2", "b3" };

const Op = union(enum) {
    set: struct { b: usize, k: usize, v: usize },
    del: struct { b: usize, k: usize },
    fork: struct { dst: usize, src: usize },
    drop: usize,
};

/// An engine and a plain-array reference model of every branch.
const Harness = struct {
    engine: Engine,
    options: Index.Options,
    model: [n_branches][n_keys]?usize = @splat(@splat(null)),
    alive: [n_branches]bool = .{ true, false, false, false },

    fn init(gpa: Allocator, options: Index.Options) !Harness {
        return .{ .engine = try initEngine(gpa, options), .options = options };
    }

    fn deinit(h: *Harness) void {
        h.engine.deinit();
    }

    /// Applies one operation to the engine and, only if it succeeded, to the model.
    fn run(h: *Harness, op: Op) !void {
        var kb: [32]u8 = undefined;
        var vb: [32]u8 = undefined;
        switch (op) {
            .set => |s| {
                try h.engine.set(branch_names[s.b], keyFor(&kb, s.k), valueFor(&vb, s.v));
                h.model[s.b][s.k] = s.v;
            },
            .del => |d| {
                const existed = try h.engine.del(branch_names[d.b], keyFor(&kb, d.k));
                try testing.expectEqual(h.model[d.b][d.k] != null, existed);
                h.model[d.b][d.k] = null;
            },
            .fork => |f| {
                try h.engine.createBranch(branch_names[f.dst], branch_names[f.src]);
                h.model[f.dst] = h.model[f.src];
                h.alive[f.dst] = true;
            },
            .drop => |i| {
                try h.engine.deleteBranch(branch_names[i]);
                h.model[i] = @splat(null);
                h.alive[i] = false;
            },
        }
    }

    /// Engine contents, counts and reference counts against the model.
    fn verify(h: *const Harness) !void {
        var kb: [32]u8 = undefined;
        var vb: [32]u8 = undefined;
        for (branch_names, h.alive, h.model) |name, alive, m| {
            try testing.expectEqual(alive, h.engine.hasBranch(name));
            if (!alive) continue;
            var count: usize = 0;
            for (m, 0..) |expected, k| {
                const got = try h.engine.get(name, keyFor(&kb, k));
                if (expected) |v| {
                    count += 1;
                    try testing.expectEqualStrings(valueFor(&vb, v), got orelse return error.ModelKeyMissing);
                } else {
                    try testing.expect(got == null);
                }
            }
            try testing.expectEqual(count, try h.engine.dbsize(name));
        }
        try h.engine.checkIndex();
    }

    /// Every live branch has the shape of a tree built from scratch with its keys.
    fn verifyShape(h: *const Harness) !void {
        var kb: [32]u8 = undefined;
        var vb: [32]u8 = undefined;
        for (branch_names, h.alive, h.model) |name, alive, m| {
            if (!alive) continue;
            var fresh = try Fixture.init(testing.allocator, h.options);
            defer fresh.deinit();
            for (m, 0..) |expected, k| {
                if (expected) |v| try fresh.put(keyFor(&kb, k), valueFor(&vb, v));
            }
            const actual = try h.engine.index.census(&.{h.engine.branches.get(name).?.root});
            try expectSameShape(actual, try fresh.idx.census(&.{fresh.root}));
        }
    }
};

/// The shape of the operation mix over a run.
const Mix = struct {
    /// Percent (of 100): below `set` a SET, below `del` a DEL, then fork/drop/read.
    fill_set: u8,
    fill_del: u8,
    late_set: u8,
    late_del: u8,
};

fn runModel(options: Index.Options, seed: u64, steps: usize, mix: Mix) !void {
    var h = try Harness.init(testing.allocator, options);
    defer h.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    for (0..steps) |step| {
        const late = step >= steps / 3;
        const roll = rng.uintLessThan(u8, 100);
        const set_limit: u8 = if (late) mix.late_set else mix.fill_set;
        const del_limit: u8 = if (late) mix.late_del else mix.fill_del;

        var live: [n_branches]usize = undefined;
        var dead: [n_branches]usize = undefined;
        var n_live: usize = 0;
        var n_dead: usize = 0;
        for (h.alive, 0..) |a, i| {
            if (a) {
                live[n_live] = i;
                n_live += 1;
            } else {
                dead[n_dead] = i;
                n_dead += 1;
            }
        }
        const b = live[rng.uintLessThan(usize, n_live)];
        const k = rng.uintLessThan(usize, n_keys);

        if (roll < set_limit) {
            try h.run(.{ .set = .{ .b = b, .k = k, .v = rng.int(u16) } });
        } else if (roll < del_limit) {
            try h.run(.{ .del = .{ .b = b, .k = k } });
        } else if (roll < 93 and n_dead > 0) {
            try h.run(.{ .fork = .{ .dst = dead[rng.uintLessThan(usize, n_dead)], .src = b } });
        } else if (roll < 98 and n_live > 1) {
            const victim = live[1 + rng.uintLessThan(usize, n_live - 1)]; // never main (live[0] == 0)
            try h.run(.{ .drop = victim });
        } else {
            var kb: [32]u8 = undefined;
            const got = try h.engine.get(branch_names[b], keyFor(&kb, k));
            try testing.expectEqual(h.model[b][k] != null, got != null);
        }
        if (rng.uintLessThan(u8, 25) == 0) try h.verify();
        if (rng.uintLessThan(u16, 400) == 0) try h.verifyShape();
    }
    try h.verify();
    try h.verifyShape();
    // Both the optimized paths and the fallbacks were exercised.
    const s = h.engine.index.stats;
    try testing.expect(s.in_place_inserts > 0);
    try testing.expect(s.in_place_updates > 0);
    try testing.expect(s.in_place_fallbacks > 0);
    try testing.expect(s.in_place_deletes > 0);
}

// Mixes: fill phase / late phase. Branch forks and drops keep regaining and losing
// exclusivity in every one of them.
const insert_heavy: Mix = .{ .fill_set = 70, .fill_del = 78, .late_set = 55, .late_del = 75 };
const churn: Mix = .{ .fill_set = 45, .fill_del = 70, .late_set = 40, .late_del = 78 };

test "randomized multi-branch model with in-place INSERT (default hash)" {
    try runModel(.{}, 11, 3_000, insert_heavy);
    try runModel(.{}, 12, 3_000, churn);
    try runModel(.{}, 0xBADC0DE, 3_000, insert_heavy);
}

test "randomized multi-branch model with in-place INSERT (colliding hashes)" {
    // Colliding hashes make buckets and chains long; fewer steps (slow Debug allocator).
    try runModel(.{ .hash_fn = weakHash }, 13, 2_500, insert_heavy);
    try runModel(.{ .hash_fn = tinyHash }, 14, 1_500, churn);
    try runModel(.{ .hash_fn = collideAll }, 15, 1_200, insert_heavy);
}

/// Replays a script with the allocator failing from `fail_index` on. Returns whether a
/// failure was induced (the sweep ends when a run completes without one).
fn sweepOnce(options: Index.Options, fail_index: usize) !bool {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
    var h = Harness.init(failing.allocator(), options) catch |err| {
        try testing.expectEqual(error.OutOfMemory, err);
        return true;
    };
    defer h.deinit();

    var prng = std.Random.DefaultPrng.init(77);
    const rng = prng.random();
    var ops: [180]Op = undefined;
    var n: usize = 0;
    for (0..20) |k| {
        ops[n] = .{ .set = .{ .b = 0, .k = k, .v = k } };
        n += 1;
    }
    ops[n] = .{ .fork = .{ .dst = 1, .src = 0 } };
    n += 1;
    ops[n] = .{ .fork = .{ .dst = 2, .src = 1 } };
    n += 1;
    for (0..80) |_| {
        const b = rng.uintLessThan(usize, 3);
        const k = rng.uintLessThan(usize, 40);
        ops[n] = if (rng.uintLessThan(u8, 4) != 0)
            .{ .set = .{ .b = b, .k = k, .v = rng.int(u16) } }
        else
            .{ .del = .{ .b = b, .k = k } };
        n += 1;
    }
    ops[n] = .{ .drop = 1 };
    n += 1;
    for (20..40) |k| {
        ops[n] = .{ .set = .{ .b = 0, .k = k, .v = k } };
        n += 1;
    }
    for (0..24) |k| {
        ops[n] = .{ .set = .{ .b = 2, .k = 40 + k % 20, .v = k } };
        n += 1;
    }

    for (ops[0..n]) |op| {
        h.run(op) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            // The failed operation must not have changed anything.
            failing.fail_index = std.math.maxInt(usize);
            try h.verify();
            return true;
        };
    }
    try testing.expect(!failing.has_induced_failure);
    failing.fail_index = std.math.maxInt(usize);
    try h.verify();
    return false;
}

test "OOM sweep over a fork / set / delete script leaves the engine consistent at every point" {
    for ([_]Index.Options{
        .{},
        .{ .hash_fn = weakHash },
        .{ .hash_fn = tinyHash },
        .{ .hash_fn = collideAll },
    }) |options| {
        var fail_index: usize = 0;
        while (try sweepOnce(options, fail_index)) : (fail_index += 1) {}
        // The script allocates a lot; a sweep that ended at once would test nothing.
        try testing.expect(fail_index > 100);
    }
}

// --- the persistent Index.set is unchanged ------------------------------------------------

test "Index.set stays persistent for a new key even when the root is exclusively owned" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{0} }, .{ .frags = &.{1} } });
    const old_node = f.root.node;
    try testing.expectEqual(@as(u32, 1), f.root.node.?.refs);

    var kb: [24]u8 = undefined;
    const next = try f.idx.set(f.root, specKey(&kb, .{ .frags = &.{2} }), "v");
    defer f.idx.release(next);
    // The input version is exactly what it was; the result is a different table.
    try testing.expect(f.root.node == old_node);
    try testing.expect(next.node != old_node);
    try testing.expectEqual(@as(usize, 2), f.root.len);
    try testing.expectEqual(@as(usize, 3), next.len);
    try testing.expect(f.idx.get(f.root, specKey(&kb, .{ .frags = &.{2} })) == null);
    try testing.expectEqual(@as(usize, 0), f.idx.stats.in_place_inserts);
    try testing.expectEqual(@as(usize, 0), f.idx.stats.in_place_fallbacks);
    try f.idx.checkRefcounts(&.{ f.root, next });
}

test "Index.set under allocation failure still leaves the input untouched" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var f = try Fixture.init(failing.allocator(), .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{1} } });
    var kb: [24]u8 = undefined;
    const key = specKey(&kb, .{ .frags = &.{ 0, 1 } });
    const snap = try Snapshot.take(&f);
    var point: usize = 0;
    while (true) : (point += 1) {
        failing.fail_index = failing.alloc_index + point;
        if (f.idx.set(f.root, key, "v")) |r| {
            failing.fail_index = std.math.maxInt(usize);
            f.idx.release(r);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            failing.fail_index = std.math.maxInt(usize);
            try snap.expectSame(&f);
            try f.idx.checkRefcounts(&.{f.root});
        }
    }
    try testing.expect(point > 0);
}

test "in-place inserts and the persistent set can be mixed on one root and agree" {
    var a = try Fixture.init(testing.allocator, .{});
    defer a.deinit();
    var b = try Fixture.init(testing.allocator, .{});
    defer b.deinit();
    var kb: [32]u8 = undefined;
    for (0..1500) |i| {
        const key = keyFor(&kb, i);
        if (i % 3 == 0) {
            try a.put(key, "v"); // persistent
        } else {
            try testing.expectEqual(Index.SetInPlaceResult.inserted, try a.idx.tryInsertInPlace(&a.root, key, "v"));
        }
        try b.put(key, "v");
    }
    try expectSameShape(try a.idx.census(&.{a.root}), try b.idx.census(&.{b.root}));
    try a.idx.checkRefcounts(&.{a.root});
    try testing.expectEqual(@as(usize, 1000), a.idx.stats.in_place_inserts);
}
