//! Correctness of the ownership-aware in-place DEL (`Index.tryDeleteInPlace`, used by
//! `Engine.del`).
//!
//! Covers: exclusive hit and miss; shared-root fallback; branch isolation; regained
//! exclusivity after deleting a sharing branch; root becoming empty; collapse over one
//! and several levels; hash-exhaustion buckets (forced with a test hash function);
//! survivors moved and the removed entry released exactly once; allocation counts and
//! out-of-memory at every allocation point; refcounts and canonical shape after every
//! kind of removal; a randomized multi-branch model; shutdown with several roots; and
//! regression tests that the persistent `Index.delete` is untouched.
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

/// An engine over `hexHash` holding exactly the keys of `specs`, each with value "v".
fn hexEngine(gpa: Allocator, specs: []const Spec) !Engine {
    var engine = try initEngine(gpa, .{ .hash_fn = hexHash });
    errdefer engine.deinit();
    var kb: [24]u8 = undefined;
    for (specs) |s| try engine.set(main, specKey(&kb, s), "v");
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

    /// Persistent `delete`, releasing the superseded version.
    fn delPersistent(f: *Fixture, key: []const u8) !void {
        const next = try f.idx.delete(f.root, key);
        f.idx.release(f.root);
        f.root = next;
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
// Fragments are written level 0 first. Each case lists the whole key set; the tests below
// delete every key of it (and drain it in several orders).

const Case = struct { name: []const u8, specs: []const Spec };

const same12 = [_]u5{ 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3 };
const same12_b = [_]u5{ 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 5 };
const same12_c = [_]u5{ 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 6 };
const near12 = [_]u5{ 3, 3, 3, 3, 3, 3, 4 };

const cases = [_]Case{
    .{ .name = "single key", .specs = &.{.{ .frags = &.{0} }} },
    .{ .name = "two root entries", .specs = &.{ .{ .frags = &.{0} }, .{ .frags = &.{1} } } },
    .{ .name = "one-level collapse, root has another key", .specs = &.{
        .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1 } }, .{ .frags = &.{1} },
    } },
    .{ .name = "one-level collapse, root has one slot", .specs = &.{
        .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1 } },
    } },
    .{ .name = "multi-level collapse to the root", .specs = &.{
        .{ .frags = &.{ 0, 0, 0, 0, 0 } }, .{ .frags = &.{ 0, 0, 0, 0, 1 } }, .{ .frags = &.{1} },
    } },
    .{ .name = "multi-level collapse stopping mid-chain", .specs = &.{
        .{ .frags = &.{ 0, 0, 0, 0, 0 } }, .{ .frags = &.{ 0, 0, 0, 0, 1 } },
        .{ .frags = &.{ 0, 0, 1 } },       .{ .frags = &.{1} },
    } },
    .{ .name = "leaf with three entries (plain shrink)", .specs = &.{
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
    .{ .name = "wide root", .specs = &wide_root },
};

const wide_root = blk: {
    var out: [32]Spec = undefined;
    for (&out, 0..) |*s, i| s.* = .{ .frags = &.{@as(u5, @intCast(i))} };
    break :blk out;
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

// --- the index primitive -----------------------------------------------------------------

test "tryDeleteInPlace matches the persistent delete for every key of every shape" {
    var rest: [40]Spec = undefined;
    for (cases) |case| {
        for (0..case.specs.len) |victim| {
            errdefer std.debug.print("case '{s}', victim {d}\n", .{ case.name, victim });
            var kb: [24]u8 = undefined;
            const victim_key = specKey(&kb, case.specs[victim]);

            var a = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
            defer a.deinit();
            try a.putSpecs(case.specs);
            var b = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
            defer b.deinit();
            try b.putSpecs(case.specs);
            var c = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
            defer c.deinit();
            try c.putSpecs(keysWithout(case.specs, victim, &rest));

            const before = a.idx.stats;
            try testing.expectEqual(Index.DeleteInPlaceResult.removed, try a.idx.tryDeleteInPlace(&a.root, victim_key));
            const d = Delta.between(before, a.idx.stats);
            // At most one allocation (the replacement table), and the entry is freed.
            try testing.expect(d.allocs <= 1);
            try testing.expect(d.frees >= 1);
            try testing.expectEqual(@as(usize, 1), a.idx.stats.in_place_deletes);
            try testing.expectEqual(@as(usize, 0), a.idx.stats.in_place_delete_fallbacks);
            // No root reference was acquired or released.
            try testing.expectEqual(before.root_refs_acquired, a.idx.stats.root_refs_acquired);
            try testing.expectEqual(before.root_refs_released, a.idx.stats.root_refs_released);

            try b.delPersistent(victim_key);

            try testing.expectEqual(c.idx.len(c.root), a.idx.len(a.root));
            try testing.expectEqual(b.idx.len(b.root), a.idx.len(a.root));
            try testing.expect(a.idx.get(a.root, victim_key) == null);
            var kb2: [24]u8 = undefined;
            for (case.specs, 0..) |s, i| {
                if (i == victim) continue;
                try testing.expectEqualStrings("v", a.idx.get(a.root, specKey(&kb2, s)) orelse return error.KeyMissing);
            }
            // Same shape as the persistent result and as never having inserted the key.
            try expectSameShape(try a.idx.census(&.{a.root}), try b.idx.census(&.{b.root}));
            try expectSameShape(try a.idx.census(&.{a.root}), try c.idx.census(&.{c.root}));
            try a.idx.checkRefcounts(&.{a.root});
        }
    }
}

test "draining every shape in several orders stays equal to the persistent delete" {
    for (cases) |case| {
        for (0..3) |order| {
            errdefer std.debug.print("case '{s}', order {d}\n", .{ case.name, order });
            var a = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
            defer a.deinit();
            try a.putSpecs(case.specs);
            var b = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
            defer b.deinit();
            try b.putSpecs(case.specs);

            const n = case.specs.len;
            var ids: [40]usize = undefined;
            for (0..n) |i| ids[i] = i;
            switch (order) {
                0 => {},
                1 => std.mem.reverse(usize, ids[0..n]),
                else => {
                    var prng = std.Random.DefaultPrng.init(n);
                    prng.random().shuffle(usize, ids[0..n]);
                },
            }
            var kb: [24]u8 = undefined;
            for (ids[0..n], 0..) |id, step| {
                const key = specKey(&kb, case.specs[id]);
                try testing.expectEqual(Index.DeleteInPlaceResult.removed, try a.idx.tryDeleteInPlace(&a.root, key));
                try b.delPersistent(key);
                try testing.expectEqual(n - step - 1, a.idx.len(a.root));
                try expectSameShape(try a.idx.census(&.{a.root}), try b.idx.census(&.{b.root}));
                try a.idx.checkRefcounts(&.{a.root});
            }
            try testing.expect(a.root.node == null);
            try testing.expectEqual(@as(usize, 0), a.idx.stats.liveBytes());
        }
    }
}

test "tryDeleteInPlace returns absent without touching anything" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();

    // Empty root.
    try testing.expectEqual(Index.DeleteInPlaceResult.absent, try f.idx.tryDeleteInPlace(&f.root, "00000000000000aa#z"));
    try testing.expect(f.root.node == null);

    try f.putSpecs(&.{ .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1 } }, .{ .frags = &.{ 1, 4 } }, .{ .frags = &same12, .tag = 'a' } });
    const node = f.root.node;
    const before = f.idx.stats;
    var kb: [24]u8 = undefined;
    // Bit not set at the root; slot holds a different key; a different key in a leaf;
    // same hash as a stored key but a different tag; a key that differs at level 2.
    const probes = [_]Spec{
        .{ .frags = &.{9} },
        .{ .frags = &.{1} },
        .{ .frags = &.{ 0, 2 } },
        .{ .frags = &.{ 0, 0 }, .tag = 'q' },
        .{ .frags = &same12, .tag = 'z' },
        .{ .frags = &.{ 0, 0, 7 } },
    };
    for (probes) |p| {
        try testing.expectEqual(Index.DeleteInPlaceResult.absent, try f.idx.tryDeleteInPlace(&f.root, specKey(&kb, p)));
    }
    try testing.expect(f.root.node == node);
    try testing.expectEqual(@as(usize, 4), f.root.len);
    try testing.expectEqual(before.allocs, f.idx.stats.allocs);
    try testing.expectEqual(before.frees, f.idx.stats.frees);
    try testing.expectEqual(@as(usize, probes.len + 1), f.idx.stats.in_place_delete_misses);
    try testing.expectEqual(@as(usize, 0), f.idx.stats.in_place_deletes);
    try testing.expectEqual(@as(usize, 0), f.idx.stats.in_place_delete_fallbacks);
    try f.idx.checkRefcounts(&.{f.root});
}

