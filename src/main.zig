const std = @import("std");
const Io = std.Io;
const index = @import("engine/index.zig");

pub fn main(init: std.process.Init) !void {
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    // Phase 2 demo: persistent index versions, no engine or branches yet.
    const idx = try index.Index.create(init.gpa);
    defer idx.deinit();

    const v1 = try idx.set(idx.emptyRoot(), "color", "red");
    const v2 = try idx.set(v1, "color", "blue");
    const v3 = idx.delete(v2, "color");

    try out.print("v1 color = {s}\n", .{idx.get(v1, "color") orelse "(missing)"});
    try out.print("v2 color = {s}\n", .{idx.get(v2, "color") orelse "(missing)"});
    try out.print("v3 color = {s}\n", .{idx.get(v3, "color") orelse "(missing)"});
    try out.print("libhamt allocations: {d} ({d} bytes)\n", .{ idx.stats.hamt_allocs, idx.stats.hamt_bytes });
    try out.flush();
}

test {
    _ = @import("tests/index_test.zig");
}
