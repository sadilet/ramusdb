//! Correctness of `Index.deleteConsuming`, the engine's DEL: exclusively owned tables of the walked
//! path are changed in place, and only the shared suffix (the first table another version also
//! holds, and everything below it) is path-copied; a shared root table is replaced by a copy of
//! the whole path.
//!
//! Covers: exact allocation and free accounting and which objects stay in place for every
//! structural case below a shared table (shrink, collapse of the suffix into an exclusive parent,
//! collapse climbing over 1..11 exclusive one-slot tables, a bucket that shrinks or collapses, a
//! miss) and for a shared root (including its last entry); that the other owner's version is
//! bit-for-bit untouched (`physicalDigest`); that a failed DEL changes nothing, at EVERY allocation
//! point of every case, counters included; exclusivity and memory being regained when the other
//! owner goes away; a differential run against the `tryDeleteInPlace` / `delete` + `release` logic
//! `Engine.del` used before, with several hash functions including forced collisions; and
//! engine-level branch lifecycles.
//!
//! Shapes are built exactly with `hexHash`: the first 16 hex digits of a key ARE its 64-bit hash,
//! so a test chooses which 5-bit fragment a key takes at every level.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Engine = @import("../engine/engine.zig");
const index = @import("../engine/index.zig");

const Index = index.Index;
const Root = index.Root;
const Result = Index.DeleteInPlaceResult;

const node_header = 8; // refs + bits, as in trie_index.zig
const slot_size = @sizeOf(usize);

fn tableBytes(n_slots: usize) usize {
    return node_header + n_slots * slot_size;
}

// --- hash functions (the same ones as suffix_set_test.zig) -------------------------------------

fn hexHash(seed: u64, key: []const u8) u64 {
    _ = seed;
    if (key.len < 16) return 0;
    return std.fmt.parseUnsigned(u64, key[0..16], 16) catch 0;
}

fn collideAll(seed: u64, key: []const u8) u64 {
    _ = seed;
    _ = key;
    return 0x1234_5678_9abc_def0;
}

fn weakHash(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0xFFF;
}

fn tinyHash(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0x7;
}

/// A key described by the hash fragment it takes at each level (level 0 first; levels not listed
/// are 0). `tag` tells apart keys with the same fragments, that is the same hash.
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

// --- the fixture: two owners of one version ------------------------------------------------------

/// `a` is the version under test, `b` a second owner of the same initial version (a fork) that
/// must never change.
const Twin = struct {
    idx: *Index,
    a: Root,
    b: Root,
    b_digest: u64,

    fn init(gpa: Allocator, base: []const Spec) !Twin {
        const idx = try Index.createWithOptions(gpa, .{ .hash_fn = hexHash });
        errdefer idx.deinit();
        var root = idx.emptyRoot();
        var kb: [24]u8 = undefined;
        for (base) |s| {
            _ = idx.setConsuming(&root, specKey(&kb, s), "v0") catch |err| {
                idx.release(root);
                return err;
            };
        }
        idx.retain(root);
        return .{ .idx = idx, .a = root, .b = root, .b_digest = Index.physicalDigest(root) };
    }

    fn deinit(t: *Twin) void {
        t.idx.release(t.a);
        t.idx.release(t.b);
        t.idx.deinit();
    }

    fn del(t: *Twin, s: Spec) !Result {
        var kb: [24]u8 = undefined;
        return t.idx.deleteConsuming(&t.a, specKey(&kb, s));
    }

    fn set(t: *Twin, s: Spec, value: []const u8) !void {
        var kb: [24]u8 = undefined;
        _ = try t.idx.setConsuming(&t.a, specKey(&kb, s), value);
    }

    fn has(t: *const Twin, root: Root, s: Spec) bool {
        var kb: [24]u8 = undefined;
        return t.idx.get(root, specKey(&kb, s)) != null;
    }

    /// The other owner is bit-for-bit what it was, and the books are exact.
    fn expectConsistent(t: *const Twin) !void {
        try testing.expectEqual(t.b_digest, Index.physicalDigest(t.b));
        try t.idx.checkRefcounts(&.{ t.a, t.b });
        try t.idx.checkStructure(t.a);
        try t.idx.checkStructure(t.b);
        try testing.expectEqual(@as(usize, 2), t.idx.stats.liveRootRefs());
    }
};

/// Root and per-branch reference bookkeeping must not move on a consuming DEL.
fn expectNoRootRefChange(before: Index.Stats, after: Index.Stats) !void {
    try testing.expectEqual(before.root_refs_acquired, after.root_refs_acquired);
    try testing.expectEqual(before.root_refs_released, after.root_refs_released);
}