test "tryDeleteInPlace is ineligible as soon as a table on the path is shared" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1 } }, .{ .frags = &.{1} } });
    var kb: [24]u8 = undefined;
    const key_deep = specKey(&kb, .{ .frags = &.{ 0, 0 } });

    // A second holder of the same version: the root table has refs == 2.
    f.idx.retain(f.root);
    const second = f.root;
    const node = f.root.node;
    const before = f.idx.stats;
    try testing.expectEqual(Index.DeleteInPlaceResult.ineligible, try f.idx.tryDeleteInPlace(&f.root, key_deep));
    // Even a miss, and even a key stored in the root table itself, is not decided here.
    try testing.expectEqual(Index.DeleteInPlaceResult.ineligible, try f.idx.tryDeleteInPlace(&f.root, "00000000000000ff#z"));
    var kb2: [24]u8 = undefined;
    const key_root = specKey(&kb2, .{ .frags = &.{1} });
    try testing.expectEqual(Index.DeleteInPlaceResult.ineligible, try f.idx.tryDeleteInPlace(&f.root, key_root));
    try testing.expect(f.root.node == node and second.node == node);
    try testing.expectEqual(@as(usize, 3), f.root.len);
    try testing.expectEqual(before.allocs, f.idx.stats.allocs);
    try testing.expectEqual(before.frees, f.idx.stats.frees);
    try testing.expectEqual(@as(usize, 3), f.idx.stats.in_place_delete_fallbacks);
    try testing.expectEqual(@as(usize, 0), f.idx.stats.in_place_deletes);
    try f.idx.checkRefcounts(&.{ f.root, second });
    f.idx.release(second);

    // Exclusive root, shared child: `v2` copies the root table and shares the level-1
    // table with `f.root`. A deep key is ineligible; a key stored in the root table is
    // fine (only the root table changes, and `v2` has its own root table).
    const v2 = try f.idx.set(f.root, "00000000000000cc#z", "x");
    defer f.idx.release(v2);
    try testing.expectEqual(@as(u32, 1), f.root.node.?.refs);
    try testing.expectEqual(Index.DeleteInPlaceResult.ineligible, try f.idx.tryDeleteInPlace(&f.root, key_deep));
    try testing.expectEqual(Index.DeleteInPlaceResult.removed, try f.idx.tryDeleteInPlace(&f.root, key_root));
    try testing.expectEqual(@as(usize, 2), f.root.len);
    try testing.expect(f.idx.get(f.root, key_root) == null);
    try testing.expect(f.idx.get(f.root, key_deep) != null);
    // The other version still has everything.
    try testing.expectEqual(@as(usize, 4), v2.len);
    try testing.expect(f.idx.get(v2, key_root) != null);
    try testing.expect(f.idx.get(v2, key_deep) != null);
    try f.idx.checkRefcounts(&.{ f.root, v2 });
}

