//! Per-connection state: which branch the client is working on.
//!
//! The selected branch belongs to the connection, never to the server or the engine:
//! two connections can work on different branches of the same engine at once. The
//! session owns a copy of the branch name, so it does not depend on the engine's
//! storage for it. It does not check that the branch exists; the commands do that
//! (through the engine) before they select it, and the engine reports
//! `BranchNotFound` if the branch is later deleted by someone else.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Session = @This();

gpa: Allocator,
/// Owned.
branch: []u8,

pub fn init(gpa: Allocator, initial_branch: []const u8) Allocator.Error!Session {
    return .{ .gpa = gpa, .branch = try gpa.dupe(u8, initial_branch) };
}

pub fn deinit(self: *Session) void {
    self.gpa.free(self.branch);
    self.* = undefined;
}

/// The currently selected branch. Valid until the next `select`.
pub fn current(self: *const Session) []const u8 {
    return self.branch;
}

/// Selects `name`. If this fails the selection is unchanged.
pub fn select(self: *Session, name: []const u8) Allocator.Error!void {
    const copy = try self.gpa.dupe(u8, name);
    self.gpa.free(self.branch);
    self.branch = copy;
}