// Trees used by most tests:
//   root  slot 1 -> table T1 { slot 0: entry A ({1,0}), slot 1: entry B ({1,1}) [, slot 2: entry D ({1,2})] }
//         slot 2 -> entry C ({2})
const spec_a: Spec = .{ .frags = &.{ 1, 0 } };
const spec_b: Spec = .{ .frags = &.{ 1, 1 } };
const spec_c: Spec = .{ .frags = &.{2} };
const spec_d: Spec = .{ .frags = &.{ 1, 2 } };
const base3 = [_]Spec{ spec_a, spec_b, spec_c };
const base4 = [_]Spec{ spec_a, spec_b, spec_c, spec_d };

/// Makes the writer's root table exclusive while T1 stays shared: replacing C's entry copies the
/// shared root table and nothing below it.
fn prime(t: *Twin) !void {
    try t.set(spec_c, "primed");
    try testing.expect(t.a.node.? != t.b.node.?);
}

// --- every structural case below a shared table ----------------------------------------------------

test "shrink below a shared child: the exclusive root stays in place, only the child is copied" {
    var t = try Twin.init(testing.allocator, &base4);
    defer t.deinit();
    try prime(&t);
    const root_ptr = t.a.node.?;
    const before = t.idx.stats;

    try testing.expectEqual(Result.removed, try t.del(spec_a));

    try testing.expect(t.a.node.? == root_ptr); // the exclusive prefix was changed in place
    const d = Delta.between(before, t.idx.stats);
    try testing.expectEqual(@as(usize, 1), d.allocs); // the copy of T1 with one slot less
    try testing.expectEqual(tableBytes(2), d.alloc_bytes);
    try testing.expectEqual(@as(usize, 0), d.frees); // the other owner still holds T1 and A
    try testing.expectEqual(@as(usize, 1), t.idx.stats.suffix_deletes - before.suffix_deletes);
    try testing.expectEqual(@as(usize, 1), t.idx.stats.in_place_delete_fallbacks - before.in_place_delete_fallbacks);
    try testing.expectEqual(before.in_place_deletes, t.idx.stats.in_place_deletes);
    try expectNoRootRefChange(before, t.idx.stats);
    try testing.expectEqual(@as(usize, 3), t.a.len);
    try testing.expect(!t.has(t.a, spec_a));
    try testing.expect(t.has(t.b, spec_a));
    try testing.expect(t.has(t.a, spec_b) and t.has(t.a, spec_d));
    try t.expectConsistent();

    // T1' is exclusive now: the next DEL in that subtree is entirely in place.
    const before2 = t.idx.stats;
    try testing.expectEqual(Result.removed, try t.del(spec_d));
    try testing.expectEqual(before2.in_place_delete_fallbacks, t.idx.stats.in_place_delete_fallbacks);
    try testing.expectEqual(@as(usize, 1), t.idx.stats.in_place_deletes - before2.in_place_deletes);
    try t.expectConsistent();
}

test "the shared suffix collapses into the exclusive parent: nothing is allocated or freed" {
    var t = try Twin.init(testing.allocator, &base3);
    defer t.deinit();
    try prime(&t);
    const root_ptr = t.a.node.?;
    const before = t.idx.stats;

    // T1 = {A, B} is shared; without A it is a lone entry, which canonical form moves into the root.
    try testing.expectEqual(Result.removed, try t.del(spec_a));

    try testing.expect(t.a.node.? == root_ptr);
    const d = Delta.between(before, t.idx.stats);
    try testing.expectEqual(@as(usize, 0), d.allocs);
    try testing.expectEqual(@as(usize, 0), d.frees);
    try testing.expectEqual(@as(usize, 1), t.idx.stats.suffix_deletes - before.suffix_deletes);
    try expectNoRootRefChange(before, t.idx.stats);
    try testing.expectEqual(@as(usize, 2), t.a.len);
    try testing.expect(t.has(t.a, spec_b) and !t.has(t.a, spec_a));
    try testing.expect(t.has(t.b, spec_a) and t.has(t.b, spec_b));
    try t.expectConsistent(); // B now has two holders: T1 (other owner) and the writer's root
}

