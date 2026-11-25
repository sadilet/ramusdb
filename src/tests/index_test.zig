//! Tests of the index on its own (no engine): contents, persistence, reference
//! counting, hash collisions, canonical shape and allocation failure.
//!
//! Every test follows the ownership protocol: each root it obtains is released
//! exactly once. `Index.deinit` asserts that nothing is left, and the testing
//! allocator would report any leak, so a missing `release` fails the test.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const index = @import("../engine/index.zig");

const Index = index.Index;
const Root = index.Root;

// --- helpers ---------------------------------------------------------------------

fn expectValue(idx: *const Index, root: Root, key: []const u8, expected: []const u8) !void {
    const got = idx.get(root, key) orelse return error.KeyMissing;
    try testing.expectEqualStrings(expected, got);
}

/// Replaces `root.*` by the version with `key` set, releasing the superseded version.
fn put(idx: *Index, root: *Root, key: []const u8, value: []const u8) !void {
    const next = try idx.set(root.*, key, value);
    idx.release(root.*);
    root.* = next;
}

/// Replaces `root.*` by the version without `key`, releasing the superseded version.
fn remove(idx: *Index, root: *Root, key: []const u8) !void {
    const next = try idx.delete(root.*, key);
    idx.release(root.*);
    root.* = next;
}

fn keyFor(buf: []u8, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, "key:{d}", .{i}) catch unreachable;
}

// Hash functions that force deep structures and collisions. The real one is 64 bits
// wide, so reaching the collision bucket with it would need a ~2^32 keys.

/// Every key has the same hash: all entries end up in one bucket.
fn collideAll(seed: u64, key: []const u8) u64 {
    _ = seed;
    _ = key;
    return 0x1234_5678_9abc_def0;
}

/// Only 12 bits of hash: keys share long prefixes (deep single-child chains) and many
/// pairs collide completely.
fn weakHash(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0xFFF;
}

/// Only 3 bits of hash: practically everything collides.
fn tinyHash(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0x7;
}

/// 10 bits of hash: two keys often share the slot at level 0 and part ways at level 1,
/// which is the "split a pair" path that neither of the other weak hashes reaches.
fn pairHash(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0x3FF;
}

// --- basics ------------------------------------------------------------------------

test "set followed by get" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    var root = idx.emptyRoot();
    defer idx.release(root);
    try put(idx, &root, "name", "ramus");
    try expectValue(idx, root, "name", "ramus");
    try testing.expectEqual(@as(usize, 1), idx.len(root));
}

test "get missing key" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    var root = idx.emptyRoot();
    defer idx.release(root);
    try testing.expect(idx.get(root, "nope") == null);
    try put(idx, &root, "a", "1");
    try testing.expect(idx.get(root, "b") == null);
}

test "overwrite existing key" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    var r1 = idx.emptyRoot();
    defer idx.release(r1);
    try put(idx, &r1, "k", "old");
    const r2 = try idx.set(r1, "k", "new");
    defer idx.release(r2);
    try expectValue(idx, r2, "k", "new");
    try testing.expectEqual(@as(usize, 1), idx.len(r2));
    // The previous version is untouched.
    try expectValue(idx, r1, "k", "old");
}

test "delete existing and missing keys" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    var r2 = idx.emptyRoot();
    defer idx.release(r2);
    try put(idx, &r2, "a", "1");
    try put(idx, &r2, "b", "2");

    const r3 = try idx.delete(r2, "a");
    defer idx.release(r3);
    try testing.expect(idx.get(r3, "a") == null);
    try expectValue(idx, r3, "b", "2");
    try testing.expectEqual(@as(usize, 1), idx.len(r3));
    // Older versions still see the deleted key.
    try expectValue(idx, r2, "a", "1");

    // Deleting a missing key yields the very same version, with an extra reference.
    const r4 = try idx.delete(r3, "missing");
    defer idx.release(r4);
    try testing.expect(Index.sameVersion(r3, r4));
    try testing.expectEqual(@as(usize, 1), idx.len(r4));
    try expectValue(idx, r4, "b", "2");

    // Deleting from the empty index is a no-op too.
    const empty = idx.emptyRoot();
    defer idx.release(empty);
    const e = try idx.delete(empty, "x");
    defer idx.release(e);
    try testing.expectEqual(@as(usize, 0), idx.len(e));
}

