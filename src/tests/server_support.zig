//! Helpers shared by the server tests.

const std = @import("std");
const testing = std.testing;

/// Encodes a command as a RESP array of bulk strings. Caller frees with
/// `testing.allocator`.
pub fn encode(args: []const []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(testing.allocator);
    try buf.print(testing.allocator, "*{d}\r\n", .{args.len});
    for (args) |a| try buf.print(testing.allocator, "${d}\r\n{s}\r\n", .{ a.len, a });
    return buf.toOwnedSlice(testing.allocator);
}
