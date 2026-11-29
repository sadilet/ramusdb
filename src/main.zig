const std = @import("std");
const Io = std.Io;
const Engine = @import("engine/engine.zig");

pub fn main(init: std.process.Init) !void {
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    // Phase 3 demo: two branches diverging from a shared starting point.
    var engine = try Engine.init(init.gpa);
    defer engine.deinit();

    const main_branch = Engine.default_branch;
    try engine.set(main_branch, "color", "red");
    try engine.createBranch("dev", main_branch);
    try engine.set("dev", "color", "blue");

    try out.print("main color = {s}\n", .{(try engine.get(main_branch, "color")) orelse "(missing)"});
    try out.print("dev  color = {s}\n", .{(try engine.get("dev", "color")) orelse "(missing)"});
    try out.print("branches: {d}, live index allocations: {d} ({d} bytes)\n", .{
        engine.branchCount(),
        engine.index.stats.liveAllocs(),
        engine.index.stats.liveBytes(),
    });
    try out.flush();
}

test {
    _ = @import("tests/index_test.zig");
    _ = @import("tests/engine_test.zig");
    _ = @import("tests/branch_test.zig");
    _ = @import("tests/branch_isolation_test.zig");
    _ = @import("tests/memory_test.zig");
    _ = @import("tests/inplace_test.zig");
    _ = @import("tests/inplace_del_test.zig");
    _ = @import("tests/inplace_insert_test.zig");
    _ = @import("tests/suffix_set_test.zig");
    _ = @import("tests/suffix_del_test.zig");
    _ = @import("tests/verify_digest_test.zig");
    _ = @import("tests/ownership_test.zig");
    _ = @import("tests/resp_test.zig");
    _ = @import("tests/commands_test.zig");
    _ = @import("tests/server_test.zig");
}