test "delete the last key leaves a usable empty root and frees everything" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    var root = idx.emptyRoot();
    defer idx.release(root);
    try put(idx, &root, "only", "v");
    try testing.expect(idx.stats.liveBytes() > 0);
    try remove(idx, &root, "only");
    try testing.expectEqual(@as(usize, 0), idx.len(root));
    try testing.expect(idx.get(root, "only") == null);
    // The empty version owns no memory at all.
    try testing.expectEqual(@as(usize, 0), idx.stats.liveBytes());
    try put(idx, &root, "again", "w");
    try expectValue(idx, root, "again", "w");
}

test "keys and values are binary safe; empty key and value work" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    var root = idx.emptyRoot();
    defer idx.release(root);
    const k1 = "a\x00b";
    const k2 = "a\x00c";
    try put(idx, &root, k1, "one");
    try put(idx, &root, k2, "");
    try put(idx, &root, "", "empty-key");
    try expectValue(idx, root, k1, "one");
    try expectValue(idx, root, k2, "");
    try expectValue(idx, root, "", "empty-key");
    try testing.expect(idx.get(root, "a") == null);
    try testing.expectEqual(@as(usize, 3), idx.len(root));
}

test "copied inputs: caller buffers may change after set" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    var key_buf = "mutable".*;
    var val_buf = "before".*;
    var root = idx.emptyRoot();
    defer idx.release(root);
    try put(idx, &root, &key_buf, &val_buf);
    @memset(&key_buf, 'x');
    @memset(&val_buf, 'y');
    try expectValue(idx, root, "mutable", "before");
}

test "many keys: all retrievable, deletes only affect the new version" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    const n = 5000;
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;

    var full = idx.emptyRoot();
    defer idx.release(full);
    for (0..n) |i| {
        const v = std.fmt.bufPrint(&vb, "val:{d}", .{i}) catch unreachable;
        try put(idx, &full, keyFor(&kb, i), v);
    }
    try testing.expectEqual(@as(usize, n), idx.len(full));

    idx.retain(full);
    var halved = full;
    defer idx.release(halved);
    for (0..n) |i| {
        if (i % 2 == 0) try remove(idx, &halved, keyFor(&kb, i));
    }
    try testing.expectEqual(@as(usize, n / 2), idx.len(halved));

    for (0..n) |i| {
        const v = std.fmt.bufPrint(&vb, "val:{d}", .{i}) catch unreachable;
        try expectValue(idx, full, keyFor(&kb, i), v);
        if (i % 2 == 0) {
            try testing.expect(idx.get(halved, keyFor(&kb, i)) == null);
        } else {
            try expectValue(idx, halved, keyFor(&kb, i), v);
        }
    }
    try idx.checkRefcounts(&.{ full, halved });
}

test "values of any length, including large ones" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    const big = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31);

    var root = idx.emptyRoot();
    defer idx.release(root);
    try put(idx, &root, "big", big);
    try put(idx, &root, "small", "s");
    try testing.expectEqualSlices(u8, big, idx.get(root, "big").?);
    try put(idx, &root, "big", "now small");
    try expectValue(idx, root, "big", "now small");
    // The megabyte went back to the allocator when its version was released.
    try testing.expect(idx.stats.liveBytes() < 1024);
}

// --- structural sharing and reclamation ------------------------------------------------

test "structural sharing: one write on a large index allocates only a path" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    const n = 10_000;
    var kb: [32]u8 = undefined;
    var base = idx.emptyRoot();
    defer idx.release(base);
    for (0..n) |i| try put(idx, &base, keyFor(&kb, i), "v");

    const before = idx.stats;
    const forked = try idx.set(base, "key:4242", "changed");
    defer idx.release(forked);
    const allocs = idx.stats.allocs - before.allocs;
    const bytes = idx.stats.alloc_bytes - before.alloc_bytes;

    // Isolation: only the fork sees the change; sizes are unchanged.
    try expectValue(idx, base, "key:4242", "v");
    try expectValue(idx, forked, "key:4242", "changed");
    try testing.expectEqual(@as(usize, n), idx.len(base));
    try testing.expectEqual(@as(usize, n), idx.len(forked));

    // Sharing: copying the whole trie would need thousands of tables. With path
    // copying a single update touches O(log32 n) tables plus one entry. These bounds
    // are deliberately loose (measured: about 4 allocations, about 1 KiB).
    try testing.expect(allocs <= 16);
    try testing.expect(bytes <= 4096);
    // And it is a tiny fraction of the index's live size.
    try testing.expect(bytes * 100 < before.liveBytes());
    // The fork holds only that path on top of the base.
    try testing.expectEqual(bytes, idx.stats.liveBytes() - before.liveBytes());
}

