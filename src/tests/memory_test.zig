//! Memory behavior: what is reachable, what is shared, and that memory goes back to
//! the allocator when versions and branches die. Sizes are requested bytes (the same
//! measure `Stats` uses), so `stats.liveBytes()` and the census can be compared exactly.

const std = @import("std");
const testing = std.testing;
const Engine = @import("../engine/engine.zig");

const main = Engine.default_branch;

fn keyFor(buf: []u8, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, "key:{d}", .{i}) catch unreachable;
}

fn fill(engine: *Engine, branch: []const u8, n: usize) !void {
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..n) |i| {
        const value = std.fmt.bufPrint(&vb, "val:{d}", .{i}) catch unreachable;
        try engine.set(branch, keyFor(&kb, i), value);
    }
}

test "census of an empty index" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    const c = try engine.census();
    try testing.expectEqual(@as(usize, 1), c.roots);
    try testing.expectEqual(@as(usize, 1), c.distinct_roots);
    try testing.expectEqual(@as(usize, 0), c.tables);
    try testing.expectEqual(@as(usize, 0), c.rows);
    try testing.expectEqual(@as(usize, 0), c.entries);
    try testing.expectEqual(@as(usize, 0), c.liveBytes());
    // The empty index owns no memory.
    try testing.expectEqual(@as(usize, 0), engine.index.stats.liveBytes());
}

test "census of one branch counts exactly the live keys" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    const n = 1000;
    try fill(&engine, main, n);
    const c = try engine.census();

    try testing.expectEqual(@as(usize, n), c.entries);
    // Every key occupies one slot; slots linking to child tables come on top.
    try testing.expect(c.rows >= n);
    // A table is an 8-byte header plus one 8-byte slot per row.
    try testing.expectEqual(c.tables * 8 + c.rows * 8, c.table_bytes);
    // A single root shares nothing with itself.
    try testing.expectEqual(c.rows, c.unshared_rows);
    try testing.expectEqual(@as(usize, 0), c.sharedRows());
}

test "the byte counters equal what is reachable: nothing is garbage" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try fill(&engine, main, 2000);
    try engine.createBranch("dev", main);
    var kb: [32]u8 = undefined;
    for (0..300) |i| try engine.set("dev", keyFor(&kb, i), "changed");
    for (0..100) |i| _ = try engine.del(main, keyFor(&kb, i * 3));

    // Every allocated byte is reachable from a branch...
    const c = try engine.census();
    try testing.expectEqual(c.liveBytes(), engine.index.stats.liveBytes());
    // ...and every stored reference count is exact (this also checks the bytes).
    try engine.checkIndex();
}

test "branches share the tables of their common ancestor, counted exactly" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    const n = 1000;
    try fill(&engine, main, n);
    const one = try engine.census();

    // Branches on the very same version: one set of tables, counted three times if
    // unshared.
    try engine.createBranch("a", main);
    try engine.createBranch("b", main);
    const same = try engine.census();
    try testing.expectEqual(@as(usize, 3), same.roots);
    try testing.expectEqual(@as(usize, 1), same.distinct_roots);
    try testing.expectEqual(one.rows, same.rows);
    try testing.expectEqual(one.tables, same.tables);
    try testing.expectEqual(one.rows * 3, same.unshared_rows);
    try testing.expectEqual(one.liveBytes(), same.liveBytes());
    try testing.expectEqual(one.liveBytes(), engine.index.stats.liveBytes());

    // One write on each of the two branches: they now differ from main and each other,
    // but almost everything is still shared.
    try engine.set("a", "key:1", "changed-a");
    try engine.set("b", "key:2", "changed-b");
    const diverged = try engine.census();
    try testing.expectEqual(@as(usize, 3), diverged.distinct_roots);

    const new_rows = diverged.rows - one.rows; // rows of the two copied paths
    try testing.expect(new_rows > 0);
    try testing.expect(new_rows <= 2 * 6 * 32); // two paths, at most ~6 levels of 32 rows
    // Without sharing the three branches would need three copies; with sharing
    // practically all of main's rows are used by all three.
    try testing.expect(diverged.sharedRows() >= 2 * one.rows - 2 * new_rows);
    try testing.expect(diverged.rows * 2 < diverged.unshared_rows);
    // Each key and value share one entry. An overwrite replaces the entry in the
    // branch that wrote it, so the two replaced keys exist twice (old and new).
    try testing.expectEqual(@as(usize, n + 2), diverged.entries);
    try engine.checkIndex();
}

