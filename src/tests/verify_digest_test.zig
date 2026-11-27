//! Tests of the verification utilities themselves (`shapeDigest`, `physicalDigest`,
//! `checkStructure` in `trie_index.zig`): a witness that cannot fail proves nothing, so
//! these show what each one accepts and, above all, what each one catches.
//!
//! The randomized branch tests (`ownership_test.zig`) rely on three properties:
//!   * `shapeDigest` is equal for equal contents whatever the history that built them;
//!   * `physicalDigest` changes if any reachable table, slot or entry byte changes;
//!   * `checkStructure` rejects trees that break the trie's own invariants.

const std = @import("std");
const testing = std.testing;
const index = @import("../engine/index.zig");

const Index = index.Index;
const Root = index.Root;

// --- hash functions that force deep structures and buckets ------------------------------

/// Every key has the same hash: all entries end up in one bucket.
pub fn collideAll(seed: u64, key: []const u8) u64 {
    _ = seed;
    _ = key;
    return 0x1234_5678_9abc_def0;
}

/// Only 12 bits of hash: deep single-child chains and many complete collisions.
pub fn weakHash(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0xFFF;
}

/// 10 bits of hash: pairs of keys that share the first slot and part ways one level down.
pub fn pairHash(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0x3FF;
}

/// Only 3 bits of hash: practically everything collides.
pub fn tinyHash(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0x7;
}

const configs = [_]Index.Options{
    .{},
    .{ .hash_fn = weakHash },
    .{ .hash_fn = pairHash },
    .{ .hash_fn = tinyHash },
    .{ .hash_fn = collideAll },
};

// --- helpers -------------------------------------------------------------------------------

fn keyFor(buf: []u8, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, "key:{d}", .{i}) catch unreachable;
}

/// A bare index with one exclusively owned root, written through the same two entry
/// points the engine uses: `trySetInPlace` / `tryDeleteInPlace`, falling back to the
/// persistent `set` / `delete`.
const Fixture = struct {
    idx: *Index,
    root: Root,

    fn init(options: Index.Options) !Fixture {
        const idx = try Index.createWithOptions(testing.allocator, options);
        return .{ .idx = idx, .root = idx.emptyRoot() };
    }

    fn deinit(f: *Fixture) void {
        f.idx.release(f.root);
        f.idx.deinit();
    }

    /// Persistent `set`: always builds a new version.
    fn setPersistent(f: *Fixture, key: []const u8, value: []const u8) !void {
        const next = try f.idx.set(f.root, key, value);
        f.idx.release(f.root);
        f.root = next;
    }

    fn delPersistent(f: *Fixture, key: []const u8) !void {
        const next = try f.idx.delete(f.root, key);
        f.idx.release(f.root);
        f.root = next;
    }

    /// The engine's write path: in place when exclusive (always, here).
    fn setInPlace(f: *Fixture, key: []const u8, value: []const u8) !void {
        switch (try f.idx.trySetInPlace(&f.root, key, value)) {
            .inserted, .updated => {},
            .ineligible, .exists => return error.ExpectedInPlace,
        }
    }

    fn delInPlace(f: *Fixture, key: []const u8) !void {
        switch (try f.idx.tryDeleteInPlace(&f.root, key)) {
            .removed, .absent => {},
            .ineligible => return error.ExpectedInPlace,
        }
    }

    fn shape(f: *const Fixture) u64 {
        return Index.shapeDigest(f.root);
    }

    fn expectSound(f: *const Fixture) !void {
        try f.idx.checkStructure(f.root);
        try f.idx.checkRefcounts(&.{f.root});
    }
};

// --- shapeDigest -------------------------------------------------------------------------------

test "shapeDigest is the same for the same contents, whatever built them" {
    for (configs, 0..) |options, c| {
        // Few keys for the weak hashes: they make long chains and large buckets.
        const n: usize = if (c == 0) 300 else 80;
        var kb: [32]u8 = undefined;

        // A: persistent inserts in ascending order.
        var a = try Fixture.init(options);
        defer a.deinit();
        for (0..n) |i| try a.setPersistent(keyFor(&kb, i), "v");

        // B: in-place inserts in descending order, plus keys that are removed again and
        // values that are overwritten, so the history differs completely.
        var b = try Fixture.init(options);
        defer b.deinit();
        var i: usize = n;
        while (i > 0) {
            i -= 1;
            try b.setInPlace(keyFor(&kb, i), "tmp");
            try b.setInPlace(keyFor(&kb, n + i), "extra");
        }
        for (0..n) |j| {
            try b.setInPlace(keyFor(&kb, j), "v");
            try b.delInPlace(keyFor(&kb, n + j));
        }

        // C: persistent inserts in a scrambled order, then removal of what is not wanted.
        var scrambled = try Fixture.init(options);
        defer scrambled.deinit();
        for (0..2 * n) |j| try scrambled.setPersistent(keyFor(&kb, (j * 37 + 11) % (2 * n)), "v");
        for (n..2 * n) |j| try scrambled.delPersistent(keyFor(&kb, j));

        try a.expectSound();
        try b.expectSound();
        try scrambled.expectSound();
        try testing.expectEqual(a.shape(), b.shape());
        try testing.expectEqual(a.shape(), scrambled.shape());
    }
}