test "releasing a version frees exactly what no other version shares" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    var kb: [32]u8 = undefined;
    var base = idx.emptyRoot();
    for (0..2000) |i| try put(idx, &base, keyFor(&kb, i), "value");

    const fork = try idx.set(base, "key:7", "changed");
    defer idx.release(fork);
    try idx.checkRefcounts(&.{ base, fork });

    // Dropping the base frees the base's private path and the one replaced entry,
    // and nothing else: the fork alone must account for every byte left.
    const with_both = idx.stats.liveBytes();
    idx.release(base);
    try testing.expect(idx.stats.liveBytes() < with_both);
    try idx.checkRefcounts(&.{fork});
    try expectValue(idx, fork, "key:7", "changed");
    try expectValue(idx, fork, "key:1999", "value");
    try testing.expectEqual(@as(usize, 2000), idx.len(fork));
}

test "retain adds an owner; the version lives until every owner released it" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    var root = idx.emptyRoot();
    try put(idx, &root, "k", "v");
    idx.retain(root);
    idx.retain(root);
    const bytes = idx.stats.liveBytes();
    idx.release(root);
    idx.release(root);
    try testing.expectEqual(bytes, idx.stats.liveBytes());
    try expectValue(idx, root, "k", "v");
    idx.release(root);
    try testing.expectEqual(@as(usize, 0), idx.stats.liveBytes());
}

test "overwriting returns the old value's memory immediately" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    var kb: [32]u8 = undefined;
    var root = idx.emptyRoot();
    defer idx.release(root);
    for (0..1000) |i| try put(idx, &root, keyFor(&kb, i), "0123456789abcdef");
    const live = idx.stats.liveBytes();

    // Ten rounds of overwriting every key with a same-sized value: the live size must
    // not move, however many bytes were allocated along the way.
    const allocated_before = idx.stats.alloc_bytes;
    for (0..10) |_| {
        for (0..1000) |i| try put(idx, &root, keyFor(&kb, i), "fedcba9876543210");
    }
    try testing.expectEqual(live, idx.stats.liveBytes());
    try testing.expect(idx.stats.alloc_bytes - allocated_before > 10 * live / 2);
    try idx.checkRefcounts(&.{root});
}

// --- canonical shape ---------------------------------------------------------------

/// Builds "all keys then delete the even ones" and "only the odd keys" and compares
/// their shapes. A canonical structure depends on the key set, not on the history.
fn expectCanonical(options: Index.Options, n: usize) !void {
    const idx = try Index.createWithOptions(testing.allocator, options);
    defer idx.deinit();
    var kb: [32]u8 = undefined;

    var churned = idx.emptyRoot();
    defer idx.release(churned);
    for (0..n) |i| try put(idx, &churned, keyFor(&kb, i), "v");
    for (0..n) |i| {
        if (i % 2 == 0) try remove(idx, &churned, keyFor(&kb, i));
    }

    var direct = idx.emptyRoot();
    defer idx.release(direct);
    for (0..n) |i| {
        if (i % 2 == 1) try put(idx, &direct, keyFor(&kb, i), "v");
    }

    const a = try idx.census(&.{churned});
    const b = try idx.census(&.{direct});
    try testing.expectEqual(b.entries, a.entries);
    try testing.expectEqual(b.tables, a.tables);
    try testing.expectEqual(b.rows, a.rows);
    try testing.expectEqual(b.liveBytes(), a.liveBytes());
    try idx.checkRefcounts(&.{ churned, direct });
}

test "shape is canonical: deleting keys gives the same shape as never inserting them" {
    try expectCanonical(.{}, 3000);
    try expectCanonical(.{ .hash_fn = weakHash }, 3000);
    try expectCanonical(.{ .hash_fn = pairHash }, 1000);
    try expectCanonical(.{ .hash_fn = tinyHash }, 200);
    try expectCanonical(.{ .hash_fn = collideAll }, 100);
}

