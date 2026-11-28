//! Correctness of `Index.setConsuming`, the engine's SET: exclusively owned tables of the walked
//! path are changed in place, and only the shared suffix (the first table another version also
//! holds, and everything below it) is path-copied.
//!
//! Covers: exact allocation accounting and which objects stay in place for every structural case
//! below a shared table (update, free slot, split, split down to a bucket, bucket append, update in
//! a bucket) and for a shared root; that the other owner's version is bit-for-bit untouched
//! (`physicalDigest`); that a failed write changes nothing, at EVERY allocation point of every
//! case; exclusivity and memory being regained when the other owner goes away; a differential run
//! against the persistent `set` + `release` that `Engine.set` used before, with several hash
//! functions including forced collisions; and the engine-level behaviour.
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
const Result = Index.SetInPlaceResult;

const node_header = 8; // refs + bits, as in trie_index.zig
const slot_size = @sizeOf(usize);
const entry_header = 12; // refs + key_len + value_len

fn tableBytes(n_slots: usize) usize {
    return node_header + n_slots * slot_size;
}

fn entryBytes(key: []const u8, value: []const u8) usize {
    return entry_header + key.len + value.len;
}

// --- hash functions (the same ones as inplace_insert_test.zig) ---------------------------------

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

// --- the fixture: two owners of one version ------------------------------------------------------

/// `a` is the version under test, `b` is a second owner of the same initial version (a fork) that
/// must never change.
const Twin = struct {
    idx: *Index,
    a: Root,
    b: Root,
    b_digest: u64,

    fn init(gpa: Allocator, options: Index.Options, base: []const Spec) !Twin {
        const idx = try Index.createWithOptions(gpa, options);
        errdefer idx.deinit();
        var root = idx.emptyRoot();
        var kb: [24]u8 = undefined;
        for (base) |s| {
            const next = idx.set(root, specKey(&kb, s), "v0") catch |err| {
                idx.release(root);
                return err;
            };
            idx.release(root);
            root = next;
        }
        idx.retain(root);
        return .{ .idx = idx, .a = root, .b = root, .b_digest = Index.physicalDigest(root) };
    }

    fn deinit(t: *Twin) void {
        t.idx.release(t.a);
        t.idx.release(t.b);
        t.idx.deinit();
    }

    fn write(t: *Twin, s: Spec, value: []const u8) !Result {
        var kb: [24]u8 = undefined;
        return t.idx.setConsuming(&t.a, specKey(&kb, s), value);
    }

    fn valueIn(t: *const Twin, root: Root, s: Spec) ?[]const u8 {
        var kb: [24]u8 = undefined;
        return t.idx.get(root, specKey(&kb, s));
    }

    /// The other owner is bit-for-bit what it was, and the books are exact.
    fn expectConsistent(t: *const Twin) !void {
        try testing.expectEqual(t.b_digest, Index.physicalDigest(t.b));
        try t.idx.checkRefcounts(&.{ t.a, t.b });
        try t.idx.checkStructure(t.a);
        try t.idx.checkStructure(t.b);
    }
};

// Tree used by most tests:
//   root  slot 1 -> table T1 { slot 0: entry A ({1,0}), slot 1: entry B ({1,1}) }
//         slot 2 -> entry C ({2})
const spec_a: Spec = .{ .frags = &.{ 1, 0 } };
const spec_b: Spec = .{ .frags = &.{ 1, 1 } };
const spec_c: Spec = .{ .frags = &.{2} };
const base3 = [_]Spec{ spec_a, spec_b, spec_c };

