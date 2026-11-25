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

/// Cumulative counters. Nothing here goes down when data is superseded or deleted
/// (see L1 in LIMITATIONS.md), so these measure what was allocated, not what is live.
/// For the live size use `census`.
pub const Stats = struct {
    /// Allocations made by libhamt itself: version handles, root anchors, tables.
    hamt_allocs: usize = 0,
    hamt_bytes: usize = 0,
    /// Bytes requested for the key and value copies made by `set`: the two small
    /// record structs plus the byte data. Not included in `hamt_bytes`.
    record_bytes: usize = 0,
    /// Root references handed out: `emptyRoot`, `set`, `delete` and `retain`.
    root_refs_acquired: usize = 0,
    /// Root references given back via `release`.
    root_refs_released: usize = 0,

    /// References handed out and not yet released. Zero when every owner has
    /// released what it holds.
    pub fn liveRootRefs(s: Stats) usize {
        return s.root_refs_acquired - s.root_refs_released;
    }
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

/// The root of the empty index. The caller owns one reference (see `release`).
pub fn emptyRoot(self: *HamtIndex) Root {
    self.stats.root_refs_acquired += 1;
    return self.empty;
}

/// Adds a reference to `root` for a new owner (for example a new branch sharing
/// the same version). Every reference must eventually be given back with `release`.
pub fn retain(self: *HamtIndex, root: Root) void {
    _ = root;
    self.stats.root_refs_acquired += 1;
}

/// Gives back one reference to `root`. The caller must not use `root` afterwards
/// unless it holds another reference.
///
/// Under the arena strategy this only does bookkeeping: nothing is freed, because
/// libhamt cannot tell which tables other versions still share. A future reclamation
/// scheme (refcounting, mark-and-sweep) plugs in here without changing callers.
pub fn release(self: *HamtIndex, root: Root) void {
    _ = root;
    std.debug.assert(self.stats.root_refs_released < self.stats.root_refs_acquired);
    self.stats.root_refs_released += 1;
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

/// Returns a new root equal to `root` with `key` set to `value`. `root` is unchanged
/// and still owned by the caller; the returned root is a new reference owned by the
/// caller. Key and value bytes are copied.
pub fn set(self: *HamtIndex, root: Root, key: []const u8, value: []const u8) Allocator.Error!Root {
    const arena = self.arena.allocator();

    const stored_key = try arena.create(Key);
    stored_key.* = .{ .bytes = try arena.dupe(u8, key) };
    const stored_value = try arena.create(Value);
    stored_value.* = .{ .bytes = try arena.dupe(u8, value) };
    self.stats.record_bytes += @sizeOf(Key) + key.len + @sizeOf(Value) + value.len;

    const new = c.hamt_pset(asHamt(root), stored_key, stored_value) orelse unreachable;
    self.stats.root_refs_acquired += 1;
    return .{ .handle = new };
}

/// Returns a new root equal to `root` without `key`. `root` is unchanged and still
/// owned by the caller; the returned root is a new reference owned by the caller.
/// If `key` is absent, no version is created: the returned root is `root` itself,
/// with an extra reference.
pub fn delete(self: *HamtIndex, root: Root, key: []const u8) Root {
    if (self.get(root, key) == null) {
        self.retain(root);
        return root;
    }

    var lookup: Key = .{ .bytes = key };
    const new = c.hamt_premove(asHamt(root), &lookup) orelse unreachable;
    self.stats.root_refs_acquired += 1;
    return .{ .handle = new };
}

// --- memory and sharing statistics -------------------------------------------------

/// Total bytes the arena has obtained from the backing allocator, including unused
/// slack in its last block. This is the real memory cost of the index.
pub fn arenaCapacity(self: *const HamtIndex) usize {
    return self.arena.queryCapacity();
}

/// What is reachable from a set of roots, measured by walking the tables. Sizes are
/// requested bytes (allocator rounding and the arena slack are not included).
pub const Census = struct {
    /// Roots passed in (repeats counted) and the distinct versions among them.
    roots: usize = 0,
    distinct_roots: usize = 0,
    /// Distinct tables and table rows reachable from any root. A table shared by
    /// several roots is counted once.
    tables: usize = 0,
    rows: usize = 0,
    /// What the same roots would need if each had a private copy: every root's
    /// reachable tables counted for that root alone.
    unshared_tables: usize = 0,
    unshared_rows: usize = 0,
    /// Distinct key and value records reachable, and their requested bytes.
    keys: usize = 0,
    values: usize = 0,
    record_bytes: usize = 0,
    /// Bytes of the distinct tables, and of the distinct root handles with anchors.
    table_bytes: usize = 0,
    root_bytes: usize = 0,

    /// Estimated size of everything reachable from the roots.
    pub fn liveBytes(self: Census) usize {
        return self.table_bytes + self.root_bytes + self.record_bytes;
    }

    /// Table rows that more than one root reaches through the same table.
    pub fn sharedRows(self: Census) usize {
        return self.unshared_rows - self.rows;
    }
};

const Set = std.AutoHashMapUnmanaged(*const anyopaque, void);

const Walker = struct {
    gpa: Allocator,
    census: *Census,
    seen_in_root: Set = .empty,
    seen_overall: Set = .empty,
    keys: Set = .empty,
    values: Set = .empty,
    out_of_memory: bool = false,

    fn deinit(w: *Walker) void {
        w.seen_in_root.deinit(w.gpa);
        w.seen_overall.deinit(w.gpa);
        w.keys.deinit(w.gpa);
        w.values.deinit(w.gpa);
    }
};

/// Walks every table reachable from `roots` (read-only) and reports sizes and how
/// much is shared. O(total rows x roots): meant for tests, reports and a future
/// mark phase, not for the hot path.
pub fn census(self: *const HamtIndex, roots: []const Root) Allocator.Error!Census {
    var result: Census = .{ .roots = roots.len };
    var walker: Walker = .{ .gpa = self.gpa, .census = &result };
    defer walker.deinit();
    var distinct: Set = .empty;
    defer distinct.deinit(self.gpa);

    const node_size = c.ramus_hamt_node_size();
    for (roots) |root| {
        const entry = try distinct.getOrPut(self.gpa, root.handle);
        if (!entry.found_existing) {
            result.distinct_roots += 1;
            result.root_bytes += c.ramus_hamt_handle_size() + node_size;
        }
        walker.seen_in_root.clearRetainingCapacity();
        c.ramus_hamt_walk(asHamt(root), visitTable, visitLeaf, &walker);
        if (walker.out_of_memory) return error.OutOfMemory;
    }
    result.table_bytes = result.rows * node_size;
    return result;
}

fn visitTable(table: ?*const anyopaque, n_rows: usize, ctx: ?*anyopaque) callconv(.c) c_int {
    const w: *Walker = @ptrCast(@alignCast(ctx.?));
    const in_root = w.seen_in_root.getOrPut(w.gpa, table.?) catch {
        w.out_of_memory = true;
        return 0;
    };
    if (in_root.found_existing) return 0;
    w.census.unshared_tables += 1;
    w.census.unshared_rows += n_rows;

    const overall = w.seen_overall.getOrPut(w.gpa, table.?) catch {
        w.out_of_memory = true;
        return 0;
    };
    if (!overall.found_existing) {
        w.census.tables += 1;
        w.census.rows += n_rows;
    }
    // Always descend into a table new to this root, even if another root already
    // reached it: the per-root totals above need the full subtree.
    return 1;
}

fn visitLeaf(key: ?*const anyopaque, value: ?*const anyopaque, ctx: ?*anyopaque) callconv(.c) void {
    const w: *Walker = @ptrCast(@alignCast(ctx.?));
    const k = w.keys.getOrPut(w.gpa, key.?) catch {
        w.out_of_memory = true;
        return;
    };
    if (!k.found_existing) {
        const record: *const Key = @ptrCast(@alignCast(key.?));
        w.census.keys += 1;
        w.census.record_bytes += @sizeOf(Key) + record.bytes.len;
    }
    const v = w.values.getOrPut(w.gpa, value.?) catch {
        w.out_of_memory = true;
        return;
    };
    if (!v.found_existing) {
        const record: *const Value = @ptrCast(@alignCast(value.?));
        w.census.values += 1;
        w.census.record_bytes += @sizeOf(Value) + record.bytes.len;
    }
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
