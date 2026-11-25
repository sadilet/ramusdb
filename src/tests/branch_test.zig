const std = @import("std");
const testing = std.testing;
const Engine = @import("../engine/engine.zig");
const index = @import("../engine/index.zig");

const main = Engine.default_branch;

fn sameVersion(engine: *const Engine, a: []const u8, b: []const u8) bool {
    return index.Index.sameVersion(engine.branches.get(a).?.root, engine.branches.get(b).?.root);
}

test "a new engine has exactly one empty branch" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try testing.expectEqual(@as(usize, 1), engine.branchCount());
    try testing.expect(engine.hasBranch(main));
    try testing.expectEqual(@as(usize, 0), try engine.dbsize(main));
}

test "creating a branch copies the contents and shares the root" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "a", "1");
    try engine.set(main, "b", "2");
    try engine.createBranch("dev", main);

    try testing.expectEqual(@as(usize, 2), engine.branchCount());
    try testing.expect(engine.hasBranch("dev"));
    try testing.expectEqualStrings("1", (try engine.get("dev", "a")).?);
    try testing.expectEqualStrings("2", (try engine.get("dev", "b")).?);
    try testing.expectEqual(@as(usize, 2), try engine.dbsize("dev"));
    // O(1): no data was copied, both branches point at the very same version.
    try testing.expect(sameVersion(&engine, main, "dev"));
}

test "creating a branch performs no index allocation" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    for (0..1000) |i| {
        var buf: [16]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "k{d}", .{i}) catch unreachable;
        try engine.set(main, key, "v");
    }
    const before = engine.index.stats;
    try engine.createBranch("dev", main);
    try testing.expectEqual(before.allocs, engine.index.stats.allocs);
    try testing.expectEqual(before.alloc_bytes, engine.index.stats.alloc_bytes);
    try testing.expectEqual(before.liveBytes(), engine.index.stats.liveBytes());
}

test "branch creation errors" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try testing.expectError(error.BranchNotFound, engine.createBranch("dev", "ghost"));
    try testing.expectError(error.BranchAlreadyExists, engine.createBranch(main, main));
    try engine.createBranch("dev", main);
    try testing.expectError(error.BranchAlreadyExists, engine.createBranch("dev", main));
    try testing.expectEqual(@as(usize, 2), engine.branchCount());
}

test "branches can be created from branches" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "k", "v");
    try engine.createBranch("a", main);
    try engine.createBranch("b", "a");
    try testing.expectEqualStrings("v", (try engine.get("b", "k")).?);
    try testing.expectEqual(@as(usize, 3), engine.branchCount());
}

test "deleting a branch removes only that branch" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "k", "v");
    try engine.createBranch("dev", main);
    try engine.deleteBranch("dev");

    try testing.expect(!engine.hasBranch("dev"));
    try testing.expectEqual(@as(usize, 1), engine.branchCount());
    try testing.expectError(error.BranchNotFound, engine.get("dev", "k"));
    try testing.expectEqualStrings("v", (try engine.get(main, "k")).?);
    try testing.expectError(error.BranchNotFound, engine.deleteBranch("dev"));

    // The name can be reused afterwards.
    try engine.createBranch("dev", main);
    try testing.expectEqualStrings("v", (try engine.get("dev", "k")).?);
}

test "deleting the source branch leaves the branches created from it readable" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "k", "v");
    try engine.createBranch("dev", main);
    try engine.deleteBranch(main);

    try testing.expectEqualStrings("v", (try engine.get("dev", "k")).?);
    try engine.set("dev", "k2", "v2");
    try testing.expectEqual(@as(usize, 2), try engine.dbsize("dev"));
}

test "every branch owns exactly one root reference" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    const stats = &engine.index.stats;
    try testing.expectEqual(engine.branchCount(), stats.liveRootRefs());

    try engine.set(main, "a", "1");
    try engine.set(main, "a", "2");
    _ = try engine.del(main, "a");
    _ = try engine.del(main, "a"); // absent: no change
    try testing.expectEqual(engine.branchCount(), stats.liveRootRefs());

    try engine.createBranch("x", main);
    try engine.createBranch("y", main);
    try engine.set("x", "k", "v");
    try testing.expectEqual(engine.branchCount(), stats.liveRootRefs());

    try engine.deleteBranch("x");
    try engine.deleteBranch(main);
    try testing.expectEqual(engine.branchCount(), stats.liveRootRefs());
    try engine.deleteBranch("y");
    try testing.expectEqual(@as(usize, 0), engine.branchCount());
    try testing.expectEqual(@as(usize, 0), stats.liveRootRefs());
}