/// Makes the writer's root table exclusive while T1 is still shared: the first write replaces the
/// root slot of C, which copies the (shared) root table and nothing below it.
fn prime(t: *Twin) !void {
    const old_root = t.a.node.?;
    const before = t.idx.stats;
    try testing.expectEqual(Result.updated, try t.write(spec_c, "primed"));
    try testing.expect(t.a.node.? != old_root); // a shared root table cannot be changed in place
    const d = Delta.between(before, t.idx.stats);
    var kb: [24]u8 = undefined;
    try testing.expectEqual(@as(usize, 2), d.allocs); // the entry and the new two-slot root table
    try testing.expectEqual(entryBytes(specKey(&kb, spec_c), "primed") + tableBytes(2), d.alloc_bytes);
    try testing.expectEqual(@as(usize, 0), d.frees);
    try testing.expectEqual(before.suffix_writes, t.idx.stats.suffix_writes); // the root was the shared table
    try testing.expectEqual(before.root_refs_acquired, t.idx.stats.root_refs_acquired);
    try testing.expectEqual(before.root_refs_released, t.idx.stats.root_refs_released);
}

// --- every structural case below a shared table ----------------------------------------------------

test "update below a shared child: the exclusive root stays in place, only the child is copied" {
    var t = try Twin.init(testing.allocator, .{ .hash_fn = hexHash }, &base3);
    defer t.deinit();
    try prime(&t);
    const root_ptr = t.a.node.?;
    const before = t.idx.stats;

    try testing.expectEqual(Result.updated, try t.write(spec_a, "v2"));

    var kb: [24]u8 = undefined;
    try testing.expect(t.a.node.? == root_ptr); // the exclusive prefix was changed in place
    const d = Delta.between(before, t.idx.stats);
    try testing.expectEqual(@as(usize, 2), d.allocs); // the entry and the copy of T1
    try testing.expectEqual(entryBytes(specKey(&kb, spec_a), "v2") + tableBytes(2), d.alloc_bytes);
    try testing.expectEqual(@as(usize, 0), d.frees); // the other owner still holds the old T1
    try testing.expectEqual(@as(usize, 1), t.idx.stats.suffix_writes - before.suffix_writes);
    try testing.expectEqual(@as(usize, 1), t.idx.stats.in_place_fallbacks - before.in_place_fallbacks);
    try testing.expectEqual(@as(usize, 3), t.a.len);
    try testing.expectEqualStrings("v2", t.valueIn(t.a, spec_a).?);
    try testing.expectEqualStrings("v0", t.valueIn(t.b, spec_a).?);
    try testing.expectEqualStrings("primed", t.valueIn(t.a, spec_c).?);
    try testing.expectEqualStrings("v0", t.valueIn(t.b, spec_c).?);
    try t.expectConsistent();

    // T1' is exclusive now: the next write to the same subtree is entirely in place.
    const before2 = t.idx.stats;
    try testing.expectEqual(Result.updated, try t.write(spec_b, "v3"));
    try testing.expect(t.a.node.? == root_ptr);
    try testing.expectEqual(before2.in_place_fallbacks, t.idx.stats.in_place_fallbacks);
    try testing.expectEqual(@as(usize, 1), t.idx.stats.in_place_updates - before2.in_place_updates);
    try testing.expectEqual(@as(usize, 1), Delta.between(before2, t.idx.stats).allocs);
    try t.expectConsistent();
}

test "new key into a free slot of a shared child: the copy has one more slot" {
    var t = try Twin.init(testing.allocator, .{ .hash_fn = hexHash }, &base3);
    defer t.deinit();
    try prime(&t);
    const root_ptr = t.a.node.?;
    const before = t.idx.stats;
    const spec_d: Spec = .{ .frags = &.{ 1, 5 } };

    try testing.expectEqual(Result.inserted, try t.write(spec_d, "new"));

    var kb: [24]u8 = undefined;
    try testing.expect(t.a.node.? == root_ptr);
    const d = Delta.between(before, t.idx.stats);
    try testing.expectEqual(@as(usize, 2), d.allocs);
    try testing.expectEqual(entryBytes(specKey(&kb, spec_d), "new") + tableBytes(3), d.alloc_bytes);
    try testing.expectEqual(@as(usize, 0), d.frees);
    try testing.expectEqual(@as(usize, 1), t.idx.stats.suffix_writes - before.suffix_writes);
    try testing.expectEqual(@as(usize, 4), t.a.len);
    try testing.expectEqual(@as(usize, 3), t.b.len);
    try testing.expect(t.valueIn(t.b, spec_d) == null);
    try testing.expectEqualStrings("new", t.valueIn(t.a, spec_d).?);
    try t.expectConsistent();
}

