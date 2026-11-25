const std = @import("std");
const testing = std.testing;
const Engine = @import("../engine/engine.zig");

const main = Engine.default_branch;

test "SET followed by GET" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "name", "ramus");
    try testing.expectEqualStrings("ramus", (try engine.get(main, "name")).?);
}

test "GET for a missing key" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try testing.expect((try engine.get(main, "nope")) == null);
}

test "overwriting an existing key" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "k", "old");
    try engine.set(main, "k", "new");
    try testing.expectEqualStrings("new", (try engine.get(main, "k")).?);
    try testing.expectEqual(@as(usize, 1), try engine.dbsize(main));
}

test "DEL reports whether the key existed" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "k", "v");
    try testing.expect(try engine.del(main, "k"));
    try testing.expect((try engine.get(main, "k")) == null);
    try testing.expect(!(try engine.del(main, "k")));
    try testing.expect(!(try engine.del(main, "never-set")));
    try testing.expectEqual(@as(usize, 0), try engine.dbsize(main));
}

test "EXISTS" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try testing.expect(!(try engine.exists(main, "k")));
    try engine.set(main, "k", "");
    try testing.expect(try engine.exists(main, "k")); // an empty value still exists
    _ = try engine.del(main, "k");
    try testing.expect(!(try engine.exists(main, "k")));
}

test "commands on an unknown branch fail without side effects" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try testing.expectError(error.BranchNotFound, engine.set("ghost", "k", "v"));
    try testing.expectError(error.BranchNotFound, engine.get("ghost", "k"));
    try testing.expectError(error.BranchNotFound, engine.del("ghost", "k"));
    try testing.expectError(error.BranchNotFound, engine.exists("ghost", "k"));
    try testing.expectError(error.BranchNotFound, engine.dbsize("ghost"));
    try testing.expectEqual(@as(usize, 1), engine.branchCount());
    try testing.expectEqual(@as(usize, 0), try engine.dbsize(main));
}