test "shapeDigest sees a different value, key, length or an empty index" {
    var kb: [32]u8 = undefined;
    var base = try Fixture.init(.{});
    defer base.deinit();
    for (0..50) |i| try base.setPersistent(keyFor(&kb, i), "v");
    const d = base.shape();

    var other_value = try Fixture.init(.{});
    defer other_value.deinit();
    for (0..50) |i| try other_value.setPersistent(keyFor(&kb, i), if (i == 20) "w" else "v");

    var other_key = try Fixture.init(.{});
    defer other_key.deinit();
    for (0..49) |i| try other_key.setPersistent(keyFor(&kb, i), "v");
    try other_key.setPersistent("key:50", "v"); // 49 is replaced by 50

    var shorter = try Fixture.init(.{});
    defer shorter.deinit();
    for (0..49) |i| try shorter.setPersistent(keyFor(&kb, i), "v");

    var empty = try Fixture.init(.{});
    defer empty.deinit();

    try testing.expect(other_value.shape() != d);
    try testing.expect(other_key.shape() != d);
    try testing.expect(shorter.shape() != d);
    try testing.expect(empty.shape() != d);
    // The key/value boundary matters: ("ab", "c") is not ("a", "bc").
    var x = try Fixture.init(.{});
    defer x.deinit();
    var y = try Fixture.init(.{});
    defer y.deinit();
    try x.setPersistent("ab", "c");
    try y.setPersistent("a", "bc");
    try testing.expect(x.shape() != y.shape());
}

test "shapeDigest ignores the order of a bucket and nothing else about it" {
    var forward = try Fixture.init(.{ .hash_fn = collideAll });
    defer forward.deinit();
    var backward = try Fixture.init(.{ .hash_fn = collideAll });
    defer backward.deinit();
    var kb: [32]u8 = undefined;
    for (0..6) |i| try forward.setPersistent(keyFor(&kb, i), "v");
    var i: usize = 6;
    while (i > 0) {
        i -= 1;
        try backward.setPersistent(keyFor(&kb, i), "v");
    }
    // The bucket holds the same six entries in opposite orders.
    try testing.expectEqual(forward.shape(), backward.shape());
    try forward.expectSound();
    try backward.expectSound();

    // ... but not a different set.
    try backward.setPersistent("key:6", "v");
    try testing.expect(forward.shape() != backward.shape());
}

// --- physicalDigest ------------------------------------------------------------------------------

test "physicalDigest ignores reference counts and unrelated versions" {
    var kb: [32]u8 = undefined;
    var f = try Fixture.init(.{});
    defer f.deinit();
    for (0..200) |i| try f.setPersistent(keyFor(&kb, i), "v");
    const before = Index.physicalDigest(f.root);
    const logical = f.shape();

    // Another owner: only reference counts move.
    f.idx.retain(f.root);
    defer f.idx.release(f.root);
    try testing.expectEqual(before, Index.physicalDigest(f.root));

    // A new version that shares most of it, written by the persistent path: the old one
    // is untouched.
    const next = try f.idx.set(f.root, "key:7", "changed");
    defer f.idx.release(next);
    const nexter = try f.idx.delete(next, "key:100");
    defer f.idx.release(nexter);
    try testing.expectEqual(before, Index.physicalDigest(f.root));
    try testing.expectEqual(logical, f.shape());
    try testing.expect(Index.physicalDigest(next) != before);
}