/// Directed shape for a collapse that climbs over `d` exclusive one-slot tables:
///   root {0: T1, 5: X};  T_l (level l = 1..d) = {0: T_(l+1) (or S), 1: W_l};  S (level d+1) = {Y, Z}.
const Climb = struct {
    fy: [13]u5 = @splat(0),
    fz: [13]u5 = @splat(0),
    fw: [12][13]u5 = @splat(@splat(0)),
    d: usize,

    fn init(d: usize) Climb {
        var c: Climb = .{ .d = d };
        c.fz[d + 1] = 1;
        for (1..d + 1) |l| c.fw[l][l] = 1;
        return c;
    }
    fn x(_: *const Climb) Spec {
        return .{ .frags = &.{5} };
    }
    fn y(c: *const Climb) Spec {
        return .{ .frags = c.fy[0 .. c.d + 2] };
    }
    fn z(c: *const Climb) Spec {
        return .{ .frags = c.fz[0 .. c.d + 2] };
    }
    fn w(c: *const Climb, l: usize) Spec {
        return .{ .frags = c.fw[l][0 .. l + 1] };
    }

    /// Twin with the shape above, then on the writer: the root privatized (SET X), and W_1..W_d
    /// deleted, each turning the shared T_l into an exclusive ONE-slot copy whose child stays shared.
    fn twin(c: *const Climb, gpa: Allocator) !Twin {
        var specs: [16]Spec = undefined;
        specs[0] = c.x();
        specs[1] = c.y();
        specs[2] = c.z();
        for (1..c.d + 1) |l| specs[2 + l] = c.w(l);
        var t = try Twin.init(gpa, specs[0 .. c.d + 3]);
        errdefer t.deinit();
        try t.set(c.x(), "p");
        for (1..c.d + 1) |l| {
            const before = t.idx.stats;
            try testing.expectEqual(Result.removed, try t.del(c.w(l)));
            const dl = Delta.between(before, t.idx.stats);
            try testing.expectEqual(@as(usize, 1), dl.allocs); // T_l' with one slot
            try testing.expectEqual(tableBytes(1), dl.alloc_bytes);
            try testing.expectEqual(@as(usize, 0), dl.frees);
            try testing.expectEqual(@as(usize, 1), t.idx.stats.suffix_deletes - before.suffix_deletes);
        }
        return t;
    }
};

test "collapse climbing over 1..11 exclusive one-slot tables into the root" {
    for (1..12) |depth| {
        errdefer std.debug.print("climb depth {d}\n", .{depth});
        const c = Climb.init(depth);
        var t = try c.twin(testing.allocator);
        defer t.deinit();
        try t.expectConsistent();
        const root_ptr = t.a.node.?;
        const before = t.idx.stats;

        try testing.expectEqual(Result.removed, try t.del(c.y()));

        try testing.expect(t.a.node.? == root_ptr);
        const d = Delta.between(before, t.idx.stats);
        try testing.expectEqual(@as(usize, 0), d.allocs);
        try testing.expectEqual(depth, d.frees); // T_1'..T_d' vanished
        try testing.expectEqual(depth * tableBytes(1), d.freed_bytes);
        try testing.expectEqual(@as(usize, 1), t.idx.stats.suffix_deletes - before.suffix_deletes);
        try expectNoRootRefChange(before, t.idx.stats);
        try testing.expectEqual(@as(usize, 2), t.a.len);
        try testing.expect(t.has(t.a, c.z()) and t.has(t.a, c.x()) and !t.has(t.a, c.y()));
        try testing.expect(t.has(t.b, c.y()) and t.has(t.b, c.w(depth)));
        try t.expectConsistent();

        // canonical: exactly the shape of {X, Z} built from scratch
        var fresh = try Twin.init(testing.allocator, &.{ c.x(), c.z() });
        defer fresh.deinit();
        try fresh.set(c.x(), "p");
        try testing.expectEqual(Index.shapeDigest(fresh.a), Index.shapeDigest(t.a));
    }
}

test "collapse below a shared child stops at the first ancestor that keeps the entry" {
    // root {1: T1}; T1 (level 1) = {0: T2, 1: B}; T2 (level 2) = {0: A, 1: E}: deleting A leaves E,
    // which moves into T1 (two slots, exclusive after a write below it) and stays there.
    const sa: Spec = .{ .frags = &.{ 1, 0, 0 } };
    const se: Spec = .{ .frags = &.{ 1, 0, 1 } };
    var t = try Twin.init(testing.allocator, &.{ sa, se, spec_b, spec_c });
    defer t.deinit();
    try prime(&t);
    try t.set(spec_b, "w"); // copies T1 (shared): now root and T1' are exclusive, T2 is shared
    const root_ptr = t.a.node.?;
    const before = t.idx.stats;

    try testing.expectEqual(Result.removed, try t.del(sa));

    try testing.expect(t.a.node.? == root_ptr);
    const d = Delta.between(before, t.idx.stats);
    try testing.expectEqual(@as(usize, 0), d.allocs);
    try testing.expectEqual(@as(usize, 0), d.frees);
    try testing.expectEqual(@as(usize, 1), t.idx.stats.suffix_deletes - before.suffix_deletes);
    try testing.expect(t.has(t.a, se) and !t.has(t.a, sa) and t.has(t.b, sa));
    try t.expectConsistent();
}