test "a deleted-from root keeps working with the other in-place operations" {
    var f = try Fixture.init(testing.allocator, .{ .hash_fn = hexHash });
    defer f.deinit();
    try f.putSpecs(&.{ .{ .frags = &.{0} }, .{ .frags = &.{1} }, .{ .frags = &.{ 2, 0 } }, .{ .frags = &.{ 2, 1 } } });
    var kb: [24]u8 = undefined;
    // The root table is replaced by a smaller one; the root handle follows it.
    try testing.expectEqual(Index.DeleteInPlaceResult.removed, try f.idx.tryDeleteInPlace(&f.root, specKey(&kb, .{ .frags = &.{0} })));
    try testing.expectEqual(Index.InPlaceResult.done, try f.idx.tryUpdateInPlace(f.root, specKey(&kb, .{ .frags = &.{1} }), "updated"));
    try testing.expectEqualStrings("updated", f.idx.get(f.root, specKey(&kb, .{ .frags = &.{1} })).?);
    // Collapse, then an insert (persistent) and another in-place delete on the result.
    try testing.expectEqual(Index.DeleteInPlaceResult.removed, try f.idx.tryDeleteInPlace(&f.root, specKey(&kb, .{ .frags = &.{ 2, 0 } })));
    try f.put("00000000000000ee#n", "n");
    try testing.expectEqual(Index.DeleteInPlaceResult.removed, try f.idx.tryDeleteInPlace(&f.root, "00000000000000ee#n"));
    try testing.expectEqual(@as(usize, 2), f.root.len);
    try f.idx.checkRefcounts(&.{f.root});
}

// --- exact allocator accounting -----------------------------------------------------------

test "leaf shrink: one table allocated, old table and entry freed, nothing else touched" {
    var engine = try hexEngine(testing.allocator, &.{ .{ .frags = &.{0} }, .{ .frags = &.{1} }, .{ .frags = &.{2} } });
    defer engine.deinit();
    var kb: [24]u8 = undefined;
    const key = specKey(&kb, .{ .frags = &.{1} });
    const entry_bytes = entry_header + key.len + 1;
    const live = engine.index.stats.liveBytes();
    const before = engine.index.stats;

    try testing.expect(try engine.del(main, key));

    const d = Delta.between(before, engine.index.stats);
    try testing.expectEqual(@as(usize, 1), d.allocs);
    try testing.expectEqual(tableBytes(2), d.alloc_bytes);
    try testing.expectEqual(@as(usize, 2), d.frees);
    try testing.expectEqual(tableBytes(3) + entry_bytes, d.freed_bytes);
    try testing.expectEqual(live - slot_size - entry_bytes, engine.index.stats.liveBytes());
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_deletes - before.in_place_deletes);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_delete_fallbacks);
    try testing.expectEqual(@as(usize, 2), try engine.dbsize(main));
    try expectAbsent(&engine, main, key);
    try engine.checkIndex();
}

test "one-level collapse allocates nothing: the sibling entry moves up into the parent" {
    var engine = try hexEngine(testing.allocator, &.{ .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1 } }, .{ .frags = &.{1} } });
    defer engine.deinit();
    var kb: [24]u8 = undefined;
    var kb2: [24]u8 = undefined;
    const key = specKey(&kb, .{ .frags = &.{ 0, 0 } });
    const entry_bytes = entry_header + key.len + 1;
    const root_node = rootOf(&engine, main).node;
    const before = engine.index.stats;

    try testing.expect(try engine.del(main, key));

    const d = Delta.between(before, engine.index.stats);
    try testing.expectEqual(@as(usize, 0), d.allocs);
    try testing.expectEqual(@as(usize, 2), d.frees); // the level-1 table and the entry
    try testing.expectEqual(tableBytes(2) + entry_bytes, d.freed_bytes);
    // The root table keeps its size and identity.
    try testing.expect(rootOf(&engine, main).node == root_node);
    try expectValue(&engine, main, specKey(&kb2, .{ .frags = &.{ 0, 1 } }), "v");
    try expectValue(&engine, main, specKey(&kb2, .{ .frags = &.{1} }), "v");
    try engine.checkIndex();
}

test "multi-level collapse frees the whole chain and moves the survivor once" {
    var engine = try hexEngine(testing.allocator, &.{
        .{ .frags = &.{ 0, 0, 0, 0, 0 } }, .{ .frags = &.{ 0, 0, 0, 0, 1 } }, .{ .frags = &.{1} },
    });
    defer engine.deinit();
    var kb: [24]u8 = undefined;
    var kb2: [24]u8 = undefined;
    const key = specKey(&kb, .{ .frags = &.{ 0, 0, 0, 0, 0 } });
    const survivor_key = specKey(&kb2, .{ .frags = &.{ 0, 0, 0, 0, 1 } });
    const entry_bytes = entry_header + key.len + 1;
    const before = engine.index.stats;

    try testing.expect(try engine.del(main, key));

    const d = Delta.between(before, engine.index.stats);
    try testing.expectEqual(@as(usize, 0), d.allocs);
    // Levels 1-3 hold one slot each, level 4 two; plus the entry.
    try testing.expectEqual(@as(usize, 5), d.frees);
    try testing.expectEqual(3 * tableBytes(1) + tableBytes(2) + entry_bytes, d.freed_bytes);
    try expectValue(&engine, main, survivor_key, "v");
    // The survivor was moved, not copied: still exactly one reference (checkIndex
    // verifies every count), and the tree is the canonical two-slot root.
    const c = try engine.census();
    try testing.expectEqual(@as(usize, 1), c.tables);
    try testing.expectEqual(@as(usize, 2), c.rows);
    try testing.expectEqual(@as(usize, 2), c.entries);
    try engine.checkIndex();
}

test "collapse stops at the first ancestor that keeps other slots" {
    var engine = try hexEngine(testing.allocator, &.{
        .{ .frags = &.{ 0, 0, 0, 0, 0 } }, .{ .frags = &.{ 0, 0, 0, 0, 1 } },
        .{ .frags = &.{ 0, 0, 1 } },       .{ .frags = &.{1} },
    });
    defer engine.deinit();
    var kb: [24]u8 = undefined;
    const before = engine.index.stats;

    try testing.expect(try engine.del(main, specKey(&kb, .{ .frags = &.{ 0, 0, 0, 0, 0 } })));

    const d = Delta.between(before, engine.index.stats);
    try testing.expectEqual(@as(usize, 0), d.allocs);
    try testing.expectEqual(@as(usize, 3), d.frees); // levels 3 and 4 and the entry
    // Root, level 1, and level 2 (now holding the moved survivor and the other entry).
    const c = try engine.census();
    try testing.expectEqual(@as(usize, 3), c.tables);
    try testing.expectEqual(@as(usize, 3), c.entries);
    try engine.checkIndex();
}