test "split below a shared child: the copy keeps its size and the pair table is new" {
    var t = try Twin.init(testing.allocator, .{ .hash_fn = hexHash }, &base3);
    defer t.deinit();
    try prime(&t);
    const root_ptr = t.a.node.?;
    const before = t.idx.stats;
    // takes slot 0 of T1 like A does, and differs from it at level 2
    const spec_e: Spec = .{ .frags = &.{ 1, 0, 7 } };

    try testing.expectEqual(Result.inserted, try t.write(spec_e, "new"));

    var kb: [24]u8 = undefined;
    try testing.expect(t.a.node.? == root_ptr);
    const d = Delta.between(before, t.idx.stats);
    try testing.expectEqual(@as(usize, 3), d.allocs); // entry, copy of T1, pair table
    try testing.expectEqual(entryBytes(specKey(&kb, spec_e), "new") + tableBytes(2) + tableBytes(2), d.alloc_bytes);
    try testing.expectEqual(@as(usize, 0), d.frees);
    try testing.expectEqualStrings("v0", t.valueIn(t.a, spec_a).?);
    try testing.expectEqualStrings("new", t.valueIn(t.a, spec_e).?);
    try testing.expect(t.valueIn(t.b, spec_e) == null);
    try t.expectConsistent();
}

/// Thirteen identical fragments: a key with them has one hash, so keys that differ only in their
/// tag end up in a bucket below twelve one-slot tables.
const deep: []const u5 = &.{ 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3 };
const spec_x1: Spec = .{ .frags = deep, .tag = 'a' };
const spec_x2: Spec = .{ .frags = deep, .tag = 'b' };
const spec_x3: Spec = .{ .frags = deep, .tag = 'c' };
const spec_y: Spec = .{ .frags = &.{ 3, 4 } };
const spec_z: Spec = .{ .frags = &.{9} };

fn bucketTwin(gpa: Allocator) !Twin {
    // root: slot 3 -> T1 { slot 3 -> chain of one-slot tables (levels 2..12) -> bucket{X1,X2}, slot 4 -> Y }, slot 9 -> Z
    return Twin.init(gpa, .{ .hash_fn = hexHash }, &.{ spec_x1, spec_x2, spec_y, spec_z });
}

fn primeBucket(t: *Twin) !void {
    try testing.expectEqual(Result.updated, try t.write(spec_z, "primed"));
}

test "bucket append below a shared child: the chain and the bucket are copied, the root is not" {
    var t = try bucketTwin(testing.allocator);
    defer t.deinit();
    try primeBucket(&t);
    const root_ptr = t.a.node.?;
    const before = t.idx.stats;

    try testing.expectEqual(Result.inserted, try t.write(spec_x3, "new"));

    var kb: [24]u8 = undefined;
    try testing.expect(t.a.node.? == root_ptr);
    const d = Delta.between(before, t.idx.stats);
    // the entry, T1 (2 slots), eleven one-slot tables (levels 2..12), the bucket (3 entries)
    try testing.expectEqual(@as(usize, 14), d.allocs);
    try testing.expectEqual(entryBytes(specKey(&kb, spec_x3), "new") + tableBytes(2) + 11 * tableBytes(1) + tableBytes(3), d.alloc_bytes);
    try testing.expectEqual(@as(usize, 0), d.frees);
    try testing.expectEqual(@as(usize, 1), t.idx.stats.suffix_writes - before.suffix_writes);
    try testing.expectEqualStrings("new", t.valueIn(t.a, spec_x3).?);
    try testing.expect(t.valueIn(t.b, spec_x3) == null);
    try testing.expectEqualStrings("v0", t.valueIn(t.a, spec_x1).?);
    try t.expectConsistent();
}