/// Thirteen identical fragments: keys with them have one hash and end up in a bucket below twelve
/// one-slot tables.
const deep: []const u5 = &.{ 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3 };
const spec_x1: Spec = .{ .frags = deep, .tag = 'a' };
const spec_x2: Spec = .{ .frags = deep, .tag = 'b' };
const spec_x3: Spec = .{ .frags = deep, .tag = 'c' };
const spec_y: Spec = .{ .frags = &.{ 3, 4 } };
const spec_z: Spec = .{ .frags = &.{9} };

fn bucketTwin(gpa: Allocator, three: bool) !Twin {
    // root: slot 3 -> T1 { slot 3 -> one-slot tables (levels 2..12) -> bucket, slot 4 -> Y }, slot 9 -> Z
    if (three) return Twin.init(gpa, &.{ spec_x1, spec_x2, spec_x3, spec_y, spec_z });
    return Twin.init(gpa, &.{ spec_x1, spec_x2, spec_y, spec_z });
}

fn primeBucket(t: *Twin) !void {
    try t.set(spec_z, "primed");
}

test "bucket of three below a shared child: T1, the chain and the bucket are copied, the root is not" {
    for ([_]Spec{ spec_x1, spec_x2, spec_x3 }) |victim| {
        var t = try bucketTwin(testing.allocator, true);
        defer t.deinit();
        try primeBucket(&t);
        const root_ptr = t.a.node.?;
        const before = t.idx.stats;

        try testing.expectEqual(Result.removed, try t.del(victim));

        try testing.expect(t.a.node.? == root_ptr);
        const d = Delta.between(before, t.idx.stats);
        // T1 (2 slots), eleven one-slot tables (levels 2..12), the bucket (2 entries)
        try testing.expectEqual(@as(usize, 13), d.allocs);
        try testing.expectEqual(tableBytes(2) + 11 * tableBytes(1) + tableBytes(2), d.alloc_bytes);
        try testing.expectEqual(@as(usize, 0), d.frees);
        try testing.expect(!t.has(t.a, victim) and t.has(t.b, victim));
        try testing.expectEqual(@as(usize, 4), t.a.len);
        try t.expectConsistent();
    }
}

test "bucket of two below a shared child: the chain collapses inside the suffix, T1 keeps the entry" {
    for ([_][2]Spec{ .{ spec_x1, spec_x2 }, .{ spec_x2, spec_x1 } }) |pair| {
        var t = try bucketTwin(testing.allocator, false);
        defer t.deinit();
        try primeBucket(&t);
        const root_ptr = t.a.node.?;
        const before = t.idx.stats;

        try testing.expectEqual(Result.removed, try t.del(pair[0]));

        try testing.expect(t.a.node.? == root_ptr);
        const d = Delta.between(before, t.idx.stats);
        try testing.expectEqual(@as(usize, 1), d.allocs); // only T1': {3: survivor, 4: Y}
        try testing.expectEqual(tableBytes(2), d.alloc_bytes);
        try testing.expectEqual(@as(usize, 0), d.frees);
        try testing.expect(!t.has(t.a, pair[0]) and t.has(t.a, pair[1]) and t.has(t.b, pair[0]));
        try t.expectConsistent();
    }
}

test "a miss below a shared table changes and allocates nothing" {
    var t = try Twin.init(testing.allocator, &base3);
    defer t.deinit();
    try prime(&t);
    const digest = Index.physicalDigest(t.a);
    for ([_]Spec{
        .{ .frags = &.{ 1, 5 } }, // free slot in the shared T1
        .{ .frags = &.{ 1, 0, 3 } }, // T1's slot holds another entry
        .{ .frags = &.{ 1, 0 }, .tag = 'q' }, // same hash as A, other key
    }) |miss| {
        const before = t.idx.stats;
        try testing.expectEqual(Result.absent, try t.del(miss));
        const d = Delta.between(before, t.idx.stats);
        try testing.expectEqual(@as(usize, 0), d.allocs);
        try testing.expectEqual(@as(usize, 0), d.frees);
        try testing.expectEqual(@as(usize, 1), t.idx.stats.in_place_delete_fallbacks - before.in_place_delete_fallbacks);
        try testing.expectEqual(before.suffix_deletes, t.idx.stats.suffix_deletes);
        try testing.expectEqual(before.in_place_delete_misses, t.idx.stats.in_place_delete_misses);
        try expectNoRootRefChange(before, t.idx.stats);
        try testing.expectEqual(digest, Index.physicalDigest(t.a));
        try testing.expectEqual(@as(usize, 3), t.a.len);
    }
    try t.expectConsistent();
}