test "census agrees with the number of keys of every branch" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try fill(&engine, main, 500);
    try engine.createBranch("dev", main);
    var kb: [32]u8 = undefined;
    for (0..100) |i| _ = try engine.del("dev", keyFor(&kb, i));
    for (0..50) |i| try engine.set("dev", keyFor(&kb, 1000 + i), "new");

    const c = try engine.census();
    // main has 500 entries; dev lost 100 (they live on in main) and gained 50 new ones.
    try testing.expectEqual(@as(usize, 550), c.entries);
    try testing.expectEqual(@as(usize, 2), c.distinct_roots);
}

// --- reclamation (this is what the arena could not do, L1) ------------------------------

test "overwriting keys does not grow memory: superseded versions are freed" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    const n = 1000;
    try fill(&engine, main, n);
    const live_after_fill = engine.index.stats.liveBytes();
    const allocated_before = engine.index.stats.alloc_bytes;

    // Overwrite every key five times with a value of the same length.
    var kb: [32]u8 = undefined;
    for (0..5) |round| {
        var vb: [32]u8 = undefined;
        const value = std.fmt.bufPrint(&vb, "val:{d}", .{1000 + round}) catch unreachable;
        for (0..n) |i| try engine.set(main, keyFor(&kb, i), value);
    }

    // Live size did not move by a single byte (values "val:0".."val:999" are 5 to 7
    // bytes, "val:1000".. are 8: compare against the exact census instead).
    const c = try engine.census();
    try testing.expectEqual(@as(usize, n), c.entries);
    try testing.expectEqual(c.liveBytes(), engine.index.stats.liveBytes());
    // Only the value lengths changed the size, never the number of writes.
    try testing.expect(engine.index.stats.liveBytes() < live_after_fill + n * 4);
    // Yet a lot was allocated along the way (five fresh entries per key; the fill itself
    // is mostly in place and no longer counts): all of it went back.
    try testing.expect(engine.index.stats.alloc_bytes - allocated_before > 2 * engine.index.stats.liveBytes());
    try testing.expectEqual(engine.index.stats.liveAllocs(), engine.index.stats.allocs - engine.index.stats.frees);
}

test "deleting a branch returns the memory only it owned" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try fill(&engine, main, 1000);
    const live_main = engine.index.stats.liveBytes();

    try engine.createBranch("dev", main);
    var kb: [32]u8 = undefined;
    for (0..200) |i| try engine.set("dev", keyFor(&kb, i), "dev-only");
    const live_both = engine.index.stats.liveBytes();
    try testing.expect(live_both > live_main);

    try engine.deleteBranch("dev");
    // Exactly back to main's size: everything dev added is gone, nothing main needs was.
    try testing.expectEqual(live_main, engine.index.stats.liveBytes());
    try engine.checkIndex();
    try testing.expectEqualStrings("val:5", (try engine.get(main, "key:5")).?);
}

test "deleting the source branch keeps what the others still use" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try fill(&engine, main, 500);
    try engine.createBranch("dev", main);
    try engine.set("dev", "key:1", "changed");
    try engine.deleteBranch(main);

    // dev alone must account for every byte left.
    try engine.checkIndex();
    try testing.expectEqualStrings("changed", (try engine.get("dev", "key:1")).?);
    try testing.expectEqualStrings("val:499", (try engine.get("dev", "key:499")).?);
    try testing.expectEqual(@as(usize, 500), try engine.dbsize("dev"));

    try engine.deleteBranch("dev");
    try testing.expectEqual(@as(usize, 0), engine.index.stats.liveBytes());
}

test "stats: an entry stores key and value in one allocation" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "abc", "12345");
    const stats = engine.index.stats;
    // One table (header + one slot) and one entry (12-byte header + 3 + 5 bytes).
    try testing.expectEqual(@as(usize, 2), stats.liveAllocs());
    try testing.expectEqual(@as(usize, (8 + 8) + (12 + 3 + 5)), stats.liveBytes());
}