test "table whose sibling is a table does not collapse: it shrinks to a one-slot chain" {
    var engine = try hexEngine(testing.allocator, &.{
        .{ .frags = &.{ 0, 0 } }, .{ .frags = &.{ 0, 1, 0 } }, .{ .frags = &.{ 0, 1, 1 } }, .{ .frags = &.{1} },
    });
    defer engine.deinit();
    var kb: [24]u8 = undefined;
    const before = engine.index.stats;
    try testing.expect(try engine.del(main, specKey(&kb, .{ .frags = &.{ 0, 0 } })));
    const d = Delta.between(before, engine.index.stats);
    try testing.expectEqual(@as(usize, 1), d.allocs);
    try testing.expectEqual(tableBytes(1), d.alloc_bytes);
    try testing.expectEqual(@as(usize, 2), d.frees);
    try engine.checkIndex();
}

test "root becoming empty: root is null, everything freed, the branch is reusable" {
    var engine = try hexEngine(testing.allocator, &.{.{ .frags = &.{5} }});
    defer engine.deinit();
    var kb: [24]u8 = undefined;
    const key = specKey(&kb, .{ .frags = &.{5} });
    const before = engine.index.stats;

    try testing.expect(try engine.del(main, key));
    try testing.expect(rootOf(&engine, main).node == null);
    try testing.expectEqual(@as(usize, 0), try engine.dbsize(main));
    try testing.expectEqual(@as(usize, 0), engine.index.stats.liveBytes());
    const d = Delta.between(before, engine.index.stats);
    try testing.expectEqual(@as(usize, 0), d.allocs);
    try testing.expectEqual(@as(usize, 2), d.frees);
    // The root handle still counts as one reference.
    try testing.expectEqual(@as(usize, 1), engine.index.stats.liveRootRefs());
    try engine.checkIndex();

    // Deleting again is an exclusive miss; setting works and is exclusive again.
    try testing.expect(!try engine.del(main, key));
    try engine.set(main, key, "again");
    try expectValue(&engine, main, key, "again");
    try testing.expect(try engine.del(main, key));
    try testing.expectEqual(@as(usize, 0), engine.index.stats.liveBytes());
}

test "root keeps one slot after a collapse through a long chain, then empties" {
    var engine = try hexEngine(testing.allocator, &.{
        .{ .frags = &.{ 0, 0, 0, 0, 0 } }, .{ .frags = &.{ 0, 0, 0, 0, 1 } },
    });
    defer engine.deinit();
    var kb: [24]u8 = undefined;
    var kb2: [24]u8 = undefined;
    try testing.expect(try engine.del(main, specKey(&kb, .{ .frags = &.{ 0, 0, 0, 0, 0 } })));
    // Only the root table remains, holding the survivor directly.
    const c = try engine.census();
    try testing.expectEqual(@as(usize, 1), c.tables);
    try testing.expectEqual(@as(usize, 1), c.rows);
    try expectValue(&engine, main, specKey(&kb2, .{ .frags = &.{ 0, 0, 0, 0, 1 } }), "v");
    try engine.checkIndex();
    try testing.expect(try engine.del(main, specKey(&kb2, .{ .frags = &.{ 0, 0, 0, 0, 1 } })));
    try testing.expect(rootOf(&engine, main).node == null);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.liveBytes());
}

// --- buckets ---------------------------------------------------------------------------

test "bucket of three shrinks to a bucket of two, then collapses through twelve levels" {
    const specs = [_]Spec{
        .{ .frags = &same12, .tag = 'a' }, .{ .frags = &same12, .tag = 'b' }, .{ .frags = &same12, .tag = 'c' },
        .{ .frags = &.{4} },
    };
    var engine = try hexEngine(testing.allocator, &specs);
    defer engine.deinit();
    var kb: [24]u8 = undefined;
    const entry_bytes = entry_header + 18 + 1;

    // Middle element of the bucket: shrink, preserving the order of the others.
    var before = engine.index.stats;
    try testing.expect(try engine.del(main, specKey(&kb, specs[1])));
    var d = Delta.between(before, engine.index.stats);
    try testing.expectEqual(@as(usize, 1), d.allocs);
    try testing.expectEqual(tableBytes(2), d.alloc_bytes);
    try testing.expectEqual(@as(usize, 2), d.frees);
    try testing.expectEqual(tableBytes(3) + entry_bytes, d.freed_bytes);
    try expectValue(&engine, main, specKey(&kb, specs[0]), "v");
    try expectValue(&engine, main, specKey(&kb, specs[2]), "v");
    try expectAbsent(&engine, main, specKey(&kb, specs[1]));
    try engine.checkIndex();

    // Bucket of two: the survivor climbs 12 single-slot tables into the root.
    before = engine.index.stats;
    try testing.expect(try engine.del(main, specKey(&kb, specs[0])));
    d = Delta.between(before, engine.index.stats);
    try testing.expectEqual(@as(usize, 0), d.allocs);
    // Levels 1..12 (one slot each), the bucket (two), the entry.
    try testing.expectEqual(@as(usize, 14), d.frees);
    try testing.expectEqual(12 * tableBytes(1) + tableBytes(2) + entry_bytes, d.freed_bytes);
    try expectValue(&engine, main, specKey(&kb, specs[2]), "v");
    const c = try engine.census();
    try testing.expectEqual(@as(usize, 1), c.tables);
    try testing.expectEqual(@as(usize, 2), c.rows);
    try engine.checkIndex();
}

test "bucket entries are found by key, not by position, at every position" {
    inline for (0..5) |victim| {
        var engine = try initEngine(testing.allocator, .{ .hash_fn = collideAll });
        defer engine.deinit();
        var kb: [32]u8 = undefined;
        var vb: [32]u8 = undefined;
        for (0..5) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
        try testing.expect(try engine.del(main, keyFor(&kb, victim)));
        for (0..5) |i| {
            if (i == victim) {
                try expectAbsent(&engine, main, keyFor(&kb, i));
            } else {
                try expectValue(&engine, main, keyFor(&kb, i), valueFor(&vb, i));
            }
        }
        try testing.expect(!try engine.del(main, keyFor(&kb, victim)));
        try testing.expectEqual(@as(usize, 4), try engine.dbsize(main));
        try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_deletes);
        try engine.checkIndex();
    }
}