// --- hash collisions ---------------------------------------------------------------

test "keys with identical hashes are all stored and found" {
    const idx = try Index.createWithOptions(testing.allocator, .{ .hash_fn = collideAll });
    defer idx.deinit();

    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    var root = idx.emptyRoot();
    defer idx.release(root);
    const n = 150;
    for (0..n) |i| {
        const v = std.fmt.bufPrint(&vb, "v{d}", .{i}) catch unreachable;
        try put(idx, &root, keyFor(&kb, i), v);
    }
    try testing.expectEqual(@as(usize, n), idx.len(root));
    for (0..n) |i| {
        const v = std.fmt.bufPrint(&vb, "v{d}", .{i}) catch unreachable;
        try expectValue(idx, root, keyFor(&kb, i), v);
    }
    try testing.expect(idx.get(root, "never-inserted") == null);

    // Overwrite in the middle of the bucket, then delete down to one key and to none.
    try put(idx, &root, "key:77", "overwritten");
    try expectValue(idx, root, "key:77", "overwritten");
    try testing.expectEqual(@as(usize, n), idx.len(root));
    try idx.checkRefcounts(&.{root});

    for (1..n) |i| try remove(idx, &root, keyFor(&kb, i));
    try testing.expectEqual(@as(usize, 1), idx.len(root));
    try expectValue(idx, root, "key:0", "v0");
    try idx.checkRefcounts(&.{root});
    try remove(idx, &root, "key:0");
    try testing.expectEqual(@as(usize, 0), idx.len(root));
    try testing.expectEqual(@as(usize, 0), idx.stats.liveBytes());
}

test "different seeds change the hash and therefore the shape, not the contents" {
    const a = try Index.createWithOptions(testing.allocator, .{ .seed = 1 });
    defer a.deinit();
    const b = try Index.createWithOptions(testing.allocator, .{ .seed = 2 });
    defer b.deinit();

    var kb: [32]u8 = undefined;
    var ra = a.emptyRoot();
    defer a.release(ra);
    var rb = b.emptyRoot();
    defer b.release(rb);
    for (0..500) |i| {
        try put(a, &ra, keyFor(&kb, i), "v");
        try put(b, &rb, keyFor(&kb, i), "v");
    }
    for (0..500) |i| {
        try expectValue(a, ra, keyFor(&kb, i), "v");
        try expectValue(b, rb, keyFor(&kb, i), "v");
    }
}

// --- randomized model --------------------------------------------------------------

const model_keys = 400;

fn modelValue(buf: []u8, v: u32) []const u8 {
    return std.fmt.bufPrint(buf, "value:{d}", .{v}) catch unreachable;
}

fn verifyModel(idx: *const Index, root: Root, model: *const [model_keys]?u32) !void {
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    var present: usize = 0;
    for (model, 0..) |expected, k| {
        const got = idx.get(root, keyFor(&kb, k));
        if (expected) |v| {
            present += 1;
            try testing.expectEqualStrings(modelValue(&vb, v), got orelse return error.KeyMissing);
        } else {
            try testing.expect(got == null);
        }
    }
    try testing.expectEqual(present, idx.len(root));
}

fn runModel(options: Index.Options, seed: u64, steps: usize) !void {
    const idx = try Index.createWithOptions(testing.allocator, options);
    defer idx.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var root = idx.emptyRoot();
    defer idx.release(root);
    var model: [model_keys]?u32 = @splat(null);

    // One older version is kept and must never change.
    var snapshot_root: ?Root = null;
    defer if (snapshot_root) |s| idx.release(s);
    var snapshot_model: [model_keys]?u32 = @splat(null);

    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    var counter: u32 = 0;
    for (0..steps) |step| {
        const k = rng.uintLessThan(usize, model_keys);
        if (rng.uintLessThan(u8, 100) < 60) {
            counter += 1;
            try put(idx, &root, keyFor(&kb, k), modelValue(&vb, counter));
            model[k] = counter;
        } else {
            try remove(idx, &root, keyFor(&kb, k));
            model[k] = null;
        }
        if (step == steps / 3) {
            if (snapshot_root) |s| idx.release(s);
            idx.retain(root);
            snapshot_root = root;
            snapshot_model = model;
        }
        if (step % 250 == 249) {
            try verifyModel(idx, root, &model);
            if (snapshot_root) |s| {
                try verifyModel(idx, s, &snapshot_model);
                try idx.checkRefcounts(&.{ root, s });
            } else {
                try idx.checkRefcounts(&.{root});
            }
        }
    }
    try verifyModel(idx, root, &model);
}

