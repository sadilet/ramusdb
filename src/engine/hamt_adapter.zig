//! Zig adapter around the vendored C library libhamt (experiment, not a permanent
//! dependency). This is the ONLY file that may use libhamt's API or know about its
//! quirks. Everything above it deals in `Root` values and byte slices.
//!
//! ## Persistence model
//! A `Root` is an immutable, complete version of the index. `set` and `delete` never
//! modify a root; they return a new one that shares all untouched tables with the old
//! one (path copying, `hamt_pset` / `hamt_premove`). Copying a root is copying a pointer.
//!
//! ## Memory model (strategy "A": tracking arena)
//! libhamt has no reference counting and `hamt_delete()` on one version frees tables
//! still shared with other versions, so it must never be called. Every allocation
//! libhamt makes (and every key/value we hand it) comes from one arena owned by the
//! `HamtIndex`, libhamt's `free` is a deliberate no-op, and everything is released at
//! once in `deinit`. Consequences:
//!   * Nothing is ever freed while a root might still reference it (safe).
//!   * Superseded versions and deleted data are NOT reclaimed until `deinit`; memory
//!     grows with the number of writes. See README "Memory management".
//!   * `stats` counts libhamt's allocations so structural sharing can be measured.
//!
//! ## libhamt quirks handled here
//!   * Value pointers carry a tag in their low bits: values are 8-aligned records and
//!     can never be NULL, so empty values work.
//!   * Keys are stored by pointer: each stored key is an arena copy; lookups use a
//!     stack key. Keys are `{ptr,len}` so they are binary safe (no `strlen`).
//!   * Removing a missing key can corrupt libhamt's `size`, so `delete` checks
//!     existence first and returns the same root when the key is absent.
//!   * libhamt does not check allocation failure; an arena OOM inside libhamt panics
//!     with a clear message instead of dereferencing NULL.
//!   * Not safe with adversarial keys that share >= 30 hash bits across 3+ keys
//!     (upstream bug in `insert_table`; keys can be lost).

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("hamt_c");

const HamtIndex = @This();

/// A complete, immutable version of the index. Cheap to copy (one pointer).
/// Only this module interprets `handle`.
pub const Root = struct {
    handle: *const anyopaque,
};

/// Counters for allocations made by libhamt itself (version handles, root anchors,
/// tables). Key/value copies made by this adapter are not included.
pub const Stats = struct {
    hamt_allocs: usize = 0,
    hamt_bytes: usize = 0,
};

const Key = struct { bytes: []const u8 };
const Value = struct { bytes: []const u8 };

comptime {
    // libhamt tags the low bits of value pointers.
    std.debug.assert(@alignOf(Value) >= 4);
}

gpa: Allocator,
arena: std.heap.ArenaAllocator,
/// libhamt keeps a pointer to this struct, so `HamtIndex` must not move: it is
/// always heap allocated by `create`.
c_allocator: c.struct_hamt_allocator,
stats: Stats,
empty: Root,

/// Allocates an empty index. `gpa` backs the arena and the index itself.
pub fn create(gpa: Allocator) Allocator.Error!*HamtIndex {
    const self = try gpa.create(HamtIndex);
    errdefer gpa.destroy(self);

    self.* = .{
        .gpa = gpa,
        .arena = .init(gpa),
        .c_allocator = .{
            .malloc = cMalloc,
            .realloc = cRealloc,
            .free = cFree,
            .ctx = self,
        },
        .stats = .{},
        .empty = undefined,
    };

    const cfg: c.struct_hamt_config = .{
        .ator = &self.c_allocator,
        .key_cmp_fn = keyCompare,
        .key_hash_fn = keyHash,
    };
    const empty = c.hamt_create(&cfg) orelse unreachable; // OOM panics in cMalloc
    self.empty = .{ .handle = empty };
    return self;
}

/// Releases every version of the index at once. All `Root`s become invalid.
pub fn deinit(self: *HamtIndex) void {
    const gpa = self.gpa;
    self.arena.deinit();
    gpa.destroy(self);
}

/// The root of the empty index.
pub fn emptyRoot(self: *const HamtIndex) Root {
    return self.empty;
}