test "a whole colliding bucket drained one by one leaves nothing behind" {
    var engine = try initEngine(testing.allocator, .{ .hash_fn = collideAll });
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    const n = 40;
    for (0..n) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    var k: usize = 0;
    for (0..n) |step| {
        k = (k + 17) % n; // 17 is coprime with 40: visits every key once
        try testing.expect(try engine.del(main, keyFor(&kb, k)));
        try testing.expectEqual(n - step - 1, try engine.dbsize(main));
        if (step % 5 == 0) try engine.checkIndex();
    }
    try testing.expect(rootOf(&engine, main).node == null);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.liveBytes());
    try testing.expectEqual(@as(usize, n), engine.index.stats.in_place_deletes);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_delete_fallbacks);
}

// --- engine behaviour ------------------------------------------------------------------

test "exclusive miss allocates and frees nothing and keeps the same root" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..300) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    const node = rootOf(&engine, main).node;
    const before = engine.index.stats;

    try testing.expect(!try engine.del(main, "never-inserted"));
    try testing.expect(!try engine.del(main, "key:300"));

    const d = Delta.between(before, engine.index.stats);
    try testing.expectEqual(@as(usize, 0), d.allocs);
    try testing.expectEqual(@as(usize, 0), d.frees);
    // No root reference traffic either (the old fallback retained and released one).
    try testing.expectEqual(before.root_refs_acquired, engine.index.stats.root_refs_acquired);
    try testing.expectEqual(before.root_refs_released, engine.index.stats.root_refs_released);
    try testing.expectEqual(@as(usize, 2), engine.index.stats.in_place_delete_misses);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_deletes);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_delete_fallbacks);
    try testing.expect(rootOf(&engine, main).node == node);
    try testing.expectEqual(@as(usize, 300), try engine.dbsize(main));
    try engine.checkIndex();
}

test "DEL on an empty branch is an exclusive miss" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    try testing.expect(!try engine.del(main, "x"));
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_delete_misses);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.allocs);
    try engine.checkIndex();
}

test "DEL on an unknown branch fails and changes nothing" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    try engine.set(main, "k", "v");
    const before = engine.index.stats;
    try testing.expectError(error.BranchNotFound, engine.del("nope", "k"));
    try testing.expectEqual(before, engine.index.stats);
    try expectValue(&engine, main, "k", "v");
}

test "return contract: true once, then false; DBSIZE follows" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..50) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    for (0..50) |i| {
        try testing.expect(try engine.del(main, keyFor(&kb, i)));
        try testing.expect(!try engine.del(main, keyFor(&kb, i)));
        try testing.expectEqual(49 - i, try engine.dbsize(main));
    }
    try testing.expectEqual(@as(usize, 50), engine.index.stats.in_place_deletes);
    try testing.expectEqual(@as(usize, 50), engine.index.stats.in_place_delete_misses);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_delete_fallbacks);
}

test "shared root falls back to the persistent delete and isolates the sibling branch" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..100) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    try engine.createBranch("dev", main);

    const before = engine.index.stats;
    try testing.expect(try engine.del("dev", "key:7"));

    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_deletes - before.in_place_deletes);
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_delete_fallbacks - before.in_place_delete_fallbacks);
    try testing.expect(engine.index.stats.allocs - before.allocs >= 1); // path copy
    try expectValue(&engine, main, "key:7", "val:7");
    try expectAbsent(&engine, "dev", "key:7");
    try testing.expectEqual(@as(usize, 100), try engine.dbsize(main));
    try testing.expectEqual(@as(usize, 99), try engine.dbsize("dev"));
    try testing.expect(!Index.sameVersion(rootOf(&engine, main), rootOf(&engine, "dev")));
    try engine.checkIndex();

    // A shared-root miss also falls back (the persistent delete returns the same root).
    try engine.createBranch("dev2", main);
    const before_miss = engine.index.stats;
    try testing.expect(!try engine.del("dev2", "missing"));
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_delete_fallbacks - before_miss.in_place_delete_fallbacks);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.allocs - before_miss.allocs);
    try testing.expect(Index.sameVersion(rootOf(&engine, main), rootOf(&engine, "dev2")));
    try engine.checkIndex();
}

test "branch isolation: deletes on either side never show up on the other" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    const n = 400;
    for (0..n) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    try engine.createBranch("child", main);

    // Interleave: main deletes multiples of 3, child multiples of 5 (some overlap).
    for (0..n) |i| {
        if (i % 3 == 0) try testing.expect(try engine.del(main, keyFor(&kb, i)));
        if (i % 5 == 0) try testing.expect(try engine.del("child", keyFor(&kb, i)));
    }
    for (0..n) |i| {
        if (i % 3 == 0) {
            try expectAbsent(&engine, main, keyFor(&kb, i));
        } else {
            try expectValue(&engine, main, keyFor(&kb, i), valueFor(&vb, i));
        }
        if (i % 5 == 0) {
            try expectAbsent(&engine, "child", keyFor(&kb, i));
        } else {
            try expectValue(&engine, "child", keyFor(&kb, i), valueFor(&vb, i));
        }
    }
    try engine.checkIndex();
    // Both used the fast path once their own top tables became private, and the
    // persistent path while tables were still shared.
    try testing.expect(engine.index.stats.in_place_deletes > 0);
    try testing.expect(engine.index.stats.in_place_delete_fallbacks > 0);
}

