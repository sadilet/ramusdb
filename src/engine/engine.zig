//! The engine owns the index and the set of branches, and coordinates between them.
//! It selects a branch, passes the branch's root to the index, and stores the new
//! root the index returns. Every branch is independently readable through its own
//! root; there is no parent lookup or overlay.
//!
//! Root ownership protocol (see `index.zig`): each branch owns exactly one reference
//! to its root.
//!   * SET: `index.setConsuming` (consuming; replaces an existing key or adds a new one
//!     and updates the branch's own `Root`). The tables of the walked path that the
//!     branch owns exclusively are changed in place; the first table that is shared
//!     with another version, and everything below it, is path-copied, and the branch
//!     keeps its one root reference. If the index fails, the branch is unchanged.
//!   * DEL: try `index.tryDeleteInPlace` first (consuming; mutates the branch's own
//!     `Root` when the whole root-to-entry path is exclusively owned). On
//!     `.ineligible`, fall back to `new = index.delete(old)`, then `release(old)`,
//!     then store `new`. If the index fails, the branch is left unchanged.
//!   * create branch: the new branch shares the source's root and `retain`s it.
//!   * delete branch: `release` its root and free its name.
//!
//! Single-threaded: callers must serialize access.

const std = @import("std");
const Allocator = std.mem.Allocator;
const index_mod = @import("index.zig");
const Branch = @import("branch.zig").Branch;

const Index = index_mod.Index;

const Engine = @This();

/// Name of the branch every engine starts with.
pub const default_branch = "main";

pub const Error = error{
    BranchNotFound,
    BranchAlreadyExists,
} || Allocator.Error;

gpa: Allocator,
index: *Index,
/// Keyed by branch name; `Branch.name` is the same allocation as the key.
branches: std.StringHashMapUnmanaged(Branch),

/// Creates an engine with one empty branch named `default_branch`.
pub fn init(gpa: Allocator) Allocator.Error!Engine {
    var engine: Engine = .{
        .gpa = gpa,
        .index = try Index.create(gpa),
        .branches = .empty,
    };
    // From here on `engine` owns the index; do not also `index.deinit()`.
    errdefer engine.deinit();

    const name = try gpa.dupe(u8, default_branch);
    errdefer gpa.free(name);
    const root = engine.index.emptyRoot();
    errdefer engine.index.release(root);
    try engine.branches.putNoClobber(gpa, name, .{ .name = name, .root = root });
    return engine;
}

/// Releases every branch and the whole index. All values returned by `get` become
/// invalid.
pub fn deinit(self: *Engine) void {
    var it = self.branches.valueIterator();
    while (it.next()) |branch| {
        self.index.release(branch.root);
        self.gpa.free(branch.name);
    }
    self.branches.deinit(self.gpa);
    self.index.deinit();
    self.* = undefined;
}

// --- branch lifecycle ------------------------------------------------------------

/// Creates branch `name` with exactly the contents of branch `from`. O(1) in the
/// size of the data: it copies metadata and retains the source's root.
pub fn createBranch(self: *Engine, name: []const u8, from: []const u8) Error!void {
    const source = self.branches.get(from) orelse return error.BranchNotFound;
    if (self.branches.contains(name)) return error.BranchAlreadyExists;

    const owned_name = try self.gpa.dupe(u8, name);
    errdefer self.gpa.free(owned_name);
    try self.branches.putNoClobber(self.gpa, owned_name, .{ .name = owned_name, .root = source.root });
    self.index.retain(source.root);
}

/// Deletes branch `name`, releasing its reference to its root. Other branches are
/// unaffected, including ones created from it or that it was created from.
pub fn deleteBranch(self: *Engine, name: []const u8) Error!void {
    const removed = self.branches.fetchRemove(name) orelse return error.BranchNotFound;
    self.index.release(removed.value.root);
    self.gpa.free(removed.value.name);
}

pub fn hasBranch(self: *const Engine, name: []const u8) bool {
    return self.branches.contains(name);
}

pub fn branchCount(self: *const Engine) usize {
    return self.branches.count();
}

// --- key-value commands ----------------------------------------------------------

/// GET. The returned slice stays valid until the next write to this branch, the
/// deletion of the branch, or `deinit`.
pub fn get(self: *const Engine, branch: []const u8, key: []const u8) Error!?[]const u8 {
    const b = self.branches.get(branch) orelse return error.BranchNotFound;
    return self.index.get(b.root, key);
}

/// SET. Key and value are copied. If this fails, the branch is unchanged.
///
/// One walk and one hash (see `Index.setConsuming`). When the branch uniquely owns the
/// whole path walked for the key, an existing key is replaced and a new key is added in
/// place. When the walk meets a table that another version also holds, the tables above
/// it (all exclusively owned) are still changed in place and only the shared suffix is
/// path-copied. The branch keeps its one root reference throughout and `Index` updates
/// the stored `Root`; the persistent `set` and a `release` of the old root are no
/// longer involved.
pub fn set(self: *Engine, branch: []const u8, key: []const u8, value: []const u8) Error!void {
    const b = self.branches.getPtr(branch) orelse return error.BranchNotFound;
    _ = try self.index.setConsuming(&b.root, key, value);
}

/// DEL. Returns whether the key existed. If this fails, the branch is unchanged.
///
/// When the branch uniquely owns the root-to-entry path the entry is removed in place
/// (see `Index.tryDeleteInPlace`, which also updates `b.root`). Otherwise the
/// persistent `delete` runs and the old root is released as before. `Index.delete`
/// itself is unchanged.
pub fn del(self: *Engine, branch: []const u8, key: []const u8) Error!bool {
    const b = self.branches.getPtr(branch) orelse return error.BranchNotFound;
    switch (try self.index.tryDeleteInPlace(&b.root, key)) {
        .removed => return true,
        .absent => return false,
        .ineligible => {},
    }
    // An absent key yields the same version again (with an extra reference), so
    // the key counts tell whether anything was removed.
    const new_root = try self.index.delete(b.root, key);
    const existed = new_root.len != b.root.len;
    self.index.release(b.root);
    b.root = new_root;
    return existed;
}

/// EXISTS for a single key.
pub fn exists(self: *const Engine, branch: []const u8, key: []const u8) Error!bool {
    return (try self.get(branch, key)) != null;
}

/// Memory and sharing statistics over the roots of all branches: how much is
/// reachable, and how much of it several branches share. See `Index.Census`.
pub fn census(self: *const Engine) Allocator.Error!Index.Census {
    const roots = try self.collectRoots();
    defer self.gpa.free(roots);
    return self.index.census(roots);
}

/// Verifies the index against the branches' roots: every reference count equals the
/// number of references found, and every allocated byte is reachable from some
/// branch (no leaks). For tests; see `Index.checkRefcounts`.
pub fn checkIndex(self: *const Engine) Index.CheckError!void {
    const roots = try self.collectRoots();
    defer self.gpa.free(roots);
    return self.index.checkRefcounts(roots);
}

/// One root per branch (caller frees the slice).
fn collectRoots(self: *const Engine) Allocator.Error![]index_mod.Root {
    const roots = try self.gpa.alloc(index_mod.Root, self.branches.count());
    var it = self.branches.valueIterator();
    var i: usize = 0;
    while (it.next()) |branch| : (i += 1) roots[i] = branch.root;
    return roots;
}

/// Number of keys in the branch (DBSIZE).
pub fn dbsize(self: *const Engine, branch: []const u8) Error!usize {
    const b = self.branches.get(branch) orelse return error.BranchNotFound;
    return self.index.len(b.root);
}