/// Number of keys in `root`. O(1).
pub fn len(self: *const HamtIndex, root: Root) usize {
    _ = self;
    return c.hamt_size(asHamt(root));
}

/// Returns the value for `key` in `root`, or null. The slice is valid until `deinit`.
pub fn get(self: *const HamtIndex, root: Root, key: []const u8) ?[]const u8 {
    _ = self;
    var lookup: Key = .{ .bytes = key };
    const found = c.hamt_get(asHamt(root), &lookup) orelse return null;
    const value: *const Value = @ptrCast(@alignCast(found));
    return value.bytes;
}

/// Returns a new root equal to `root` with `key` set to `value`. `root` is unchanged.
/// Key and value bytes are copied.
pub fn set(self: *HamtIndex, root: Root, key: []const u8, value: []const u8) Allocator.Error!Root {
    const arena = self.arena.allocator();

    const stored_key = try arena.create(Key);
    stored_key.* = .{ .bytes = try arena.dupe(u8, key) };
    const stored_value = try arena.create(Value);
    stored_value.* = .{ .bytes = try arena.dupe(u8, value) };

    const new = c.hamt_pset(asHamt(root), stored_key, stored_value) orelse unreachable;
    return .{ .handle = new };
}

/// Returns a new root equal to `root` without `key`. If `key` is absent, returns
/// `root` itself (no allocation). `root` is unchanged.
pub fn delete(self: *HamtIndex, root: Root, key: []const u8) Root {
    if (self.get(root, key) == null) return root;

    var lookup: Key = .{ .bytes = key };
    const new = c.hamt_premove(asHamt(root), &lookup) orelse unreachable;
    return .{ .handle = new };
}

fn asHamt(root: Root) *const c.struct_hamt {
    return @ptrCast(root.handle);
}

fn fromCtx(ctx: ?*anyopaque) *HamtIndex {
    return @ptrCast(@alignCast(ctx.?));
}

// --- callbacks handed to libhamt -------------------------------------------------

fn keyHash(key: ?*const anyopaque, gen: usize) callconv(.c) u32 {
    const k: *const Key = @ptrCast(@alignCast(key.?));
    // `gen` changes the hash for the same key, as libhamt requires on hash exhaustion.
    return @truncate(std.hash.Wyhash.hash(gen, k.bytes));
}

fn keyCompare(lhs: ?*const anyopaque, rhs: ?*const anyopaque) callconv(.c) c_int {
    const a: *const Key = @ptrCast(@alignCast(lhs.?));
    const b: *const Key = @ptrCast(@alignCast(rhs.?));
    return switch (std.mem.order(u8, a.bytes, b.bytes)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

fn allocate(self: *HamtIndex, size: usize) *anyopaque {
    const bytes = self.arena.allocator().alignedAlloc(u8, .@"16", size) catch
        @panic("RamusDB: out of memory inside libhamt (the C library cannot recover from allocation failure)");
    self.stats.hamt_allocs += 1;
    self.stats.hamt_bytes += size;
    return bytes.ptr;
}

fn cMalloc(size: c.ptrdiff_t, ctx: ?*anyopaque) callconv(.c) ?*anyopaque {
    return allocate(fromCtx(ctx), @intCast(size));
}

fn cRealloc(ptr: ?*anyopaque, old_size: c.ptrdiff_t, new_size: c.ptrdiff_t, ctx: ?*anyopaque) callconv(.c) ?*anyopaque {
    // libhamt declares realloc but does not call it; implemented for completeness.
    const new = allocate(fromCtx(ctx), @intCast(new_size));
    if (ptr) |old| {
        const n: usize = @intCast(@min(old_size, new_size));
        const dst: [*]u8 = @ptrCast(new);
        const src: [*]const u8 = @ptrCast(old);
        @memcpy(dst[0..n], src[0..n]);
    }
    return new;
}

/// Deliberately a no-op: libhamt frees tables that other versions still share, so
/// reclamation is only done wholesale by `deinit`.
fn cFree(ptr: ?*anyopaque, size: c.ptrdiff_t, ctx: ?*anyopaque) callconv(.c) void {
    _ = ptr;
    _ = size;
    _ = ctx;
}