test "a snapshot branch never changes while the other branch deletes everything" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    const n = 500;
    for (0..n) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    try engine.createBranch("snap", main);
    for (0..n) |i| try testing.expect(try engine.del(main, keyFor(&kb, i)));
    try testing.expectEqual(@as(usize, 0), try engine.dbsize(main));
    try testing.expectEqual(@as(usize, n), try engine.dbsize("snap"));
    for (0..n) |i| try expectValue(&engine, "snap", keyFor(&kb, i), valueFor(&vb, i));
    try engine.checkIndex();
    // The snapshot's own deletes are in place once nothing is shared any more.
    const before = engine.index.stats;
    for (0..n) |i| try testing.expect(try engine.del("snap", keyFor(&kb, i)));
    try testing.expectEqual(@as(usize, n), engine.index.stats.in_place_deletes - before.in_place_deletes);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_delete_fallbacks - before.in_place_delete_fallbacks);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.liveBytes());
}

test "after the sharing branch is deleted, exclusivity returns and in-place DEL resumes" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..200) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    try engine.createBranch("snap", main);

    // While shared the first DELs are persistent.
    try testing.expect(try engine.del(main, "key:1"));
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_deletes);
    try testing.expect(engine.index.stats.in_place_delete_fallbacks > 0);

    try engine.deleteBranch("snap");
    // Now main owns everything again.
    const before = engine.index.stats;
    for (2..200) |i| try testing.expect(try engine.del(main, keyFor(&kb, i)));
    try testing.expectEqual(@as(usize, 198), engine.index.stats.in_place_deletes - before.in_place_deletes);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_delete_fallbacks - before.in_place_delete_fallbacks);
    try testing.expectEqual(@as(usize, 1), try engine.dbsize(main)); // key:0 was never deleted
    try expectValue(&engine, main, "key:0", "val:0");
    try engine.checkIndex();
}

test "a DEL on a fork regains exclusivity when the parent branch is dropped" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..100) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    try engine.createBranch("fork", main);
    try testing.expect(try engine.del("fork", "key:1")); // persistent
    try engine.deleteBranch(main);
    const before = engine.index.stats;
    try testing.expect(try engine.del("fork", "key:2"));
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_deletes - before.in_place_deletes);
    try expectAbsent(&engine, "fork", "key:1");
    try expectAbsent(&engine, "fork", "key:2");
    try expectValue(&engine, "fork", "key:3", "val:3");
    try engine.checkIndex();
}

test "entry shared with another version is released once and survives there" {
    var engine = try hexEngine(testing.allocator, &.{ .{ .frags = &.{0} }, .{ .frags = &.{1} } });
    defer engine.deinit();
    var kb: [24]u8 = undefined;
    var kb2: [24]u8 = undefined;
    const a = specKey(&kb, .{ .frags = &.{0} });
    const b = specKey(&kb2, .{ .frags = &.{1} });

    try engine.createBranch("other", main);
    // COW on `other`: its new root table holds a second reference to both entries,
    // and `main` is left as the sole holder of the old root table.
    try engine.set("other", a, "other-a");
    try testing.expectEqual(@as(u32, 1), rootOf(&engine, main).node.?.refs);

    const before = engine.index.stats;
    try testing.expect(try engine.del(main, b));
    const d = Delta.between(before, engine.index.stats);
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_deletes - before.in_place_deletes);
    // Old root table freed, one-slot table allocated; entry `b` is NOT freed: `other`
    // still holds it.
    try testing.expectEqual(@as(usize, 1), d.allocs);
    try testing.expectEqual(@as(usize, 1), d.frees);
    try testing.expectEqual(tableBytes(2), d.freed_bytes);
    try expectAbsent(&engine, main, b);
    try expectValue(&engine, "other", b, "v");
    try expectValue(&engine, "other", a, "other-a");
    try expectValue(&engine, main, a, "v");
    try engine.checkIndex();

    // Now `other` deletes it too: that is the last reference.
    try testing.expect(try engine.del("other", b));
    try engine.checkIndex();
    try testing.expectEqual(@as(usize, 1), try engine.dbsize(main));
    try expectValue(&engine, main, a, "v");
}

test "every entry is freed exactly once: allocations and frees balance after a full drain" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    const n = 2000;
    for (0..n) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));

    var ids: [n]usize = undefined;
    for (&ids, 0..) |*id, i| id.* = i;
    var prng = std.Random.DefaultPrng.init(7);
    prng.random().shuffle(usize, &ids);

    const before = engine.index.stats;
    for (ids, 0..) |id, step| {
        try testing.expect(try engine.del(main, keyFor(&kb, id)));
        if (step % 199 == 0) try engine.checkIndex();
    }
    const d = Delta.between(before, engine.index.stats);
    // At most one allocation per DEL, never a fallback, and the tree is back to nothing.
    try testing.expect(d.allocs <= n);
    try testing.expectEqual(@as(usize, n), engine.index.stats.in_place_deletes);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_delete_fallbacks);
    try testing.expectEqual(engine.index.stats.allocs, engine.index.stats.frees);
    try testing.expectEqual(engine.index.stats.alloc_bytes, engine.index.stats.freed_bytes);
    try testing.expect(rootOf(&engine, main).node == null);
    try engine.checkIndex();
}

test "canonical shape: deleting in place equals never having inserted the key" {
    const options: Index.Options = .{};
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    const n = 3000;
    for (0..n) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    for (0..n) |i| {
        if (i % 3 != 0) try testing.expect(try engine.del(main, keyFor(&kb, i)));
    }
    var direct = try Fixture.init(testing.allocator, options);
    defer direct.deinit();
    for (0..n) |i| {
        if (i % 3 == 0) try direct.put(keyFor(&kb, i), valueFor(&vb, i));
    }
    try expectSameShape(try engine.index.census(&.{rootOf(&engine, main)}), try direct.idx.census(&.{direct.root}));
    try engine.checkIndex();
}

// --- allocation failure ----------------------------------------------------------------