test "shared root: the whole path is copied, the root handle is replaced, no root reference changes" {
    var t = try Twin.init(testing.allocator, &base4);
    defer t.deinit();
    const old_root = t.a.node.?;
    const before = t.idx.stats;

    try testing.expectEqual(Result.removed, try t.del(spec_a));

    try testing.expect(t.a.node.? != old_root);
    try testing.expect(t.b.node.? == old_root);
    const d = Delta.between(before, t.idx.stats);
    try testing.expectEqual(@as(usize, 2), d.allocs); // new root table (2 slots), copy of T1 (2 slots)
    try testing.expectEqual(tableBytes(2) + tableBytes(2), d.alloc_bytes);
    try testing.expectEqual(@as(usize, 0), d.frees);
    try testing.expectEqual(before.suffix_deletes, t.idx.stats.suffix_deletes);
    try testing.expectEqual(@as(usize, 1), t.idx.stats.in_place_delete_fallbacks - before.in_place_delete_fallbacks);
    try expectNoRootRefChange(before, t.idx.stats);
    try t.expectConsistent();

    // a miss on a shared root: same version, nothing allocated
    var u = try Twin.init(testing.allocator, &base3);
    defer u.deinit();
    const before_miss = u.idx.stats;
    try testing.expectEqual(Result.absent, try u.del(.{ .frags = &.{7} }));
    try testing.expect(Index.sameVersion(u.a, u.b));
    try testing.expectEqual(before_miss.allocs, u.idx.stats.allocs);
    try expectNoRootRefChange(before_miss, u.idx.stats);
    try u.expectConsistent();
}

test "shared root holding a single key: the writer's version becomes empty, the other keeps it" {
    var t = try Twin.init(testing.allocator, &.{spec_c});
    defer t.deinit();
    const before = t.idx.stats;
    try testing.expectEqual(Result.removed, try t.del(spec_c));
    try testing.expect(t.a.node == null);
    try testing.expectEqual(@as(usize, 0), t.a.len);
    try testing.expectEqual(before.allocs, t.idx.stats.allocs);
    try testing.expectEqual(before.frees, t.idx.stats.frees);
    try testing.expect(t.has(t.b, spec_c));
    try t.expectConsistent();
    // and on the now empty version
    try testing.expectEqual(Result.absent, try t.del(spec_c));
}

test "an exclusive path is removed entirely in place, as with tryDeleteInPlace" {
    var f = try Twin.init(testing.allocator, &base4);
    defer f.deinit();
    f.idx.release(f.b); // the writer is the only owner now
    f.b = f.idx.emptyRoot();
    f.b_digest = Index.physicalDigest(f.b);
    const before = f.idx.stats;
    try testing.expectEqual(Result.removed, try f.del(spec_a));
    try testing.expectEqual(Result.removed, try f.del(spec_b));
    try testing.expectEqual(Result.absent, try f.del(spec_b));
    try testing.expectEqual(before.in_place_delete_fallbacks, f.idx.stats.in_place_delete_fallbacks);
    try testing.expectEqual(before.suffix_deletes, f.idx.stats.suffix_deletes);
    try testing.expectEqual(@as(usize, 2), f.idx.stats.in_place_deletes - before.in_place_deletes);
    try testing.expectEqual(@as(usize, 1), f.idx.stats.in_place_delete_misses - before.in_place_delete_misses);
    try f.expectConsistent();
}

// --- ownership regained, memory reclaimed ------------------------------------------------------------

test "when the other owner goes away the writer is exclusive again and memory equals a fresh build" {
    var t = try Twin.init(testing.allocator, &base4);
    defer t.deinit();
    try prime(&t);
    try testing.expectEqual(Result.removed, try t.del(spec_a));
    try testing.expectEqual(Result.removed, try t.del(spec_b)); // T1' exclusive now: in place

    t.idx.release(t.b); // the fork is discarded
    t.b = t.idx.emptyRoot();
    t.b_digest = Index.physicalDigest(t.b);
    try t.expectConsistent();

    // Everything only the other owner held is freed: the live bytes are what the same contents cost
    // when built from scratch.
    var fresh = try Twin.init(testing.allocator, &.{ spec_c, spec_d });
    defer fresh.deinit();
    try fresh.set(spec_c, "primed");
    fresh.idx.release(fresh.b);
    fresh.b = fresh.idx.emptyRoot();
    try testing.expectEqual(Index.shapeDigest(fresh.a), Index.shapeDigest(t.a));
    try testing.expectEqual(fresh.idx.stats.liveBytes(), t.idx.stats.liveBytes());
    try testing.expectEqual(fresh.idx.stats.liveAllocs(), t.idx.stats.liveAllocs());

    const before = t.idx.stats;
    try testing.expectEqual(Result.removed, try t.del(spec_d));
    try testing.expectEqual(before.in_place_delete_fallbacks, t.idx.stats.in_place_delete_fallbacks);
}