test "update of a key inside a shared bucket, whichever position it has" {
    for ([_]Spec{ spec_x1, spec_x2 }) |victim| {
        var t = try bucketTwin(testing.allocator);
        defer t.deinit();
        try primeBucket(&t);
        const root_ptr = t.a.node.?;
        const before = t.idx.stats;

        try testing.expectEqual(Result.updated, try t.write(victim, "upd"));

        try testing.expect(t.a.node.? == root_ptr);
        const d = Delta.between(before, t.idx.stats);
        try testing.expectEqual(@as(usize, 14), d.allocs); // entry, T1', 11 one-slot tables, bucket of 2
        try testing.expectEqual(@as(usize, 0), d.frees);
        try testing.expectEqualStrings("upd", t.valueIn(t.a, victim).?);
        try testing.expectEqualStrings("v0", t.valueIn(t.b, victim).?);
        try testing.expectEqual(@as(usize, 4), t.a.len);
        try t.expectConsistent();
    }
}

test "shared root: the whole path is copied, the root handle is replaced, no root reference changes" {
    var t = try Twin.init(testing.allocator, .{ .hash_fn = hexHash }, &base3);
    defer t.deinit();
    const old_root = t.a.node.?;
    const before = t.idx.stats;

    try testing.expectEqual(Result.updated, try t.write(spec_a, "v2"));

    var kb: [24]u8 = undefined;
    try testing.expect(t.a.node.? != old_root);
    const d = Delta.between(before, t.idx.stats);
    try testing.expectEqual(@as(usize, 3), d.allocs); // entry, new root table (2 slots), copy of T1 (2 slots)
    try testing.expectEqual(entryBytes(specKey(&kb, spec_a), "v2") + tableBytes(2) + tableBytes(2), d.alloc_bytes);
    try testing.expectEqual(@as(usize, 0), d.frees);
    try testing.expectEqual(@as(usize, 0), t.idx.stats.suffix_writes - before.suffix_writes);
    try testing.expectEqual(@as(usize, 1), t.idx.stats.in_place_fallbacks - before.in_place_fallbacks);
    // the branch keeps its one reference: nothing acquired, nothing released
    try testing.expectEqual(before.root_refs_acquired, t.idx.stats.root_refs_acquired);
    try testing.expectEqual(before.root_refs_released, t.idx.stats.root_refs_released);
    try testing.expectEqual(@as(usize, 2), t.idx.stats.liveRootRefs());
    try t.expectConsistent();
    try testing.expect(t.b.node.? == old_root);
}

test "an exclusive path is written entirely in place, as with trySetInPlace" {
    var f = try Twin.init(testing.allocator, .{ .hash_fn = hexHash }, &base3);
    defer f.deinit();
    f.idx.release(f.b); // the writer is the only owner now
    f.b = f.idx.emptyRoot();
    f.b_digest = Index.physicalDigest(f.b);
    const before = f.idx.stats;
    try testing.expectEqual(Result.updated, try f.write(spec_a, "v2"));
    try testing.expectEqual(Result.inserted, try f.write(.{ .frags = &.{ 1, 5 } }, "new"));
    try testing.expectEqual(before.in_place_fallbacks, f.idx.stats.in_place_fallbacks);
    try testing.expectEqual(before.suffix_writes, f.idx.stats.suffix_writes);
    try testing.expectEqual(@as(usize, 1), f.idx.stats.in_place_updates - before.in_place_updates);
    try testing.expectEqual(@as(usize, 1), f.idx.stats.in_place_inserts - before.in_place_inserts);
    try f.expectConsistent();
}