test "OOM on the one allocation of a shrinking DEL changes nothing" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var engine = try initEngine(failing.allocator(), .{ .hash_fn = hexHash });
    defer engine.deinit();
    var kb: [24]u8 = undefined;
    var kb2: [24]u8 = undefined;
    for ([_]u5{ 0, 1, 2 }) |f| try engine.set(main, specKey(&kb, .{ .frags = &.{f} }), "v");
    const victim = specKey(&kb, .{ .frags = &.{1} });
    const root_before = rootOf(&engine, main);
    const stats_before = engine.index.stats;

    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, engine.del(main, victim));

    const root_after = rootOf(&engine, main);
    try testing.expect(root_after.node == root_before.node);
    try testing.expectEqual(root_before.len, root_after.len);
    try testing.expectEqual(stats_before, engine.index.stats); // no counter moved either
    for ([_]u5{ 0, 1, 2 }) |f| try expectValue(&engine, main, specKey(&kb2, .{ .frags = &.{f} }), "v");
    failing.fail_index = std.math.maxInt(usize);
    try engine.checkIndex();

    // Once memory is back the same DEL succeeds.
    try testing.expect(try engine.del(main, victim));
    try expectAbsent(&engine, main, victim);
    try engine.checkIndex();
}

test "DELs that need no allocation succeed even when every allocation fails" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var engine = try initEngine(failing.allocator(), .{ .hash_fn = hexHash });
    defer engine.deinit();
    var kb: [24]u8 = undefined;
    // A chain that collapses through four levels into the root, then the last key
    // (the root empties), and misses: none of these allocates.
    const specs = [_]Spec{ .{ .frags = &.{ 0, 0, 0, 0, 0 } }, .{ .frags = &.{ 0, 0, 0, 0, 1 } } };
    for (specs) |s| try engine.set(main, specKey(&kb, s), "v");

    failing.fail_index = failing.alloc_index;
    try testing.expect(!try engine.del(main, "00000000000000ff#z"));
    for (specs) |s| try testing.expect(try engine.del(main, specKey(&kb, s)));
    try testing.expect(!try engine.del(main, "00000000000000ff#z"));
    try testing.expect(!failing.has_induced_failure);
    try testing.expectEqual(@as(usize, 0), try engine.dbsize(main));
    try testing.expectEqual(@as(usize, 0), engine.index.stats.liveBytes());
    failing.fail_index = std.math.maxInt(usize);
    try engine.checkIndex();
}

// The in-place primitive makes at most one allocation, so "OOM at every allocation
// point" is: for every key of every shape, with the next allocation failing, the call
// either removed the key with no allocation at all, or reported OutOfMemory and left
// root, contents, counters and references exactly as they were.
test "tryDeleteInPlace under allocation failure is atomic for every key of every shape" {
    var oom_seen: usize = 0;
    var ok_seen: usize = 0;
    for (cases) |case| {
        for (0..case.specs.len) |victim| {
            errdefer std.debug.print("case '{s}', victim {d}\n", .{ case.name, victim });
            var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
            var f = try Fixture.init(failing.allocator(), .{ .hash_fn = hexHash });
            defer f.deinit();
            try f.putSpecs(case.specs);
            var kb: [24]u8 = undefined;
            const key = specKey(&kb, case.specs[victim]);

            const root_before = f.root;
            const stats_before = f.idx.stats;
            failing.fail_index = failing.alloc_index;
            const result = f.idx.tryDeleteInPlace(&f.root, key);
            if (result) |r| {
                try testing.expectEqual(Index.DeleteInPlaceResult.removed, r);
                try testing.expect(!failing.has_induced_failure);
                try testing.expectEqual(stats_before.allocs, f.idx.stats.allocs);
                ok_seen += 1;
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                try testing.expect(f.root.node == root_before.node);
                try testing.expectEqual(root_before.len, f.root.len);
                try testing.expectEqual(stats_before, f.idx.stats);
                oom_seen += 1;
                // Everything is still there and consistent.
                failing.fail_index = std.math.maxInt(usize);
                var kb2: [24]u8 = undefined;
                for (case.specs) |s| try testing.expect(f.idx.get(f.root, specKey(&kb2, s)) != null);
                try f.idx.checkRefcounts(&.{f.root});
                // And the deletion works once memory is available.
                try testing.expectEqual(Index.DeleteInPlaceResult.removed, try f.idx.tryDeleteInPlace(&f.root, key));
            }
            failing.fail_index = std.math.maxInt(usize);
            try f.idx.checkRefcounts(&.{f.root});
        }
    }
    // Both outcomes occur across the shapes (shrinks need memory, collapses do not).
    try testing.expect(oom_seen > 0);
    try testing.expect(ok_seen > 0);
}