// --- a failed DEL changes nothing ---------------------------------------------------------------------

const Case = enum {
    shrink_below_shared,
    collapse_into_parent,
    climb_3,
    bucket3_below_shared,
    bucket2_below_shared,
    miss_below_shared,
    shared_root,
    shared_root_last_entry,
};

const climb3 = Climb.init(3);

fn caseTwin(gpa: Allocator, c: Case) !Twin {
    var t = switch (c) {
        .shrink_below_shared, .shared_root => try Twin.init(gpa, &base4),
        .collapse_into_parent, .miss_below_shared => try Twin.init(gpa, &base3),
        .climb_3 => return climb3.twin(gpa),
        .bucket3_below_shared => try bucketTwin(gpa, true),
        .bucket2_below_shared => try bucketTwin(gpa, false),
        .shared_root_last_entry => try Twin.init(gpa, &.{spec_c}),
    };
    errdefer t.deinit();
    switch (c) {
        .shrink_below_shared, .collapse_into_parent, .miss_below_shared => try prime(&t),
        .bucket3_below_shared, .bucket2_below_shared => try primeBucket(&t),
        .climb_3, .shared_root, .shared_root_last_entry => {},
    }
    return t;
}

fn caseDel(c: Case, t: *Twin) !Result {
    return switch (c) {
        .shrink_below_shared, .collapse_into_parent, .shared_root => t.del(spec_a),
        .climb_3 => t.del(climb3.y()),
        .bucket3_below_shared, .bucket2_below_shared => t.del(spec_x1),
        .miss_below_shared => t.del(.{ .frags = &.{ 1, 5 } }),
        .shared_root_last_entry => t.del(spec_c),
    };
}

test "a DEL that runs out of memory changes nothing, at every allocation point of every case" {
    var deepest: usize = 0;
    for (std.enums.values(Case)) |c| {
        var point: usize = 0;
        while (true) : (point += 1) {
            errdefer std.debug.print("case {s}, failing allocation {d}\n", .{ @tagName(c), point });
            var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
            var t = try caseTwin(failing.allocator(), c);
            defer t.deinit();

            const a_digest = Index.physicalDigest(t.a);
            const a_node = t.a.node;
            const a_len = t.a.len;
            const stats = t.idx.stats;
            failing.fail_index = failing.alloc_index + point;
            if (caseDel(c, &t)) |r| {
                try testing.expect(!failing.has_induced_failure);
                try testing.expectEqual(c != .miss_below_shared, r == .removed);
                failing.fail_index = std.math.maxInt(usize);
                deepest = @max(deepest, point);
                try t.expectConsistent();
                break;
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                try testing.expect(failing.has_induced_failure);
                failing.fail_index = std.math.maxInt(usize);
                // contents, ownership state and every counter exactly as before the call
                try testing.expectEqual(a_digest, Index.physicalDigest(t.a));
                try testing.expect(a_node == t.a.node);
                try testing.expectEqual(a_len, t.a.len);
                const now = t.idx.stats;
                try testing.expectEqual(stats.liveBytes(), now.liveBytes());
                try testing.expectEqual(stats.liveAllocs(), now.liveAllocs());
                try testing.expectEqual(stats.liveRootRefs(), now.liveRootRefs());
                try expectNoRootRefChange(stats, now);
                try testing.expectEqual(stats.in_place_deletes, now.in_place_deletes);
                try testing.expectEqual(stats.in_place_delete_misses, now.in_place_delete_misses);
                try testing.expectEqual(stats.in_place_delete_fallbacks, now.in_place_delete_fallbacks);
                try testing.expectEqual(stats.suffix_deletes, now.suffix_deletes);
                try t.expectConsistent();
                // and the same DEL works once memory is available again
                try testing.expectEqual(Result.removed, try caseDel(c, &t));
                try t.expectConsistent();
            }
        }
    }
    // The deepest case, a bucket of three below a shared child, makes 13 allocations and every one
    // of them was failed in turn.
    try testing.expectEqual(@as(usize, 13), deepest);
}

// --- differential: deleteConsuming against the logic it replaced ----------------------------------------

const max_roots = 6;

/// What `Engine.del` did before Phase 6.4b: in place when exclusive, else persistent `delete` and
/// `release` of the old root.
fn oldDel(idx: *Index, root: *Root, key: []const u8) !bool {
    switch (try idx.tryDeleteInPlace(root, key)) {
        .removed => return true,
        .absent => return false,
        .ineligible => {},
    }
    const next = try idx.delete(root.*, key);
    const existed = next.len != root.len;
    idx.release(root.*);
    root.* = next;
    return existed;
}

