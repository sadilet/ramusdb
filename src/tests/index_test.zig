const std = @import("std");
const testing = std.testing;
const index = @import("../engine/index.zig");

const Index = index.Index;

fn expectValue(idx: *const Index, root: index.Root, key: []const u8, expected: []const u8) !void {
    const got = idx.get(root, key) orelse return error.KeyMissing;
    try testing.expectEqualStrings(expected, got);
}

test "set followed by get" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    const root = try idx.set(idx.emptyRoot(), "name", "ramus");
    try expectValue(idx, root, "name", "ramus");
    try testing.expectEqual(@as(usize, 1), idx.len(root));
}

test "get missing key" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    try testing.expect(idx.get(idx.emptyRoot(), "nope") == null);
    const root = try idx.set(idx.emptyRoot(), "a", "1");
    try testing.expect(idx.get(root, "b") == null);
}

test "overwrite existing key" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    const r1 = try idx.set(idx.emptyRoot(), "k", "old");
    const r2 = try idx.set(r1, "k", "new");
    try expectValue(idx, r2, "k", "new");
    try testing.expectEqual(@as(usize, 1), idx.len(r2));
    // The previous version is untouched.
    try expectValue(idx, r1, "k", "old");
}

test "delete existing and missing keys" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    const r1 = try idx.set(idx.emptyRoot(), "a", "1");
    const r2 = try idx.set(r1, "b", "2");
    const r3 = idx.delete(r2, "a");
    try testing.expect(idx.get(r3, "a") == null);
    try expectValue(idx, r3, "b", "2");
    try testing.expectEqual(@as(usize, 1), idx.len(r3));
    // Older versions still see the deleted key.
    try expectValue(idx, r2, "a", "1");

    // Deleting a missing key must not change the contents or (libhamt bug) the size.
    const r4 = idx.delete(r3, "missing");
    try testing.expectEqual(@as(usize, 1), idx.len(r4));
    try expectValue(idx, r4, "b", "2");
    // Deleting from the empty index is a no-op too.
    const e = idx.delete(idx.emptyRoot(), "x");
    try testing.expectEqual(@as(usize, 0), idx.len(e));
}

test "delete the last key leaves a usable empty root" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    const r1 = try idx.set(idx.emptyRoot(), "only", "v");
    const r2 = idx.delete(r1, "only");
    try testing.expectEqual(@as(usize, 0), idx.len(r2));
    try testing.expect(idx.get(r2, "only") == null);
    const r3 = try idx.set(r2, "again", "w");
    try expectValue(idx, r3, "again", "w");
}

test "keys and values are binary safe; empty key and value work" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    const k1 = "a\x00b";
    const k2 = "a\x00c";
    var root = try idx.set(idx.emptyRoot(), k1, "one");
    root = try idx.set(root, k2, "");
    root = try idx.set(root, "", "empty-key");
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
    const root = try idx.set(idx.emptyRoot(), &key_buf, &val_buf);
    @memset(&key_buf, 'x');
    @memset(&val_buf, 'y');
    try expectValue(idx, root, "mutable", "before");
}

test "many keys: all retrievable, deletes only affect the new version" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    const n = 5000;
    var key_buf: [32]u8 = undefined;
    var val_buf: [32]u8 = undefined;

    var full = idx.emptyRoot();
    for (0..n) |i| {
        const k = std.fmt.bufPrint(&key_buf, "key:{d}", .{i}) catch unreachable;
        const v = std.fmt.bufPrint(&val_buf, "val:{d}", .{i}) catch unreachable;
        full = try idx.set(full, k, v);
    }
    try testing.expectEqual(@as(usize, n), idx.len(full));

    var halved = full;
    for (0..n) |i| {
        if (i % 2 == 0) {
            const k = std.fmt.bufPrint(&key_buf, "key:{d}", .{i}) catch unreachable;
            halved = idx.delete(halved, k);
        }
    }
    try testing.expectEqual(@as(usize, n / 2), idx.len(halved));

    for (0..n) |i| {
        const k = std.fmt.bufPrint(&key_buf, "key:{d}", .{i}) catch unreachable;
        const v = std.fmt.bufPrint(&val_buf, "val:{d}", .{i}) catch unreachable;
        try expectValue(idx, full, k, v);
        if (i % 2 == 0) {
            try testing.expect(idx.get(halved, k) == null);
        } else {
            try expectValue(idx, halved, k, v);
        }
    }
}

test "structural sharing: one write on a large index allocates only a path" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    const n = 10_000;
    var key_buf: [32]u8 = undefined;
    var base = idx.emptyRoot();
    for (0..n) |i| {
        const k = std.fmt.bufPrint(&key_buf, "key:{d}", .{i}) catch unreachable;
        base = try idx.set(base, k, "v");
    }

    const before = idx.stats;
    const forked = try idx.set(base, "key:4242", "changed");
    const allocs = idx.stats.hamt_allocs - before.hamt_allocs;
    const bytes = idx.stats.hamt_bytes - before.hamt_bytes;

    // Isolation: only the fork sees the change; sizes are unchanged.
    try expectValue(idx, base, "key:4242", "v");
    try expectValue(idx, forked, "key:4242", "changed");
    try testing.expectEqual(@as(usize, n), idx.len(base));
    try testing.expectEqual(@as(usize, n), idx.len(forked));

    // Sharing: copying the whole trie would need thousands of tables. With path
    // copying a single update touches O(log32 n) tables (measured: ~6 allocations
    // and ~1.6 KiB at n = 100k). These bounds are deliberately loose.
    try testing.expect(allocs <= 16);
    try testing.expect(bytes <= 4096);
    // And it is a tiny fraction of everything libhamt allocated to build the index.
    try testing.expect(bytes * 100 < before.hamt_bytes);
}