test "model-based: random sets and deletes match a plain array, with and without collisions" {
    // Colliding hashes make buckets and chains long, so those configurations get fewer
    // steps (the testing allocator is slow in Debug: it records a stack per allocation).
    const Config = struct { options: Index.Options, steps: usize };
    const configs = [_]Config{
        .{ .options = .{}, .steps = 5000 },
        .{ .options = .{ .hash_fn = weakHash }, .steps = 5000 },
        .{ .options = .{ .hash_fn = tinyHash }, .steps = 1500 },
        .{ .options = .{ .hash_fn = collideAll }, .steps = 1500 },
    };
    for (configs, 0..) |config, c| {
        for ([_]u64{ 11, 12 }) |seed| {
            runModel(config.options, seed, config.steps) catch |err| {
                std.debug.print("index model test failed: config {d}, seed {d}\n", .{ c, seed });
                return err;
            };
        }
    }
}

// --- allocation failure ------------------------------------------------------------

/// One scenario that exercises insertion (free slots, overwrites, pair splits, buckets),
/// deletion (plain, collapsing, bucket) and sharing between two owners.
fn failureScenario(gpa: Allocator, hash_fn: Index.HashFn) !void {
    const idx = try Index.createWithOptions(gpa, .{ .hash_fn = hash_fn });
    defer idx.deinit();

    var root = idx.emptyRoot();
    defer idx.release(root);
    var fork = idx.emptyRoot();
    defer idx.release(fork);

    var kb: [32]u8 = undefined;
    for (0..24) |i| {
        try put(idx, &root, keyFor(&kb, i), "first");
        if (i == 12) {
            idx.retain(root);
            idx.release(fork);
            fork = root;
        }
    }
    for (0..24) |i| {
        if (i % 3 == 0) try put(idx, &root, keyFor(&kb, i), "overwritten");
    }
    for (0..24) |i| {
        if (i % 2 == 0) try remove(idx, &root, keyFor(&kb, i));
    }
    try remove(idx, &root, "absent");
    try remove(idx, &fork, "key:3");
}

test "allocation failure at any point leaks nothing and leaves roots usable" {
    // Each hash reaches different insertion and removal paths: `tinyHash` buckets,
    // `pairHash` splitting a pair of entries, `weakHash` deep single-child chains.
    for ([_]Index.HashFn{ tinyHash, pairHash, weakHash, collideAll }) |hash_fn| {
        try testing.checkAllAllocationFailures(testing.allocator, failureScenario, .{hash_fn});
    }
}

/// A failed `set` or `delete` must leave the input version exactly as it was.
fn failedWriteScenario(gpa: Allocator) !void {
    var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = std.math.maxInt(usize) });
    const idx = try Index.createWithOptions(failing.allocator(), .{ .hash_fn = weakHash });
    defer idx.deinit();

    var kb: [32]u8 = undefined;
    var root = idx.emptyRoot();
    defer idx.release(root);
    for (0..300) |i| try put(idx, &root, keyFor(&kb, i), "v");
    const before = idx.stats;

    // Make every following allocation fail.
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, idx.set(root, "key:1", "changed"));
    try testing.expectError(error.OutOfMemory, idx.set(root, "brand-new", "x"));
    try testing.expectError(error.OutOfMemory, idx.delete(root, "key:2"));
    // Deleting a missing key allocates nothing, so it still works.
    const same = try idx.delete(root, "missing");
    idx.release(same);

    try testing.expectEqual(before.liveBytes(), idx.stats.liveBytes());
    try testing.expectEqual(@as(usize, 300), idx.len(root));
    try expectValue(idx, root, "key:1", "v");
    try expectValue(idx, root, "key:2", "v");
    try testing.expect(idx.get(root, "brand-new") == null);
    // The check itself allocates, so let allocations succeed again.
    failing.fail_index = std.math.maxInt(usize);
    try idx.checkRefcounts(&.{root});
}

test "a failed write changes nothing" {
    try failedWriteScenario(testing.allocator);
}