/// Runs the same random script on two indexes: `a` deletes with `deleteConsuming`, `b` with the old
/// engine logic; both write with `setConsuming`. Every DEL must agree on its result; every
/// `check_every` steps all roots must have the same shape and length, pass `checkStructure`, and both
/// indexes must pass the exact reference-count audit. With `witness`, every DEL on `a` is checked
/// not to change any other version physically. Returns the number of suffix deletes.
fn differential(options: Index.Options, seed: u64, ops: usize, pool: usize, check_every: usize, witness: bool) !usize {
    const gpa = testing.allocator;
    const a = try Index.createWithOptions(gpa, options);
    const b = try Index.createWithOptions(gpa, options);
    var ra: [max_roots]Root = undefined;
    var rb: [max_roots]Root = undefined;
    ra[0] = a.emptyRoot();
    rb[0] = b.emptyRoot();
    var n: usize = 1;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var kbuf: [24]u8 = undefined;
    var vbuf: [24]u8 = undefined;
    var digests: [max_roots]u64 = undefined;

    for (0..ops) |step| {
        errdefer std.debug.print("seed {d}, step {d}\n", .{ seed, step });
        const r = rng.uintLessThan(u8, 100);
        const bi = rng.uintLessThan(usize, n);
        if (r < 45) {
            const key = std.fmt.bufPrint(&kbuf, "key:{d}", .{rng.uintLessThan(usize, pool)}) catch unreachable;
            const value = std.fmt.bufPrint(&vbuf, "v{d}", .{step}) catch unreachable;
            _ = try a.setConsuming(&ra[bi], key, value);
            _ = try b.setConsuming(&rb[bi], key, value);
        } else if (r < 85) {
            // one DEL in eight is of a key that was never written
            const id = rng.uintLessThan(usize, pool) + if (rng.uintLessThan(u8, 8) == 0) pool else 0;
            const key = std.fmt.bufPrint(&kbuf, "key:{d}", .{id}) catch unreachable;
            if (witness) for (0..n) |i| {
                digests[i] = Index.physicalDigest(ra[i]);
            };
            const got = (try a.deleteConsuming(&ra[bi], key)) == .removed;
            try testing.expectEqual(try oldDel(b, &rb[bi], key), got);
            if (witness) for (0..n) |i| {
                if (i != bi and ra[i].node != ra[bi].node) try testing.expectEqual(digests[i], Index.physicalDigest(ra[i]));
            };
        } else if (r < 94 and n < max_roots) {
            a.retain(ra[bi]);
            b.retain(rb[bi]);
            ra[n] = ra[bi];
            rb[n] = rb[bi];
            n += 1;
        } else if (r >= 94 and n > 1) {
            a.release(ra[bi]);
            b.release(rb[bi]);
            n -= 1;
            ra[bi] = ra[n];
            rb[bi] = rb[n];
        }
        if (step % check_every == 0 or step + 1 == ops) {
            for (0..n) |i| {
                try testing.expectEqual(rb[i].len, ra[i].len);
                try testing.expectEqual(Index.shapeDigest(rb[i]), Index.shapeDigest(ra[i]));
                try a.checkStructure(ra[i]);
            }
            try a.checkRefcounts(ra[0..n]);
            try b.checkRefcounts(rb[0..n]);
            try testing.expectEqual(n, a.stats.liveRootRefs());
            try testing.expectEqual(b.stats.liveBytes(), a.stats.liveBytes());
        }
    }
    const suffix = a.stats.suffix_deletes;
    for (0..n) |i| {
        a.release(ra[i]);
        b.release(rb[i]);
    }
    try testing.expectEqual(@as(usize, 0), a.stats.liveBytes());
    try testing.expectEqual(@as(usize, 0), b.stats.liveBytes());
    a.deinit();
    b.deinit();
    return suffix;
}

test "differential against the old DEL: default hash, small and large key pools" {
    try testing.expect(try differential(.{}, 1, 3000, 120, 25, true) > 50);
    try testing.expect(try differential(.{}, 2, 10_000, 4000, 100, false) > 50);
}

test "differential against the old DEL: 12-bit hash (deep chains)" {
    try testing.expect(try differential(.{ .hash_fn = weakHash }, 3, 3000, 600, 25, true) > 50);
}

test "differential against the old DEL: forced collision buckets" {
    try testing.expect(try differential(.{ .hash_fn = tinyHash }, 4, 3000, 200, 25, true) > 50);
    // every key has one hash: a single path of tables ending in one bucket; an exclusive table
    // never sits above a shared one there, so no suffix delete is expected (cf. L88b)
    _ = try differential(.{ .hash_fn = collideAll }, 5, 1500, 40, 25, true);
}

// --- the engine ---------------------------------------------------------------------------------------------

fn keyFor(buf: *[32]u8, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, "key:{d}", .{i}) catch unreachable;
}