test "into an empty version: the new one-slot table becomes the root" {
    var idx = try Index.create(testing.allocator);
    var root = idx.emptyRoot();
    defer {
        idx.release(root);
        idx.deinit();
    }
    try testing.expectEqual(Result.inserted, try idx.setConsuming(&root, "k", "v"));
    try testing.expectEqual(@as(usize, 1), root.len);
    try testing.expectEqualStrings("v", idx.get(root, "k").?);
    try testing.expectEqual(Result.updated, try idx.setConsuming(&root, "k", "w"));
    try testing.expectEqual(@as(usize, 1), root.len);
    try idx.checkRefcounts(&.{root});
}

// --- ownership regained, memory reclaimed ------------------------------------------------------------

test "when the other owner goes away the writer is exclusive again and memory equals a fresh build" {
    var t = try Twin.init(testing.allocator, .{ .hash_fn = hexHash }, &base3);
    defer t.deinit();
    try prime(&t);
    try testing.expectEqual(Result.updated, try t.write(spec_a, "v2"));
    try testing.expectEqual(Result.inserted, try t.write(.{ .frags = &.{ 1, 5 } }, "new"));
    try testing.expectEqual(Result.inserted, try t.write(.{ .frags = &.{ 1, 0, 7 } }, "deep"));

    t.idx.release(t.b); // the fork is discarded
    t.b = t.idx.emptyRoot();
    t.b_digest = Index.physicalDigest(t.b);
    try t.expectConsistent();

    // Everything the other owner alone held is freed: the live bytes are what the same contents
    // cost when built from scratch.
    const fresh = try Index.createWithOptions(testing.allocator, .{ .hash_fn = hexHash });
    var fresh_root = fresh.emptyRoot();
    defer {
        fresh.release(fresh_root);
        fresh.deinit();
    }
    var kb: [24]u8 = undefined;
    for ([_]struct { Spec, []const u8 }{
        .{ spec_a, "v2" },
        .{ spec_b, "v0" },
        .{ spec_c, "primed" },
        .{ .{ .frags = &.{ 1, 5 } }, "new" },
        .{ .{ .frags = &.{ 1, 0, 7 } }, "deep" },
    }) |kv| {
        const next = try fresh.set(fresh_root, specKey(&kb, kv[0]), kv[1]);
        fresh.release(fresh_root);
        fresh_root = next;
    }
    try testing.expectEqual(Index.shapeDigest(fresh_root), Index.shapeDigest(t.a));
    try testing.expectEqual(fresh.stats.liveBytes(), t.idx.stats.liveBytes());
    try testing.expectEqual(fresh.stats.liveAllocs(), t.idx.stats.liveAllocs());

    // and the next writes are entirely in place
    const before = t.idx.stats;
    try testing.expectEqual(Result.updated, try t.write(spec_b, "again"));
    try testing.expectEqual(Result.updated, try t.write(spec_a, "again"));
    try testing.expectEqual(before.in_place_fallbacks, t.idx.stats.in_place_fallbacks);
}

// --- a failed write changes nothing ---------------------------------------------------------------------

const Case = enum { update_below_shared, free_slot_below_shared, split_below_shared, bucket_append_below_shared, bucket_update_below_shared, shared_root };

fn caseTwin(gpa: Allocator, c: Case) !Twin {
    return switch (c) {
        .bucket_append_below_shared, .bucket_update_below_shared => bucketTwin(gpa),
        else => Twin.init(gpa, .{ .hash_fn = hexHash }, &base3),
    };
}

fn caseWrite(c: Case, t: *Twin) !Result {
    return switch (c) {
        .update_below_shared => t.write(spec_a, "x"),
        .free_slot_below_shared => t.write(.{ .frags = &.{ 1, 5 } }, "x"),
        .split_below_shared => t.write(.{ .frags = &.{ 1, 0, 7 } }, "x"),
        .bucket_append_below_shared => t.write(spec_x3, "x"),
        .bucket_update_below_shared => t.write(spec_x2, "x"),
        .shared_root => t.write(spec_a, "x"),
    };
}