/// Replays `ops` with the allocator failing from `fail_index` on. Returns whether a
/// failure was induced (the sweep ends when a run completes without one).
fn sweepOnce(options: Index.Options, fail_index: usize) !bool {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
    var h = Harness.init(failing.allocator(), options) catch |err| {
        try testing.expectEqual(error.OutOfMemory, err);
        return true;
    };
    defer h.deinit();

    var prng = std.Random.DefaultPrng.init(99);
    const rng = prng.random();
    var ops: [160]Op = undefined;
    var n: usize = 0;
    for (0..20) |k| {
        ops[n] = .{ .set = .{ .b = 0, .k = k, .v = k } };
        n += 1;
    }
    ops[n] = .{ .fork = .{ .dst = 1, .src = 0 } };
    n += 1;
    ops[n] = .{ .fork = .{ .dst = 2, .src = 1 } };
    n += 1;
    for (0..50) |_| {
        const b = rng.uintLessThan(usize, 3);
        const k = rng.uintLessThan(usize, 24);
        ops[n] = if (rng.boolean()) .{ .set = .{ .b = b, .k = k, .v = rng.int(u16) } } else .{ .del = .{ .b = b, .k = k } };
        n += 1;
    }
    ops[n] = .{ .drop = 1 };
    n += 1;
    for (0..24) |k| {
        ops[n] = .{ .del = .{ .b = 0, .k = k } };
        n += 1;
    }
    for (0..24) |k| {
        ops[n] = .{ .del = .{ .b = 2, .k = k } };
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

// --- shutdown ----------------------------------------------------------------------------

test "shutdown with multiple roots after in-place and persistent deletes frees everything" {
    var engine = try Engine.init(testing.allocator);
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..300) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    try engine.createBranch("a", main);
    try engine.createBranch("b", "a");
    try engine.createBranch("empty", main);
    for (0..300) |i| _ = try engine.del("empty", keyFor(&kb, i));
    for (0..300) |i| {
        if (i % 2 == 0) _ = try engine.del("a", keyFor(&kb, i));
        if (i % 3 == 0) _ = try engine.del("b", keyFor(&kb, i));
        if (i % 5 == 0) _ = try engine.del(main, keyFor(&kb, i));
    }
    try engine.checkIndex();
    try testing.expect(engine.index.stats.in_place_deletes > 0);
    // deinit asserts that every root reference is given back and no byte is left.
    engine.deinit();
}

// --- randomized multi-branch model ------------------------------------------------------

const n_branches = 4;
const n_keys = 48;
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

fn runModel(options: Index.Options, seed: u64, steps: usize) !void {
    var h = try Harness.init(testing.allocator, options);
    defer h.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    for (0..steps) |step| {
        // First third fills, the rest mostly deletes (so tables shrink, collapse and
        // vanish at every depth), forks and drops keep regaining and losing exclusivity.
        const delete_heavy = step >= steps / 3;
        const roll = rng.uintLessThan(u8, 100);
        const set_limit: u8 = if (delete_heavy) 25 else 60;
        const del_limit: u8 = if (delete_heavy) 85 else 75;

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
    }
    try h.verify();
    try h.verifyShape();
    const s = h.engine.index.stats;
    try testing.expect(s.in_place_deletes > 0);
    try testing.expect(s.in_place_delete_fallbacks > 0);
}

test "randomized multi-branch model with in-place DEL (default hash)" {
    try runModel(.{}, 1, 3_000);
    try runModel(.{}, 2, 3_000);
    try runModel(.{}, 0xC0FFEE, 3_000);
}

test "randomized multi-branch model with in-place DEL (colliding hashes)" {
    // Colliding hashes make buckets and chains long; fewer steps (slow Debug allocator).
    try runModel(.{ .hash_fn = weakHash }, 3, 2_500);
    try runModel(.{ .hash_fn = tinyHash }, 4, 1_500);
    try runModel(.{ .hash_fn = collideAll }, 5, 1_200);
}

// --- the persistent Index.delete is unchanged ---------------------------------------------

test "Index.delete stays persistent even when the root is exclusively owned" {
    var f = try Fixture.init(testing.allocator, .{});
    defer f.deinit();
    var kb: [32]u8 = undefined;
    for (0..200) |i| try f.put(keyFor(&kb, i), "v");
    try testing.expectEqual(@as(u32, 1), f.root.node.?.refs); // exclusive

    const next = try f.idx.delete(f.root, "key:5");
    defer f.idx.release(next);
    // The borrowed input is still the old snapshot; the result is a new version.
    try testing.expect(f.idx.get(f.root, "key:5") != null);
    try testing.expectEqual(@as(usize, 200), f.idx.len(f.root));
    try testing.expect(f.idx.get(next, "key:5") == null);
    try testing.expectEqual(@as(usize, 199), f.idx.len(next));
    try testing.expect(!Index.sameVersion(f.root, next));
    try f.idx.checkRefcounts(&.{ f.root, next });
    // It never touches the in-place counters.
    try testing.expectEqual(@as(usize, 0), f.idx.stats.in_place_deletes);
    try testing.expectEqual(@as(usize, 0), f.idx.stats.in_place_delete_misses);
    try testing.expectEqual(@as(usize, 0), f.idx.stats.in_place_delete_fallbacks);
}

test "Index.delete of an absent key returns the same version with an extra reference" {
    var f = try Fixture.init(testing.allocator, .{});
    defer f.deinit();
    var kb: [32]u8 = undefined;
    for (0..50) |i| try f.put(keyFor(&kb, i), "v");
    const acquired = f.idx.stats.root_refs_acquired;
    const same = try f.idx.delete(f.root, "absent");
    try testing.expect(Index.sameVersion(f.root, same));
    try testing.expectEqual(f.root.len, same.len);
    try testing.expectEqual(acquired + 1, f.idx.stats.root_refs_acquired);
    try testing.expectEqual(@as(u32, 2), f.root.node.?.refs);
    f.idx.release(same);
    try f.idx.checkRefcounts(&.{f.root});

    // Empty root as well.
    var e = try Fixture.init(testing.allocator, .{});
    defer e.deinit();
    const e2 = try e.idx.delete(e.root, "x");
    try testing.expect(e2.node == null);
    e.idx.release(e2);
}

test "Index.delete under allocation failure still leaves the input untouched" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var f = try Fixture.init(failing.allocator(), .{ .hash_fn = weakHash });
    defer f.deinit();
    var kb: [32]u8 = undefined;
    for (0..300) |i| try f.put(keyFor(&kb, i), "v");
    const before = f.idx.stats;
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, f.idx.delete(f.root, "key:2"));
    try testing.expectEqual(before.liveBytes(), f.idx.stats.liveBytes());
    try testing.expectEqual(@as(usize, 300), f.idx.len(f.root));
    failing.fail_index = std.math.maxInt(usize);
    try f.idx.checkRefcounts(&.{f.root});
}

test "Index.delete and tryDeleteInPlace agree on every key of a larger random tree" {
    var a = try Fixture.init(testing.allocator, .{ .hash_fn = weakHash });
    defer a.deinit();
    var b = try Fixture.init(testing.allocator, .{ .hash_fn = weakHash });
    defer b.deinit();
    var kb: [32]u8 = undefined;
    const n = 1500;
    for (0..n) |i| {
        try a.put(keyFor(&kb, i), "v");
        try b.put(keyFor(&kb, i), "v");
    }
    var ids: [n]usize = undefined;
    for (&ids, 0..) |*id, i| id.* = i;
    var prng = std.Random.DefaultPrng.init(31);
    prng.random().shuffle(usize, &ids);
    for (ids, 0..) |id, step| {
        const key = keyFor(&kb, id);
        try testing.expectEqual(Index.DeleteInPlaceResult.removed, try a.idx.tryDeleteInPlace(&a.root, key));
        try b.delPersistent(key);
        if (step % 100 == 0) {
            try expectSameShape(try a.idx.census(&.{a.root}), try b.idx.census(&.{b.root}));
            try a.idx.checkRefcounts(&.{a.root});
        }
    }
    try testing.expect(a.root.node == null and b.root.node == null);
}