fn rootOf(engine: *Engine, name: []const u8) Root {
    return engine.branches.get(name).?.root;
}

test "Engine.del on a fork: after the first DEL the root table is never replaced again" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    for (0..2000) |i| try engine.set("main", keyFor(&kb, i), "v");
    try engine.createBranch("dev", "main");
    const main_digest = Index.physicalDigest(rootOf(&engine, "main"));

    try testing.expect(try engine.del("dev", "key:1")); // the root table is shared: copied, replaced
    const root_after_first = rootOf(&engine, "dev").node.?;
    const before = engine.index.stats;
    for (1..600) |i| {
        try testing.expect(try engine.del("dev", keyFor(&kb, i * 3)));
        try testing.expect(!try engine.del("dev", keyFor(&kb, 10_000 + i))); // a miss
        try testing.expect(rootOf(&engine, "dev").node.? == root_after_first);
    }
    const st = engine.index.stats;
    try testing.expect(st.suffix_deletes - before.suffix_deletes > 100);
    try testing.expectEqual(@as(usize, 2), st.liveRootRefs());
    try testing.expectEqual(main_digest, Index.physicalDigest(rootOf(&engine, "main")));
    try testing.expectEqual(@as(usize, 2000), try engine.dbsize("main"));
    try testing.expectEqual(@as(usize, 2000 - 600), try engine.dbsize("dev"));
    try testing.expect((try engine.get("main", "key:9")) != null);
    try testing.expect((try engine.get("dev", "key:9")) == null);
    try engine.checkIndex();
}

test "Engine.del across a branch lifecycle: shared roots, divergence, heavy mutation, drops" {
    const n = 1500;
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..n) |i| try engine.set("main", keyFor(&kb, i), "m");
    const main_digest = Index.physicalDigest(rootOf(&engine, "main"));

    // a: a fork that deletes a third of the keys (shared root, then shared suffixes)
    try engine.createBranch("a", "main");
    for (0..n) |i| if (i % 3 == 0) try testing.expect(try engine.del("a", keyFor(&kb, i)));
    // b shares a's root: its first DEL replaces its root, a and main are untouched
    try engine.createBranch("b", "a");
    const a_digest = Index.physicalDigest(rootOf(&engine, "a"));
    try testing.expect(try engine.del("b", "key:1"));
    try testing.expect(!try engine.del("b", "key:0")); // deleted on a before the fork
    try testing.expectEqual(a_digest, Index.physicalDigest(rootOf(&engine, "a")));
    // heavy mutation on b, then deletes on it and on a
    for (0..n) |i| if (i % 2 == 0) try engine.set("b", keyFor(&kb, i), std.fmt.bufPrint(&vb, "b{d}", .{i}) catch unreachable);
    const b_digest = Index.physicalDigest(rootOf(&engine, "b"));
    for (0..n) |i| if (i % 5 == 1) {
        _ = try engine.del("a", keyFor(&kb, i));
    };
    try testing.expectEqual(b_digest, Index.physicalDigest(rootOf(&engine, "b")));
    for (0..n) |i| if (i % 7 == 2) {
        _ = try engine.del("b", keyFor(&kb, i));
    };
    try engine.checkIndex();

    // contents against a model
    for (0..n) |i| {
        const in_a = i % 3 != 0 and i % 5 != 1;
        const in_b = i != 1 and i % 7 != 2 and (i % 2 == 0 or i % 3 != 0);
        try testing.expectEqual(in_a, (try engine.get("a", keyFor(&kb, i))) != null);
        try testing.expectEqual(in_b, (try engine.get("b", keyFor(&kb, i))) != null);
    }
    // repeated deletes are misses
    try testing.expect(!try engine.del("a", "key:0"));
    try testing.expect(!try engine.del("b", "key:1"));

    // drop a; b drains completely; a new fork of main drains completely too
    try engine.deleteBranch("a");
    for (0..n) |i| _ = try engine.del("b", keyFor(&kb, i));
    try testing.expectEqual(@as(usize, 0), try engine.dbsize("b"));
    try engine.createBranch("c", "main");
    for (0..n) |i| try testing.expect(try engine.del("c", keyFor(&kb, i)));
    try testing.expectEqual(@as(usize, 0), try engine.dbsize("c"));
    try engine.checkIndex();
    try testing.expectEqual(main_digest, Index.physicalDigest(rootOf(&engine, "main")));
    try testing.expectEqual(@as(usize, n), try engine.dbsize("main"));
    try testing.expect(engine.index.stats.suffix_deletes > 0);

    // dropping the drained branches leaves exactly main
    try engine.deleteBranch("b");
    try engine.deleteBranch("c");
    try engine.checkIndex();
}