fn casePrime(c: Case, t: *Twin) !void {
    switch (c) {
        .update_below_shared, .free_slot_below_shared, .split_below_shared => try prime(t),
        .bucket_append_below_shared, .bucket_update_below_shared => try primeBucket(t),
        .shared_root => {},
    }
}

test "a write that runs out of memory changes nothing, at every allocation point of every case" {
    var deepest: usize = 0;
    for (std.enums.values(Case)) |c| {
        var point: usize = 0;
        while (true) : (point += 1) {
            errdefer std.debug.print("case {s}, failing allocation {d}\n", .{ @tagName(c), point });
            var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
            var t = try caseTwin(failing.allocator(), c);
            defer t.deinit();
            try casePrime(c, &t);

            const a_digest = Index.physicalDigest(t.a);
            const a_node = t.a.node;
            const a_len = t.a.len;
            const stats = t.idx.stats;
            failing.fail_index = failing.alloc_index + point;
            if (caseWrite(c, &t)) |r| {
                try testing.expect(!failing.has_induced_failure);
                try testing.expect(r == .updated or r == .inserted);
                failing.fail_index = std.math.maxInt(usize);
                deepest = @max(deepest, point);
                try t.expectConsistent();
                break;
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                try testing.expect(failing.has_induced_failure);
                failing.fail_index = std.math.maxInt(usize);
                // contents and ownership state exactly as before the call
                try testing.expectEqual(a_digest, Index.physicalDigest(t.a));
                try testing.expect(a_node == t.a.node);
                try testing.expectEqual(a_len, t.a.len);
                try testing.expectEqual(stats.liveBytes(), t.idx.stats.liveBytes());
                try testing.expectEqual(stats.liveAllocs(), t.idx.stats.liveAllocs());
                try testing.expectEqual(stats.liveRootRefs(), t.idx.stats.liveRootRefs());
                try testing.expectEqual(stats.root_refs_acquired, t.idx.stats.root_refs_acquired);
                try testing.expectEqual(stats.root_refs_released, t.idx.stats.root_refs_released);
                try testing.expectEqual(stats.suffix_writes, t.idx.stats.suffix_writes);
                try testing.expectEqual(stats.in_place_updates, t.idx.stats.in_place_updates);
                try testing.expectEqual(stats.in_place_inserts, t.idx.stats.in_place_inserts);
                try t.expectConsistent();
                // and the same write works once memory is available again
                const r = try caseWrite(c, &t);
                try testing.expect(r == .updated or r == .inserted);
                try t.expectConsistent();
            }
        }
    }
    // The deepest case, a bucket append below a shared child, makes 14 allocations and every one of
    // them was failed in turn.
    try testing.expectEqual(@as(usize, 14), deepest);
}

// --- differential: setConsuming against the persistent set + release it replaced ----------------------------

const max_roots = 6;

fn deleteOp(idx: *Index, root: *Root, key: []const u8) !void {
    switch (try idx.tryDeleteInPlace(root, key)) {
        .removed, .absent => return,
        .ineligible => {},
    }
    const next = try idx.delete(root.*, key);
    idx.release(root.*);
    root.* = next;
}