test "the witnesses catch a write that reaches a version it does not own" {
    // The documented misuse (LIMITATIONS L63/L67): a second copy of a `Root` that was not
    // `retain`ed. Writing through one copy in place changes what the other one sees. This
    // is exactly the corruption the engine must never cause, so the witnesses must flag
    // it for every kind of in-place write.
    var kb: [32]u8 = undefined;
    for ([_]enum { update, insert, delete }{ .update, .insert, .delete }) |kind| {
        var f = try Fixture.init(.{});
        defer f.deinit();
        for (0..100) |i| try f.setPersistent(keyFor(&kb, i), "v");

        const alias = f.root; // NOT retained: the misuse under test
        const phys = Index.physicalDigest(f.root);
        const shape = Index.shapeDigest(f.root);

        switch (kind) {
            .update => try f.setInPlace("key:5", "changed"),
            .insert => try f.setInPlace("brand-new", "x"),
            .delete => try f.delInPlace("key:5"),
        }

        try testing.expect(Index.physicalDigest(f.root) != phys);
        try testing.expect(Index.shapeDigest(f.root) != shape);
        // An update keeps the root table, so the stale copy sees the write as well. (After
        // an insert or a delete the table `alias` points at may have been freed.)
        if (kind == .update) {
            try testing.expect(Index.physicalDigest(alias) != phys);
            try testing.expect(Index.shapeDigest(alias) != shape);
        }
    }
}

// --- checkStructure ---------------------------------------------------------------------------------

test "checkStructure accepts every shape that sets and deletes build" {
    for (configs, 0..) |options, c| {
        var f = try Fixture.init(options);
        defer f.deinit();
        var prng = std.Random.DefaultPrng.init(0x5757 + c);
        const rng = prng.random();
        var kb: [32]u8 = undefined;
        const keys: usize = if (c == 0) 300 else 60;
        for (0..1500) |step| {
            const key = keyFor(&kb, rng.uintLessThan(usize, keys));
            switch (rng.uintLessThan(u8, 4)) {
                0 => try f.setPersistent(key, "p"),
                1 => try f.setInPlace(key, "i"),
                2 => try f.delPersistent(key),
                else => try f.delInPlace(key),
            }
            if (step % 7 == 0) try f.expectSound();
        }
        try f.expectSound();
        // Drain completely: the last deletes collapse everything back to nothing.
        for (0..keys) |k| try f.delInPlace(keyFor(&kb, k));
        try f.expectSound();
        try testing.expectEqual(@as(usize, 0), f.root.len);
    }
}

test "checkStructure rejects a wrong length, misplaced entries and a bad bucket" {
    var kb: [32]u8 = undefined;

    var f = try Fixture.init(.{});
    defer f.deinit();
    for (0..200) |i| try f.setPersistent(keyFor(&kb, i), "v");
    try f.idx.checkStructure(f.root);

    // Wrong length.
    try testing.expectError(error.LenMismatch, f.idx.checkStructure(.{ .node = f.root.node, .len = f.root.len + 1 }));
    try testing.expectError(error.LenMismatch, f.idx.checkStructure(.{ .node = f.root.node, .len = f.root.len - 1 }));
    try testing.expectError(error.LenMismatch, f.idx.checkStructure(.{ .node = null, .len = 1 }));

    // Entries that do not sit where their hash leads: re-hash with another function.
    const real = f.idx.hash_fn;
    f.idx.hash_fn = tinyHash;
    try testing.expectError(error.MisplacedEntry, f.idx.checkStructure(f.root));
    f.idx.hash_fn = real;
    try f.idx.checkStructure(f.root);

    // A bucket whose entries no longer share one hash.
    var b = try Fixture.init(.{ .hash_fn = collideAll });
    defer b.deinit();
    for (0..5) |i| try b.setPersistent(keyFor(&kb, i), "v");
    try b.idx.checkStructure(b.root);
    b.idx.hash_fn = tinyHash;
    try testing.expectError(error.BadBucket, b.idx.checkStructure(b.root));
    b.idx.hash_fn = collideAll;
    try b.idx.checkStructure(b.root);
}

// --- allocator alignment (regression) -----------------------------------------------------

test "tables are aligned for their slots even when the allocator packs memory tightly" {
    // A table is a two-word header followed by pointer-sized slots, which the code reaches
    // with an aligned pointer cast. libc and the debug allocator round every allocation up
    // far enough that this never showed, but an allocator that honors only the requested
    // alignment (arena, fixed buffer) returned tables at 4 mod 8 and the first slot access
    // panicked (and in a release build would be undefined behavior). The first allocation
    // below leaves the buffer 4 bytes past an 8-byte boundary.
    var buffer: [256 * 1024]u8 align(16) = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const gpa = fba.allocator();
    _ = try gpa.alignedAlloc(u8, .@"1", 4);

    const idx = try Index.create(gpa);
    defer idx.deinit();
    var root = idx.emptyRoot();
    defer idx.release(root);
    var kb: [32]u8 = undefined;
    for (0..200) |i| {
        const next = try idx.set(root, keyFor(&kb, i), "v");
        idx.release(root);
        root = next;
    }
    for (0..200) |i| try testing.expectEqualStrings("v", idx.get(root, keyFor(&kb, i)).?);
    try idx.checkStructure(root);
}