/// Runs the same random script on two indexes: `a` writes with `setConsuming`, `b` with the old
/// engine logic (persistent `set`, `release` of the old root). Returns the number of writes that
/// took the shared-suffix path. Every `check_every` steps all roots must have the same shape and
/// length, pass `checkStructure`, and both indexes must pass the exact reference-count audit.
fn differential(options: Index.Options, seed: u64, ops: usize, pool: usize, check_every: usize) !usize {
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

    for (0..ops) |step| {
        const r = rng.uintLessThan(u8, 100);
        const bi = rng.uintLessThan(usize, n);
        if (r < 62) {
            const key = std.fmt.bufPrint(&kbuf, "key:{d}", .{rng.uintLessThan(usize, pool)}) catch unreachable;
            const value = std.fmt.bufPrint(&vbuf, "v{d}", .{step}) catch unreachable;
            const existed = b.get(rb[bi], key) != null;
            const got = try a.setConsuming(&ra[bi], key, value);
            try testing.expectEqual(if (existed) Result.updated else Result.inserted, got);
            const next = try b.set(rb[bi], key, value);
            b.release(rb[bi]);
            rb[bi] = next;
        } else if (r < 76) {
            const key = std.fmt.bufPrint(&kbuf, "key:{d}", .{rng.uintLessThan(usize, pool)}) catch unreachable;
            try deleteOp(a, &ra[bi], key);
            try deleteOp(b, &rb[bi], key);
        } else if (r < 90 and n < max_roots) {
            a.retain(ra[bi]);
            b.retain(rb[bi]);
            ra[n] = ra[bi];
            rb[n] = rb[bi];
            n += 1;
        } else if (r < 96 and n > 1) {
            a.release(ra[bi]);
            b.release(rb[bi]);
            n -= 1;
            ra[bi] = ra[n];
            rb[bi] = rb[n];
        }
        if (step % check_every == 0 or step + 1 == ops) {
            errdefer std.debug.print("seed {d}, step {d}\n", .{ seed, step });
            for (0..n) |i| {
                try testing.expectEqual(rb[i].len, ra[i].len);
                try testing.expectEqual(Index.shapeDigest(rb[i]), Index.shapeDigest(ra[i]));
                try a.checkStructure(ra[i]);
            }
            try a.checkRefcounts(ra[0..n]);
            try b.checkRefcounts(rb[0..n]);
            try testing.expectEqual(n, a.stats.liveRootRefs());
        }
    }
    const suffix = a.stats.suffix_writes;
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

test "differential against persistent set + release: default hash, small and large key pools" {
    try testing.expect(try differential(.{}, 1, 2500, 120, 25) > 50);
    try testing.expect(try differential(.{}, 2, 3000, 4000, 40) > 50);
}

test "differential against persistent set + release: 12-bit hash (deep chains)" {
    try testing.expect(try differential(.{ .hash_fn = weakHash }, 3, 2500, 600, 25) > 50);
}

test "differential against persistent set + release: forced collision buckets" {
    try testing.expect(try differential(.{ .hash_fn = tinyHash }, 4, 2500, 200, 25) > 50);
    // every key has one hash: a single path of tables ending in one bucket
    _ = try differential(.{ .hash_fn = collideAll }, 5, 1500, 40, 25);
}

// --- the engine ---------------------------------------------------------------------------------------------

test "Engine.set on a fork: after the first write the root table is never replaced again" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var kb: [32]u8 = undefined;
    for (0..2000) |i| try engine.set("main", std.fmt.bufPrint(&kb, "key:{d}", .{i}) catch unreachable, "v");
    try engine.createBranch("dev", "main");
    const main_digest = Index.physicalDigest(engine.branches.get("main").?.root);

    try engine.set("dev", "key:7", "first"); // the root table is shared: copied, replaced
    const root_after_first = engine.branches.get("dev").?.root.node.?;
    const before = engine.index.stats;
    for (0..500) |i| {
        try engine.set("dev", std.fmt.bufPrint(&kb, "key:{d}", .{i * 3}) catch unreachable, "w");
        try testing.expect(engine.branches.get("dev").?.root.node.? == root_after_first);
    }
    const st = engine.index.stats;
    try testing.expect(st.suffix_writes - before.suffix_writes > 100);
    // one root reference per branch, throughout
    try testing.expectEqual(@as(usize, 2), st.liveRootRefs());
    try testing.expectEqual(main_digest, Index.physicalDigest(engine.branches.get("main").?.root));
    try testing.expectEqualStrings("v", (try engine.get("main", "key:9")).?);
    try testing.expectEqualStrings("w", (try engine.get("dev", "key:9")).?);
    try engine.checkIndex();
}
