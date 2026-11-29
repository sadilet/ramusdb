//! Persistent, reference-counted hash array mapped trie (HAMT) in Zig. This replaces
//! the vendored C libhamt behind the `Index` abstraction (see `index.zig`).
//!
//! ## Structure
//! A 64-bit hash of the key is consumed 5 bits per level, so every table has up to 32
//! slots (level 12 only has 4 hash bits left, which is fine: it uses indices 0..15).
//!   * A table is `{refs: u32, bitmap: u32, slots[popcount(bitmap)]}`.
//!   * A slot is a tagged pointer: either an `Entry` (a key/value pair stored in ONE
//!     allocation: `{refs, key_len, value_len, key bytes, value bytes}`) or a child
//!     table. An entry is stored as high up as possible: it descends only when another
//!     entry needs the same slot.
//!   * After level 12 the hash is exhausted. Entries whose 64-bit hashes are equal end
//!     up in a *bucket*: a node at level 13 that stores its entries in a plain list
//!     (`bitmap` holds the count) and is searched linearly. Hash collisions therefore
//!     cost time, never correctness.
//!   * Canonical form: a table other than the root never consists of a single entry;
//!     such a table is replaced by its entry in the parent. Deleting keys thus gives
//!     back the same shape as never having inserted them.
//!
//! ## Persistence and reference counting
//! A `Root` is `{node, len}`: an immutable version, copyable by value. `set` and
//! `delete` never modify anything reachable from the old root. They copy the tables on
//! the path to the changed key (path copying) and share everything else: the new tables
//! hold an extra reference to every sibling table and entry they point at.
//!   * `refs` of a table counts the slots of other tables plus the owners (`Root`s)
//!     pointing at it. `refs` of an entry counts the slots pointing at it.
//!   * `release` drops an owner's reference; whatever reaches zero is freed, and
//!     freeing a table releases its slots in turn, so superseded versions are
//!     reclaimed immediately and exactly. There is no garbage collector and no arena.
//!   * Allocation failure is an ordinary `error.OutOfMemory`: on error nothing leaks,
//!     the old root is untouched and no reference count is left changed. The order of
//!     allocations inside each operation guarantees this (see `insertAt`).
//!
//! ## Costs
//! Reads touch no counters. A path-copying write on a path of depth d allocates d
//! tables, copies their slots and does one reference-count increment per copied slot
//! (up to 32 per level, on memory that may be cold); `release` of the old version does
//! the matching decrements. `setConsuming` (the engine's SET) avoids that for the part of the
//! path the writer owns exclusively: only the tables from the first shared one downward are
//! copied. An exclusive existing-key update via `tryUpdateInPlace`
//! allocates only the new entry. An exclusive delete via `tryDeleteInPlace` allocates at
//! most one table (none when a table collapses into its parent) and touches no sibling
//! reference count. `deleteConsuming` (the engine's DEL) does the same for an exclusive path
//! and, like `setConsuming`, copies only the tables from the first shared one downward
//! otherwise (none when the shared suffix collapses into a single entry). An exclusive insert of a new key via `trySetInPlace` /
//! `tryInsertInPlace` allocates the entry plus one table (a free slot or a bucket) or the
//! pair tables of a split, rebuilds only the terminal table and touches no sibling
//! reference count. Deleting a large branch frees everything only it owned in one call.
//!
//! Single-threaded: reference counts are plain integers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const TrieIndex = @This();

/// A complete, immutable version of the index. Cheap to copy; the engine keeps one
/// owned reference per branch (see `index.zig`). `node == null` is the empty index.
pub const Root = struct {
    node: ?*Node,
    len: usize,
};

pub const HashFn = *const fn (seed: u64, key: []const u8) u64;

pub const Options = struct {
    /// Mixed into every hash. Different seeds give different shapes, so a client
    /// cannot prepare keys that collide without knowing it.
    seed: u64 = 0,
    /// Replaceable so tests can force collisions. Must be deterministic.
    hash_fn: HashFn = defaultHash,
};

fn defaultHash(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key);
}

/// Allocation counters, exact and cumulative, plus root reference bookkeeping. Unlike
/// the arena-based predecessor these go down again: `liveBytes` is what is allocated
/// right now, and equals what is reachable from the live roots (checked by
/// `checkRefcounts`).
pub const Stats = struct {
    allocs: usize = 0,
    alloc_bytes: usize = 0,
    frees: usize = 0,
    freed_bytes: usize = 0,
    /// Root references handed out: `emptyRoot`, `set`, `delete` and `retain`.
    root_refs_acquired: usize = 0,
    /// Root references given back via `release`.
    root_refs_released: usize = 0,
    /// Successful in-place updates of an existing key (see `tryUpdateInPlace`).
    in_place_updates: usize = 0,
    /// `tryUpdateInPlace` returned ineligible (shared path or missing key).
    in_place_fallbacks: usize = 0,
    /// Successful in-place deletions of an existing key (see `tryDeleteInPlace`).
    in_place_deletes: usize = 0,
    /// `tryDeleteInPlace` proved the key absent along an exclusively owned path.
    in_place_delete_misses: usize = 0,
    /// DELs that met a shared table on the walked path: `tryDeleteInPlace` returned ineligible,
    /// or `deleteConsuming` (the engine's DEL) took a shared route (the shared suffix, or the whole
    /// path from a shared root table), hit or miss. `deleteConsuming` counts it only once the DEL
    /// has succeeded. Every DEL counted in `suffix_deletes` is also counted here.
    in_place_delete_fallbacks: usize = 0,
    /// Successful in-place insertions of a new key (see `trySetInPlace`).
    in_place_inserts: usize = 0,
    /// Writes of `setConsuming` that mutated an exclusively owned prefix of the path in
    /// place and path-copied only the shared suffix below it. Every such write is also
    /// counted in `in_place_fallbacks` (it was not fully in place); the writes whose root
    /// table was itself shared are in `in_place_fallbacks` only.
    suffix_writes: usize = 0,
    /// DELs of `deleteConsuming` that changed an exclusively owned prefix of the path in place and
    /// path-copied only the shared suffix below it (the counterpart of `suffix_writes`). DELs whose
    /// root table was itself shared, and misses, are in `in_place_delete_fallbacks` only.
    ///
    /// Appended last so that the offsets of the existing counters stay what they were. (The
    /// exclusive in-place UPDATE of `Engine.set` at 1M keys has a slow process-level mode, L87;
    /// the Phase 6.4b measurements in `bench/profile/results/phase64b-controls/` show it is not
    /// determined by the code: identical machine code ran in either mode.)
    suffix_deletes: usize = 0,

    pub fn liveBytes(s: Stats) usize {
        return s.alloc_bytes - s.freed_bytes;
    }

    pub fn liveAllocs(s: Stats) usize {
        return s.allocs - s.frees;
    }

    /// References handed out and not yet released.
    pub fn liveRootRefs(s: Stats) usize {
        return s.root_refs_acquired - s.root_refs_released;
    }
};

// --- layout --------------------------------------------------------------------------

/// Levels 0..12 are tables; level 13 means "hash exhausted": a bucket.
const bucket_level = 13;

/// A table is a header followed by `Slot`s, which are reached through an aligned
/// pointer, so the allocation must be aligned for `Slot`, not just for the header. (`.of(Node)`
/// is only 4: it worked because libc and the debug allocator round sizes up, and fails
/// on an allocator that honors only the requested alignment, e.g. an arena.)
const node_align: Alignment = .of(Slot);
/// An entry is a header and bytes; 4 is enough, and bit 0 of its address is the tag.
const entry_align: Alignment = .of(Entry);

/// Header of a table or bucket; the slots follow it in the same allocation.
const Node = extern struct {
    refs: u32,
    /// Table: bit i set = the slot for hash fragment i exists (slots are stored
    /// compactly, ordered by fragment). Bucket: number of entries.
    bits: u32,

    fn byteSize(n_slots: usize) usize {
        return @sizeOf(Node) + n_slots * @sizeOf(Slot);
    }

    fn slots(node: *Node, n_slots: usize) []Slot {
        const base: [*]Slot = @ptrCast(@alignCast(@as([*]u8, @ptrCast(node)) + @sizeOf(Node)));
        return base[0..n_slots];
    }

    fn slotCount(node: *const Node, level: u32) usize {
        return if (level >= bucket_level) node.bits else @popCount(node.bits);
    }
};

/// A key and its value in a single allocation.
const Entry = extern struct {
    refs: u32,
    key_len: u32,
    value_len: u32,

    fn byteSize(e: *const Entry) usize {
        return @sizeOf(Entry) + e.key_len + e.value_len;
    }

    fn key(e: *const Entry) []const u8 {
        const base: [*]const u8 = @ptrCast(e);
        return (base + @sizeOf(Entry))[0..e.key_len];
    }

    fn value(e: *const Entry) []const u8 {
        const base: [*]const u8 = @ptrCast(e);
        return (base + @sizeOf(Entry) + e.key_len)[0..e.value_len];
    }
};

/// Tagged pointer: low bit set = `*Entry`, clear = `*Node`. Entries are 4-aligned and
/// nodes 8-aligned, so bit 0 is free in both.
const Slot = extern struct {
    raw: usize,

    fn fromEntry(e: *Entry) Slot {
        return .{ .raw = @intFromPtr(e) | 1 };
    }

    fn fromNode(n: *Node) Slot {
        return .{ .raw = @intFromPtr(n) };
    }

    fn isEntry(s: Slot) bool {
        return s.raw & 1 != 0;
    }

    fn entry(s: Slot) *Entry {
        std.debug.assert(s.isEntry());
        return @ptrFromInt(s.raw & ~@as(usize, 1));
    }

    fn node(s: Slot) *Node {
        std.debug.assert(!s.isEntry());
        return @ptrFromInt(s.raw);
    }
};

/// The 5 hash bits that select the slot at `level` (0..12).
fn fragment(h: u64, level: u32) u5 {
    std.debug.assert(level < bucket_level);
    return @truncate(h >> @as(u6, @intCast(level * 5)));
}

fn refOverflow() noreturn {
    @panic("RamusDB: reference count overflow");
}

fn retainNode(node: *Node) void {
    node.refs = std.math.add(u32, node.refs, 1) catch refOverflow();
}

fn retainEntry(entry: *Entry) void {
    entry.refs = std.math.add(u32, entry.refs, 1) catch refOverflow();
}

fn retainSlot(slot: Slot) void {
    if (slot.isEntry()) retainEntry(slot.entry()) else retainNode(slot.node());
}

/// Copies `src` into `dst`, taking a reference to every slot copied.
fn copyRetain(dst: []Slot, src: []const Slot) void {
    std.debug.assert(dst.len == src.len);
    for (dst, src) |*d, s| {
        retainSlot(s);
        d.* = s;
    }
}

// --- index -----------------------------------------------------------------------------

gpa: Allocator,
seed: u64,
hash_fn: HashFn,
stats: Stats,

pub fn create(gpa: Allocator) Allocator.Error!*TrieIndex {
    return createWithOptions(gpa, .{});
}

pub fn createWithOptions(gpa: Allocator, options: Options) Allocator.Error!*TrieIndex {
    const self = try gpa.create(TrieIndex);
    self.* = .{
        .gpa = gpa,
        .seed = options.seed,
        .hash_fn = options.hash_fn,
        .stats = .{},
    };
    return self;
}

/// Frees the index. Every root must have been released first: this asserts that
/// nothing is left allocated (a leak check that works in every allocator).
pub fn deinit(self: *TrieIndex) void {
    std.debug.assert(self.stats.liveRootRefs() == 0);
    std.debug.assert(self.stats.liveBytes() == 0);
    const gpa = self.gpa;
    gpa.destroy(self);
}

/// The empty index. The caller owns one reference (see `release`). Allocates nothing.
pub fn emptyRoot(self: *TrieIndex) Root {
    self.stats.root_refs_acquired += 1;
    return .{ .node = null, .len = 0 };
}

/// Adds a reference to `root` for a new owner (for example a new branch sharing the
/// same version). O(1). Every reference must be given back with `release`.
pub fn retain(self: *TrieIndex, root: Root) void {
    if (root.node) |node| retainNode(node);
    self.stats.root_refs_acquired += 1;
}

/// Gives back one reference to `root`. Everything that no other version shares is
/// freed now; the caller must not use `root` (or slices read from it) afterwards
/// unless it holds another reference to the same version.
pub fn release(self: *TrieIndex, root: Root) void {
    std.debug.assert(self.stats.root_refs_released < self.stats.root_refs_acquired);
    self.stats.root_refs_released += 1;
    if (root.node) |node| self.releaseNode(node, 0);
}

/// True if both roots are the very same version (same table). Cheap; for tests.
pub fn sameVersion(a: Root, b: Root) bool {
    return a.node == b.node;
}

/// Number of keys in `root`. O(1).
pub fn len(self: *const TrieIndex, root: Root) usize {
    _ = self;
    return root.len;
}

/// Returns the value for `key` in `root`, or null. The slice stays valid while the
/// caller holds a reference to `root`.
pub fn get(self: *const TrieIndex, root: Root, key: []const u8) ?[]const u8 {
    var node = root.node orelse return null;
    const h = self.hash_fn(self.seed, key);
    var level: u32 = 0;
    while (true) {
        if (level >= bucket_level) {
            for (node.slots(node.bits)) |slot| {
                const e = slot.entry();
                if (std.mem.eql(u8, e.key(), key)) return e.value();
            }
            return null;
        }
        const bit = @as(u32, 1) << fragment(h, level);
        if (node.bits & bit == 0) return null;
        const slot = node.slots(@popCount(node.bits))[@popCount(node.bits & (bit - 1))];
        if (slot.isEntry()) {
            const e = slot.entry();
            return if (std.mem.eql(u8, e.key(), key)) e.value() else null;
        }
        node = slot.node();
        level += 1;
    }
}

/// Returns a new root equal to `root` with `key` set to `value`. `root` is unchanged
/// and still owned by the caller; the returned root is a new reference owned by the
/// caller. Key and value bytes are copied. On error nothing has changed.
///
/// Always path-copies. For a consuming update of a uniquely owned root (the engine's
/// branch write), see `tryUpdateInPlace`.
pub fn set(self: *TrieIndex, root: Root, key: []const u8, value: []const u8) Allocator.Error!Root {
    const entry = try self.newEntry(key, value);
    // `insertAt` does not consume `entry` when it fails.
    errdefer self.freeEntry(entry);

    var added = false;
    const node = try self.insertAt(root.node, 0, self.hash_fn(self.seed, key), entry, &added);
    self.stats.root_refs_acquired += 1;
    return .{ .node = node, .len = root.len + @intFromBool(added) };
}

/// Result of `tryUpdateInPlace`.
pub const InPlaceResult = enum {
    /// Path was exclusively owned and the existing key was replaced in place.
    /// The caller's `Root` still owns the (same) version; its contents now include
    /// the new value. No new root reference was acquired.
    done,
    /// Not eligible: missing key, empty root, or some node on the path has `refs > 1`.
    /// The tree is untouched; the caller should fall back to `set` (path-copy).
    ineligible,
};

/// Shape-preserving in-place replacement of an existing key, allowed only when every
/// table/bucket from the root down to the entry's parent has `refs == 1`.
///
/// Why this is not folded into `set`: `set`'s contract keeps the input `Root` as an
/// unchanged snapshot of the old version. A uniquely owned node (`refs == 1`) is
/// exactly the node that input `Root` points at, so mutating it would change what the
/// caller's still-held handle observes. In-place is only sound for a *consuming*
/// write, where the caller abandons observing the pre-update contents through that
/// handle (the engine does: it only `release`s the old root after a successful write).
///
/// Ownership criterion (checked top-down, not from the leaf alone):
///   * `Node.refs` counts parent slots pointing at the node; for the root table it
///     also counts every live `Root` that holds it (`retain` / `emptyRoot` / `set` /
///     `delete`).
///   * `refs == 1` on the root means exactly one `Root` holder — this caller.
///   * `refs == 1` on each child on the path means exactly one parent slot points at
///     it. Combined with an exclusive parent, no other version can reach that child.
///   * The entry's own `refs` is irrelevant for eligibility: the slot is replaced and
///     the old entry is `release`d (freed only if nothing else holds it).
///
/// Failure atomicity: the new entry is allocated before any slot is written. On
/// `error.OutOfMemory` the tree is unchanged and the caller's root is still valid.
pub fn tryUpdateInPlace(self: *TrieIndex, root: Root, key: []const u8, value: []const u8) Allocator.Error!InPlaceResult {
    const root_node = root.node orelse {
        self.stats.in_place_fallbacks += 1;
        return .ineligible;
    };
    if (root_node.refs != 1) {
        self.stats.in_place_fallbacks += 1;
        return .ineligible;
    }

    const h = self.hash_fn(self.seed, key);
    var node = root_node;
    var level: u32 = 0;
    while (true) {
        if (level >= bucket_level) {
            const n = node.bits;
            const slots = node.slots(n);
            for (slots, 0..) |slot, i| {
                const old_entry = slot.entry();
                if (!std.mem.eql(u8, old_entry.key(), key)) continue;
                // Eligible: exclusive bucket, existing key. Allocate before mutate.
                const new_entry = try self.newEntry(key, value);
                slots[i] = .fromEntry(new_entry);
                self.releaseEntry(old_entry);
                self.stats.in_place_updates += 1;
                return .done;
            }
            self.stats.in_place_fallbacks += 1;
            return .ineligible;
        }

        const bit = @as(u32, 1) << fragment(h, level);
        if (node.bits & bit == 0) {
            self.stats.in_place_fallbacks += 1;
            return .ineligible;
        }
        const n: usize = @popCount(node.bits);
        const pos: usize = @popCount(node.bits & (bit - 1));
        const slots = node.slots(n);
        const existing = slots[pos];

        if (existing.isEntry()) {
            const old_entry = existing.entry();
            if (!std.mem.eql(u8, old_entry.key(), key)) {
                // Different key in this slot: needs a structural split → COW.
                self.stats.in_place_fallbacks += 1;
                return .ineligible;
            }
            const new_entry = try self.newEntry(key, value);
            slots[pos] = .fromEntry(new_entry);
            self.releaseEntry(old_entry);
            self.stats.in_place_updates += 1;
            return .done;
        }

        const child = existing.node();
        if (child.refs != 1) {
            self.stats.in_place_fallbacks += 1;
            return .ineligible;
        }
        node = child;
        level += 1;
    }
}

/// Result of `tryDeleteInPlace` and `deleteConsuming`.
pub const DeleteInPlaceResult = enum {
    /// The key existed and was removed. `root.node` and `root.len` were updated; no new root
    /// reference was acquired. (`tryDeleteInPlace`: the path was exclusively owned.)
    removed,
    /// The key is absent, established while walking an exclusively owned path (or the
    /// root is empty; `deleteConsuming`: also below a shared table). Nothing changed.
    absent,
    /// (`tryDeleteInPlace` only.) Some table on the walked path has `refs > 1`. The tree is
    /// untouched; the caller should fall back to `delete` (persistent) and `release` the old
    /// root, or use `deleteConsuming`.
    ineligible,
};

/// One table (or bucket) on the path walked by `tryDeleteInPlace`.
const PathStep = struct {
    node: *Node,
    /// Slot of the next step, or, at the last step, of the entry being removed.
    pos: usize,
    /// Number of slots (bucket: number of entries).
    n: usize,

    /// If removing the slot at `pos` leaves exactly one entry, and canonical form says
    /// that entry must move up into the parent, returns it. Never at the root.
    fn collapsesTo(step: PathStep, level: u32) ?*Entry {
        if (step.n != 2 or level == 0) return null;
        const sibling = step.node.slots(2)[1 - step.pos];
        return if (sibling.isEntry()) sibling.entry() else null;
    }
};

/// Consuming, ownership-aware removal of `key` from `root`, allowed only when every
/// table/bucket from the root down to the entry's table has `refs == 1`.
///
/// Like `tryUpdateInPlace` this is not part of the persistent API: it mutates the
/// version `root` points at, so it is sound only for a caller that abandons that
/// version (the engine's branch write). Unlike an update it changes shapes, so it
/// takes `*Root` and updates `node` (the root table may be replaced or vanish) and
/// `len`. The root keeps its one reference; no reference is acquired or released.
///
/// Ownership criterion: the same top-down `refs == 1` chain as `tryUpdateInPlace`. The
/// removed entry's own `refs` is irrelevant (other versions may still hold it); it is
/// released exactly once. A miss is only reported (`.absent`) along an exclusive path;
/// when a shared table is met first the result is `.ineligible`.
///
/// Structural effects, all matching what `delete` would build (canonical form):
///   * the entry's table has more than 2 slots, or 2 slots with a table sibling, or is
///     the root: replaced by a table with one slot less. Survivors are *moved* (the
///     old table is freed without releasing its slots);
///   * the table would be left with one entry (non-root; buckets with 2 entries
///     likewise): the table is freed and that entry moves up into the parent slot.
///     A parent that is then itself a non-root table with a single slot is freed
///     too and the entry moves further up, over any number of levels;
///   * the table held only the entry (or a chain that collapsed to nothing): it
///     vanishes and the parent loses the slot, with the same rules one level up;
///   * the root loses its last entry: `root.node = null`.
/// Only the topmost changed table can need memory, so at most ONE allocation is made.
///
/// Failure atomicity: the walk and the plan are read-only and that one allocation
/// happens before anything is written. On `error.OutOfMemory` the tree and `root` are
/// unchanged. The remaining steps cannot fail.
pub fn tryDeleteInPlace(self: *TrieIndex, root: *Root, key: []const u8) Allocator.Error!DeleteInPlaceResult {
    return self.deleteInPlace(root, key, .in_place_only);
}

/// Consuming, ownership-aware removal of `key` that never reports `.ineligible`: the engine's
/// DEL. The same walk and the same in-place removal as `tryDeleteInPlace` (one hash, one walk)
/// for a path the caller owns exclusively. The difference is what happens when the walk meets a
/// shared table (`refs > 1`), see `deleteBelowShared`:
///   * the shared table is below the root: the tables above it are exclusively owned by the
///     caller and stay in place. Only the shared suffix is rebuilt (the persistent `removeAt`
///     from the shared table down, with the same hash) and stored into the exclusive parent's
///     slot; when the suffix collapses to a single entry (canonical form) that entry is stored
///     instead, into the first exclusive ancestor that keeps it, and the exclusive one-slot
///     tables it climbs over are freed. The parent's reference to the replaced shared table is
///     dropped (it cannot reach zero: the table is shared). The exclusive tables are not
///     copied, their siblings are not retained and old versions of them are never released;
///   * the shared table is the root table: the persistent path copy of the whole path replaces
///     the root, and the old root table is released, as `delete` followed by `release` of the
///     old root does (without taking and dropping a root reference around it).
/// A miss below a shared table is `.absent` with nothing changed and nothing allocated.
///
/// Soundness: only tables with `refs == 1` all the way from the root are written, the criterion
/// of `tryDeleteInPlace`; everything from the shared table down is the unchanged persistent
/// code, which leaves the old shared tables to their other holders. Same single-holder
/// assumption on `root` as `tryDeleteInPlace` (L63a).
///
/// Failure atomicity: on the shared routes the only fallible step is `removeAt`, which runs
/// before anything is written and frees what it built when it fails; the statistics are
/// updated only after it succeeded. On `error.OutOfMemory` the tree, `root`, every reference
/// count and every counter are unchanged.
pub fn deleteConsuming(self: *TrieIndex, root: *Root, key: []const u8) Allocator.Error!DeleteInPlaceResult {
    return self.deleteInPlace(root, key, .consume);
}

const DeleteMode = enum { in_place_only, consume };

/// Shared body of `tryDeleteInPlace` and `deleteConsuming`; see there. `mode` is comptime, so
/// `tryDeleteInPlace` cannot reach `deleteBelowShared`.
fn deleteInPlace(self: *TrieIndex, root: *Root, key: []const u8, comptime mode: DeleteMode) Allocator.Error!DeleteInPlaceResult {
    const root_node = root.node orelse {
        self.stats.in_place_delete_misses += 1;
        return .absent;
    };
    const h = self.hash_fn(self.seed, key);

    // Phase 1 (read-only): walk down, proving ownership of every table on the way.
    var path: [bucket_level + 1]PathStep = undefined;
    var node = root_node;
    var level: u32 = 0;
    const leaf: u32 = walk: while (true) {
        if (node.refs != 1) {
            // `path[0..level]` are the exclusively owned tables above `node`.
            if (mode == .consume) return self.deleteBelowShared(root, key, h, &path, node, level);
            self.stats.in_place_delete_fallbacks += 1;
            return .ineligible;
        }
        if (level >= bucket_level) {
            const n: usize = node.bits;
            for (node.slots(n), 0..) |slot, i| {
                if (!std.mem.eql(u8, slot.entry().key(), key)) continue;
                path[level] = .{ .node = node, .pos = i, .n = n };
                break :walk level;
            }
            self.stats.in_place_delete_misses += 1;
            return .absent;
        }

        const bit = @as(u32, 1) << fragment(h, level);
        if (node.bits & bit == 0) {
            self.stats.in_place_delete_misses += 1;
            return .absent;
        }
        const n: usize = @popCount(node.bits);
        const pos: usize = @popCount(node.bits & (bit - 1));
        path[level] = .{ .node = node, .pos = pos, .n = n };
        const slot = node.slots(n)[pos];
        if (slot.isEntry()) {
            if (std.mem.eql(u8, slot.entry().key(), key)) break :walk level;
            self.stats.in_place_delete_misses += 1;
            return .absent;
        }
        node = slot.node();
        level += 1;
    };

    // Phase 2 (read-only): decide how far the change reaches. `top` ends up as the
    // level of the topmost table that is rewritten; levels below it disappear.
    const Plan = enum { empty, entry, shrink, replace };
    var survivor: *Entry = undefined;
    var plan: Plan = .shrink;
    if (path[leaf].n == 1) {
        plan = .empty;
    } else if (path[leaf].collapsesTo(leaf)) |e| {
        survivor = e;
        plan = .entry;
    }
    var top: u32 = leaf;
    climb: while (true) {
        switch (plan) {
            .shrink, .replace => break :climb,
            .empty => {
                if (top == 0) break :climb; // the root itself is left empty
                top -= 1;
                if (path[top].n == 1) continue :climb;
                if (path[top].collapsesTo(top)) |e| {
                    survivor = e;
                    plan = .entry;
                } else {
                    plan = .shrink;
                }
            },
            .entry => {
                std.debug.assert(top > 0); // an entry only collapses upwards from level > 0
                top -= 1;
                if (!(path[top].n == 1 and top > 0)) plan = .replace;
            },
        }
    }

    // Phase 3: the only fallible step. Nothing has been written yet.
    var new_node: *Node = undefined;
    if (plan == .shrink) new_node = try self.allocNode(path[top].n - 1);

    // Phase 4 (infallible): move ownership, then free what is gone.
    const leaf_step = path[leaf];
    const removed = leaf_step.node.slots(leaf_step.n)[leaf_step.pos].entry();
    var first_gone: u32 = top + 1;
    switch (plan) {
        .shrink => {
            const step = path[top];
            const src = step.node.slots(step.n);
            const dst = new_node.slots(step.n - 1);
            new_node.bits = if (top >= bucket_level)
                @intCast(step.n - 1)
            else
                step.node.bits & ~(@as(u32, 1) << fragment(h, top));
            @memcpy(dst[0..step.pos], src[0..step.pos]);
            @memcpy(dst[step.pos..], src[step.pos + 1 ..]);
            if (top == 0) {
                root.node = new_node;
            } else {
                path[top - 1].node.slots(path[top - 1].n)[path[top - 1].pos] = .fromNode(new_node);
            }
            self.freeNode(step.node, step.n); // slots were moved, not released
        },
        .replace => path[top].node.slots(path[top].n)[path[top].pos] = .fromEntry(survivor),
        .empty => {
            root.node = null;
            first_gone = 0;
        },
        .entry => unreachable,
    }
    for (first_gone..leaf + 1) |lvl| self.freeNode(path[lvl].node, path[lvl].n);

    self.releaseEntry(removed);
    root.len -= 1;
    self.stats.in_place_deletes += 1;
    return .removed;
}

/// The shared step of `deleteConsuming`: `shared` (`refs > 1`, at `level`) is the first table of
/// the walked path that somebody else also holds; `path[0..level]` are the tables above it, all
/// exclusively owned (proven by the walk), each with `pos` naming the slot taken on the way down.
///
/// `removeAt` builds the new suffix (it allocates a table per rebuilt level, retains the siblings
/// it copies, and on failure frees everything and takes no reference) before anything is written;
/// what follows cannot fail. Its result is applied to the exclusive prefix:
///   * `.not_found`: nothing to do;
///   * `.node`: stored into the parent's slot;
///   * `.entry`: the suffix collapsed to one entry, borrowed from `shared`. The slot that stores it
///     takes a reference first. Canonical form moves it over every exclusive non-root one-slot
///     ancestor (each is left with nothing else) into the first ancestor that keeps it (the root
///     always does); the tables climbed over are freed without releasing their single slot, which
///     is the one leading to `shared`;
///   * `.empty`: cannot happen below the root of a canonical tree (a non-root subtree holds at least
///     two entries). Nothing has been written or allocated at that point, so it is handed to the
///     whole-path route, which handles any shape exactly as `delete` + `release` would.
/// Then the parent's reference to `shared` is dropped: `shared` keeps its other holders, so this only
/// decrements.
///
/// `noinline`: keeps the exclusive in-place path of `deleteInPlace(.consume)` as lean as
/// `tryDeleteInPlace`, as for `setBelowShared` (L87).
noinline fn deleteBelowShared(self: *TrieIndex, root: *Root, key: []const u8, h: u64, path: *const [bucket_level + 1]PathStep, shared: *Node, level: u32) Allocator.Error!DeleteInPlaceResult {
    std.debug.assert(shared.refs >= 2);
    if (level == 0) return self.deleteWholePath(root, key, h);
    switch (try self.removeAt(shared, level, h, key)) {
        .not_found => {
            self.stats.in_place_delete_fallbacks += 1;
            return .absent;
        },
        .empty => return self.deleteWholePath(root, key, h),
        .node => |new| {
            const p = path[level - 1];
            p.node.slots(p.n)[p.pos] = .fromNode(new);
        },
        .entry => |e| {
            retainEntry(e);
            var top: u32 = level - 1;
            while (top > 0 and path[top].n == 1) top -= 1;
            path[top].node.slots(path[top].n)[path[top].pos] = .fromEntry(e);
            for (top + 1..level) |lvl| self.freeNode(path[lvl].node, path[lvl].n);
        },
    }
    self.releaseNode(shared, level); // shared: this only decrements, it never frees
    root.len -= 1;
    self.stats.in_place_delete_fallbacks += 1;
    self.stats.suffix_deletes += 1;
    return .removed;
}

/// The whole-path route of `deleteConsuming`: the persistent removal from the root table down,
/// then the old root table is released. Exactly what `delete` followed by `release` of the old root
/// builds and frees, without acquiring and releasing a root reference around it (as for SET, L86).
/// Used when the root table is shared (the release only decrements it) and for the non-canonical
/// `.empty` case of `deleteBelowShared` (the root is exclusive, so the release frees the old path
/// down to the first shared table). Failure atomicity as `delete`: `removeAt` is the only fallible
/// step and runs first.
fn deleteWholePath(self: *TrieIndex, root: *Root, key: []const u8, h: u64) Allocator.Error!DeleteInPlaceResult {
    const old = root.node.?;
    switch (try self.removeAt(old, 0, h, key)) {
        .not_found => {
            self.stats.in_place_delete_fallbacks += 1;
            return .absent;
        },
        .empty => root.node = null,
        .node => |new| root.node = new,
        // Only returned for levels above the root.
        .entry => unreachable,
    }
    self.releaseNode(old, 0);
    root.len -= 1;
    self.stats.in_place_delete_fallbacks += 1;
    return .removed;
}

/// Result of `tryInsertInPlace` and `trySetInPlace`.
pub const SetInPlaceResult = enum {
    /// A new key was added to the exclusively owned version. `root.node` and `root.len`
    /// were updated; no new root reference was acquired.
    inserted,
    /// (`trySetInPlace` only.) The key existed on an exclusively owned path and its
    /// entry was replaced, as `tryUpdateInPlace` does.
    updated,
    /// (`tryInsertInPlace` only.) The key exists on an exclusively owned path; nothing
    /// was changed.
    exists,
    /// Some table on the walked path has `refs > 1`. The tree is untouched; the caller
    /// should fall back to `set` (persistent) and `release` the old root.
    ineligible,
};

/// Consuming, ownership-aware insertion of a NEW key; the in-place counterpart of
/// `set` for a key that is not there yet. Returns `.exists` (changing nothing) if the
/// key is already present on an exclusive path. Everything else is described at
/// `setInPlace`.
pub fn tryInsertInPlace(self: *TrieIndex, root: *Root, key: []const u8, value: []const u8) Allocator.Error!SetInPlaceResult {
    return self.setInPlace(root, key, value, .insert_only);
}

/// Consuming, ownership-aware write of `key`: replaces the entry of an existing key
/// (`.updated`, exactly what `tryUpdateInPlace` does) or adds a new key (`.inserted`).
/// One walk decides which, so a new key does not pay for a failed update probe first.
/// `Engine.set` calls `setConsuming`, which does the same walk but does not stop at a shared
/// table. Everything else is described at `setInPlace`.
pub fn trySetInPlace(self: *TrieIndex, root: *Root, key: []const u8, value: []const u8) Allocator.Error!SetInPlaceResult {
    return self.setInPlace(root, key, value, .upsert);
}

/// Consuming, ownership-aware write of `key` that never reports `.ineligible`: the
/// engine's SET. Like `trySetInPlace`, one walk and one hash decide everything, and a
/// path that the caller owns exclusively is changed in place exactly as there. The
/// difference is what happens when the walk meets a shared table (`refs > 1`):
///   * the shared table is the root table: the persistent path copy of the whole path
///     replaces the root (the root table cannot be changed in place), and the old root
///     table is released, as `set` followed by `release` of the old root does;
///   * otherwise the tables above it are exclusively owned by the caller and stay in
///     place. Only the shared suffix is path-copied (`insertAt` from the shared table
///     down, with the same hash), the result is stored into the exclusive parent's slot
///     and the parent's reference to the replaced shared table is dropped (it cannot
///     reach zero: the table is shared). The exclusive tables are not copied, their
///     siblings are not retained and the old versions of them are never released.
/// Returns `.inserted` for a new key and `.updated` for an existing one; never
/// `.ineligible` or `.exists`. Soundness and failure atomicity: see `setInPlace`; on
/// `error.OutOfMemory` the tree, `root` and every reference count are unchanged.
pub fn setConsuming(self: *TrieIndex, root: *Root, key: []const u8, value: []const u8) Allocator.Error!SetInPlaceResult {
    return self.setInPlace(root, key, value, .write);
}

const SetMode = enum { insert_only, upsert, write };

/// Where the walk of `setInPlace` ended.
const SetTerminal = enum {
    /// The slot for the key's fragment is free: the table gains a slot.
    free_slot,
    /// The slot holds a different entry: both go one level down (`makePair`).
    split,
    /// The slot or bucket entry holds this very key.
    found,
    /// Hash exhausted and the key is not in the bucket: the bucket gains an entry.
    bucket_append,
};

/// Shared body of `tryInsertInPlace` and `trySetInPlace`. Like `tryDeleteInPlace` it
/// is not part of the persistent API: it mutates the version `root` points at, so it
/// is sound only for a caller that abandons that version (the engine's branch write).
/// It takes `*Root` because the root table can be replaced (or appear, for an empty
/// version) and `len` changes. The root keeps its one reference; none is acquired.
///
/// Ownership criterion: the same top-down `refs == 1` chain as `tryDeleteInPlace`,
/// checked on every table down to and including the one that is changed (the root
/// table's `refs == 1` means this caller is its only `Root` holder; a child's means
/// exactly one parent slot points at it). The key's own entry `refs` is irrelevant. An
/// empty version is trivially exclusive. If a shared table is met first the result is
/// `.ineligible`, even if the key turns out to be absent further down; in `.write` mode
/// (`setConsuming`) it is handled by `setBelowShared` instead.
///
/// Structural cases, all producing exactly the shape the persistent `set` builds:
///   * free slot in the terminal table: ONE new table with one more slot replaces it in
///     its parent; the old slots are *moved* (the old table is freed without
///     releasing them), so no sibling reference count is touched;
///   * slot holds another entry: `makePair` builds the pair table (a chain of
///     one-slot tables while the hash fragments agree, a bucket when the hash is
///     exhausted) and the terminal table keeps its size: the slot is just overwritten.
///     The existing entry's reference moves from the old slot into the pair;
///   * hash-exhausted bucket without the key: one bucket with one more entry replaces
///     it (as for a free slot);
///   * empty version: the new one-slot table becomes the root.
/// Only the terminal table is ever replaced, never its ancestors.
///
/// Failure atomicity: the walk is read-only; the entry and every table are allocated
/// before anything is written, and a failure frees what was allocated. On
/// `error.OutOfMemory` the tree and `root` are unchanged. The remaining steps cannot
/// fail. At most 1 + 1 allocations (entry + table) for a free slot or bucket append,
/// 1 + k (entry + k pair tables) for a split, 1 for an update.
fn setInPlace(self: *TrieIndex, root: *Root, key: []const u8, value: []const u8, comptime mode: SetMode) Allocator.Error!SetInPlaceResult {
    const h = self.hash_fn(self.seed, key);

    const root_node = root.node orelse {
        // Empty version: the new table is the root.
        const entry = try self.newEntry(key, value);
        errdefer self.freeEntry(entry);
        const node = try self.allocNode(1);
        node.bits = @as(u32, 1) << fragment(h, 0);
        node.slots(1)[0] = .fromEntry(entry);
        root.node = node;
        root.len = 1;
        self.stats.in_place_inserts += 1;
        return .inserted;
    };

    // Phase 1 (read-only): walk down, proving ownership of every table on the way. Only the
    // terminal table (`last`) and its parent (`parent`, to swap in a rebuilt terminal table)
    // are needed afterwards, so just those two steps are kept.
    var parent: PathStep = undefined;
    var last: PathStep = undefined;
    var node = root_node;
    var level: u32 = 0;
    var terminal: SetTerminal = undefined;
    walk: while (true) {
        if (node.refs != 1) {
            self.stats.in_place_fallbacks += 1;
            if (mode == .write) {
                // `last` is the exclusively owned table whose slot points at `node`
                return self.setBelowShared(root, key, value, h, if (level == 0) null else last, node, level);
            }
            return .ineligible;
        }
        parent = last;
        if (level >= bucket_level) {
            const n: usize = node.bits;
            last = .{ .node = node, .pos = n, .n = n };
            terminal = .bucket_append;
            for (node.slots(n), 0..) |slot, i| {
                if (!std.mem.eql(u8, slot.entry().key(), key)) continue;
                last.pos = i;
                terminal = .found;
                break;
            }
            break :walk;
        }
        const bit = @as(u32, 1) << fragment(h, level);
        const n: usize = @popCount(node.bits);
        const pos: usize = @popCount(node.bits & (bit - 1));
        last = .{ .node = node, .pos = pos, .n = n };
        if (node.bits & bit == 0) {
            terminal = .free_slot;
            break :walk;
        }
        const slot = node.slots(n)[pos];
        if (slot.isEntry()) {
            terminal = if (std.mem.eql(u8, slot.entry().key(), key)) .found else .split;
            break :walk;
        }
        node = slot.node();
        level += 1;
    }

    // Phases 2 and 3: allocate everything, then apply without any way to fail.
    switch (terminal) {
        .found => {
            if (mode == .insert_only) return .exists;
            const old_entry = last.node.slots(last.n)[last.pos].entry();
            const new_entry = try self.newEntry(key, value);
            last.node.slots(last.n)[last.pos] = .fromEntry(new_entry);
            self.releaseEntry(old_entry);
            self.stats.in_place_updates += 1;
            return .updated;
        },
        .split => {
            const slots = last.node.slots(last.n);
            const other = slots[last.pos].entry();
            const other_hash = self.hash_fn(self.seed, other.key());
            const entry = try self.newEntry(key, value);
            errdefer self.freeEntry(entry);
            const child = try self.makePair(level + 1, other, other_hash, entry, h);
            slots[last.pos] = .fromNode(child);
            // `makePair` took a reference for the pair; the one the old slot held is gone.
            std.debug.assert(other.refs >= 2);
            other.refs -= 1;
        },
        .free_slot, .bucket_append => {
            const entry = try self.newEntry(key, value);
            errdefer self.freeEntry(entry);
            const new = try self.allocNode(last.n + 1);
            const src = last.node.slots(last.n);
            const dst = new.slots(last.n + 1);
            if (terminal == .free_slot) {
                new.bits = last.node.bits | (@as(u32, 1) << fragment(h, level));
                @memcpy(dst[0..last.pos], src[0..last.pos]);
                dst[last.pos] = .fromEntry(entry);
                @memcpy(dst[last.pos + 1 ..], src[last.pos..]);
            } else {
                new.bits = @intCast(last.n + 1);
                @memcpy(dst[0..last.n], src);
                dst[last.n] = .fromEntry(entry);
            }
            if (level == 0) {
                root.node = new;
            } else {
                parent.node.slots(parent.n)[parent.pos] = .fromNode(new);
            }
            self.freeNode(last.node, last.n); // slots were moved, not released
        },
    }
    root.len += 1;
    self.stats.in_place_inserts += 1;
    return .inserted;
}

/// The shared-suffix step of `setConsuming`: `shared` (`refs > 1`, at `level`) is the first
/// table of the walked path that somebody else also holds. `parent` is the table above
/// it, which the caller owns exclusively together with everything above it, or null when
/// `shared` is the root table.
///
/// Builds the new suffix with the persistent `insertAt` (it allocates the new entry and a
/// table per level, retains the siblings it copies, and on failure frees everything and
/// takes no reference), and only then, with nothing left that can fail, stores it: into
/// `parent`'s slot, or as the root table. The old `shared` table loses the reference that
/// the replaced slot (or `root`) held; the other holders keep it, unchanged.
///
/// `noinline`: left to the optimizer, this single-call-site function is inlined into
/// `setInPlace(.write)` and slows the exclusive in-place hot path of `Engine.set` (measured,
/// see `bench/profile/reports/COW_REPORT.md`, integration); out of line, that path is as lean
/// as before.
noinline fn setBelowShared(self: *TrieIndex, root: *Root, key: []const u8, value: []const u8, h: u64, parent: ?PathStep, shared: *Node, level: u32) Allocator.Error!SetInPlaceResult {
    std.debug.assert(shared.refs >= 2);
    const entry = try self.newEntry(key, value);
    // `insertAt` does not consume `entry` when it fails.
    errdefer self.freeEntry(entry);

    var added = false;
    const suffix = try self.insertAt(shared, level, h, entry, &added);
    if (parent) |p| {
        p.node.slots(p.n)[p.pos] = .fromNode(suffix);
        self.stats.suffix_writes += 1;
    } else {
        root.node = suffix;
    }
    self.releaseNode(shared, level); // shared: this only decrements, it never frees
    if (added) root.len += 1;
    return if (added) .inserted else .updated;
}

/// Returns a new root equal to `root` without `key`. `root` is unchanged and still
/// owned by the caller; the returned root is a new reference owned by the caller. If
/// `key` is absent no version is created: the result is `root` itself with an extra
/// reference. On error nothing has changed.
pub fn delete(self: *TrieIndex, root: Root, key: []const u8) Allocator.Error!Root {
    const node = root.node orelse {
        self.retain(root);
        return root;
    };
    switch (try self.removeAt(node, 0, self.hash_fn(self.seed, key), key)) {
        .not_found => {
            self.retain(root);
            return root;
        },
        .empty => {
            self.stats.root_refs_acquired += 1;
            return .{ .node = null, .len = root.len - 1 };
        },
        .node => |new| {
            self.stats.root_refs_acquired += 1;
            return .{ .node = new, .len = root.len - 1 };
        },
        // Only returned for levels above the root.
        .entry => unreachable,
    }
}

// --- allocation ----------------------------------------------------------------------

fn alloc(self: *TrieIndex, comptime alignment: Alignment, size: usize) Allocator.Error![*]u8 {
    const memory = try self.gpa.alignedAlloc(u8, alignment, size);
    self.stats.allocs += 1;
    self.stats.alloc_bytes += size;
    return memory.ptr;
}

fn free(self: *TrieIndex, comptime alignment: Alignment, ptr: [*]u8, size: usize) void {
    const memory: []align(alignment.toByteUnits()) u8 = @alignCast(ptr[0..size]);
    self.gpa.free(memory);
    self.stats.frees += 1;
    self.stats.freed_bytes += size;
}

/// An uninitialized node with room for `n_slots`; `refs` is 1 (the creator's).
fn allocNode(self: *TrieIndex, n_slots: usize) Allocator.Error!*Node {
    const ptr = try self.alloc(node_align, Node.byteSize(n_slots));
    const node: *Node = @ptrCast(@alignCast(ptr));
    node.* = .{ .refs = 1, .bits = 0 };
    return node;
}

/// Frees the memory of a node without touching its slots (they must not have been
/// filled, or must belong to someone else).
fn freeNode(self: *TrieIndex, node: *Node, n_slots: usize) void {
    self.free(node_align, @ptrCast(node), Node.byteSize(n_slots));
}

/// A new entry with `refs == 1`, owned by whoever stores it into a slot.
fn newEntry(self: *TrieIndex, key: []const u8, value: []const u8) Allocator.Error!*Entry {
    // Lengths are stored as u32. A key or value of 4 GiB or more cannot be stored.
    const max = std.math.maxInt(u32);
    if (key.len > max or value.len > max) return error.OutOfMemory;
    const size = @sizeOf(Entry) + key.len + value.len;
    const ptr = try self.alloc(entry_align, size);
    const entry: *Entry = @ptrCast(@alignCast(ptr));
    entry.* = .{ .refs = 1, .key_len = @intCast(key.len), .value_len = @intCast(value.len) };
    const key_dst = ptr + @sizeOf(Entry);
    @memcpy(key_dst[0..key.len], key);
    const value_dst = key_dst + key.len;
    @memcpy(value_dst[0..value.len], value);
    return entry;
}

fn freeEntry(self: *TrieIndex, entry: *Entry) void {
    self.free(entry_align, @ptrCast(entry), entry.byteSize());
}

fn releaseEntry(self: *TrieIndex, entry: *Entry) void {
    std.debug.assert(entry.refs > 0);
    entry.refs -= 1;
    if (entry.refs == 0) self.freeEntry(entry);
}

/// Drops one reference to `node` (at `level`); frees it and releases its slots when
/// that was the last one. Recursion depth is at most `bucket_level + 1`.
fn releaseNode(self: *TrieIndex, node: *Node, level: u32) void {
    std.debug.assert(node.refs > 0);
    node.refs -= 1;
    if (node.refs != 0) return;
    const n = node.slotCount(level);
    for (node.slots(n)) |slot| {
        if (slot.isEntry()) self.releaseEntry(slot.entry()) else self.releaseNode(slot.node(), level + 1);
    }
    self.freeNode(node, n);
}

// --- insertion -----------------------------------------------------------------------

/// Returns a new node (owned, `refs == 1`) equal to `old` (null = empty table) with
/// `entry` stored. `entry` carries one reference that, on success, becomes the slot's;
/// on failure it is NOT consumed and the caller still owns it. `added` is set to
/// whether the key is new.
///
/// Ordering rule that makes failure safe: each level allocates its own node first,
/// then recurses, then (infallibly) fills the node and takes references. No reference
/// is taken, and `entry` is not stored anywhere, before the last fallible step.
fn insertAt(self: *TrieIndex, old: ?*Node, level: u32, h: u64, entry: *Entry, added: *bool) Allocator.Error!*Node {
    if (level >= bucket_level) return self.insertBucket(old.?, entry, added);

    const old_bits: u32 = if (old) |o| o.bits else 0;
    const n: usize = @popCount(old_bits);
    const bit = @as(u32, 1) << fragment(h, level);
    const pos: usize = @popCount(old_bits & (bit - 1));
    const src: []const Slot = if (old) |o| o.slots(n) else &.{};

    if (old_bits & bit == 0) {
        // Free slot: store the entry here.
        const new = try self.allocNode(n + 1);
        new.bits = old_bits | bit;
        const dst = new.slots(n + 1);
        copyRetain(dst[0..pos], src[0..pos]);
        dst[pos] = .fromEntry(entry);
        copyRetain(dst[pos + 1 ..], src[pos..]);
        added.* = true;
        return new;
    }

    const existing = src[pos];
    const new = try self.allocNode(n);
    errdefer self.freeNode(new, n);

    const replacement: Slot = blk: {
        if (existing.isEntry()) {
            const other = existing.entry();
            if (std.mem.eql(u8, other.key(), entry.key())) {
                // Same key: the new entry replaces the old one in this version.
                added.* = false;
                break :blk .fromEntry(entry);
            }
            // Two different keys want this slot: push both one level down.
            const other_hash = self.hash_fn(self.seed, other.key());
            const child = try self.makePair(level + 1, other, other_hash, entry, h);
            added.* = true;
            break :blk .fromNode(child);
        }
        const child = try self.insertAt(existing.node(), level + 1, h, entry, added);
        break :blk .fromNode(child);
    };

    new.bits = old_bits;
    const dst = new.slots(n);
    copyRetain(dst[0..pos], src[0..pos]);
    dst[pos] = replacement;
    copyRetain(dst[pos + 1 ..], src[pos + 1 ..]);
    return new;
}

/// A new subtree (owned) holding the existing entry `a` (a reference is added) and
/// the new entry `b` (its reference is consumed), which have different keys.
fn makePair(self: *TrieIndex, level: u32, a: *Entry, a_hash: u64, b: *Entry, b_hash: u64) Allocator.Error!*Node {
    if (level >= bucket_level) {
        // Equal 64-bit hashes: a bucket.
        const node = try self.allocNode(2);
        node.bits = 2;
        retainEntry(a);
        const slots = node.slots(2);
        slots[0] = .fromEntry(a);
        slots[1] = .fromEntry(b);
        return node;
    }

    const fa = fragment(a_hash, level);
    const fb = fragment(b_hash, level);
    if (fa == fb) {
        const node = try self.allocNode(1);
        errdefer self.freeNode(node, 1);
        const child = try self.makePair(level + 1, a, a_hash, b, b_hash);
        node.bits = @as(u32, 1) << fa;
        node.slots(1)[0] = .fromNode(child);
        return node;
    }

    const node = try self.allocNode(2);
    node.bits = (@as(u32, 1) << fa) | (@as(u32, 1) << fb);
    retainEntry(a);
    const slots = node.slots(2);
    slots[0] = .fromEntry(if (fa < fb) a else b);
    slots[1] = .fromEntry(if (fa < fb) b else a);
    return node;
}

fn insertBucket(self: *TrieIndex, old: *Node, entry: *Entry, added: *bool) Allocator.Error!*Node {
    const n: usize = old.bits;
    const src = old.slots(n);
    for (src, 0..) |slot, i| {
        if (!std.mem.eql(u8, slot.entry().key(), entry.key())) continue;
        const new = try self.allocNode(n);
        new.bits = old.bits;
        const dst = new.slots(n);
        copyRetain(dst[0..i], src[0..i]);
        dst[i] = .fromEntry(entry);
        copyRetain(dst[i + 1 ..], src[i + 1 ..]);
        added.* = false;
        return new;
    }
    const new = try self.allocNode(n + 1);
    new.bits = old.bits + 1;
    const dst = new.slots(n + 1);
    copyRetain(dst[0..n], src);
    dst[n] = .fromEntry(entry);
    added.* = true;
    return new;
}

// --- removal -------------------------------------------------------------------------

const Removal = union(enum) {
    /// The key is not in this subtree; nothing was allocated.
    not_found,
    /// The subtree became empty.
    empty,
    /// The subtree now consists of this single entry, which the parent should store
    /// directly (canonical form). A borrowed pointer: it is kept alive by the old
    /// version and the parent takes its own reference when it stores it.
    entry: *Entry,
    /// A new node (owned, `refs == 1`) replacing the subtree.
    node: *Node,
};

fn removeAt(self: *TrieIndex, old: *Node, level: u32, h: u64, key: []const u8) Allocator.Error!Removal {
    if (level >= bucket_level) return self.removeBucket(old, key);

    const n: usize = @popCount(old.bits);
    const bit = @as(u32, 1) << fragment(h, level);
    if (old.bits & bit == 0) return .not_found;
    const pos: usize = @popCount(old.bits & (bit - 1));
    const src = old.slots(n);
    const existing = src[pos];

    if (existing.isEntry()) {
        if (!std.mem.eql(u8, existing.entry().key(), key)) return .not_found;
        return self.withoutSlot(old, level, n, pos, bit);
    }

    switch (try self.removeAt(existing.node(), level + 1, h, key)) {
        .not_found => return .not_found,
        .empty => return self.withoutSlot(old, level, n, pos, bit),
        .node => |child| {
            const new = self.replaceSlot(old, n, pos, .fromNode(child)) catch |err| {
                self.releaseNode(child, level + 1);
                return err;
            };
            return .{ .node = new };
        },
        .entry => |e| {
            // The child collapsed into one entry. If that leaves this table with only
            // that entry, collapse it too (unless it is the root).
            if (n == 1 and level > 0) return .{ .entry = e };
            const new = try self.replaceSlot(old, n, pos, .fromEntry(e));
            retainEntry(e);
            return .{ .node = new };
        },
    }
}

/// `old` without the slot at `pos`, as a removal result for a table at `level`.
fn withoutSlot(self: *TrieIndex, old: *Node, level: u32, n: usize, pos: usize, bit: u32) Allocator.Error!Removal {
    if (n == 1) return .empty;
    const src = old.slots(n);
    if (n == 2 and level > 0 and src[1 - pos].isEntry()) return .{ .entry = src[1 - pos].entry() };

    const new = try self.allocNode(n - 1);
    new.bits = old.bits & ~bit;
    const dst = new.slots(n - 1);
    copyRetain(dst[0..pos], src[0..pos]);
    copyRetain(dst[pos..], src[pos + 1 ..]);
    return .{ .node = new };
}

/// A copy of `old` with the slot at `pos` set to `slot`. The copy takes references to
/// the other slots; the reference `slot` carries (or that the caller adds afterwards)
/// is the caller's business.
fn replaceSlot(self: *TrieIndex, old: *Node, n: usize, pos: usize, slot: Slot) Allocator.Error!*Node {
    const new = try self.allocNode(n);
    new.bits = old.bits;
    const src = old.slots(n);
    const dst = new.slots(n);
    copyRetain(dst[0..pos], src[0..pos]);
    dst[pos] = slot;
    copyRetain(dst[pos + 1 ..], src[pos + 1 ..]);
    return new;
}

fn removeBucket(self: *TrieIndex, old: *Node, key: []const u8) Allocator.Error!Removal {
    const n: usize = old.bits;
    const src = old.slots(n);
    for (src, 0..) |slot, i| {
        if (!std.mem.eql(u8, slot.entry().key(), key)) continue;
        if (n == 1) return .empty;
        if (n == 2) return .{ .entry = src[1 - i].entry() };
        const new = try self.allocNode(n - 1);
        new.bits = old.bits - 1;
        const dst = new.slots(n - 1);
        copyRetain(dst[0..i], src[0..i]);
        copyRetain(dst[i..], src[i + 1 ..]);
        return .{ .node = new };
    }
    return .not_found;
}

// --- measurement and verification --------------------------------------------------

/// What is reachable from a set of roots, measured by walking the tables. Sizes are
/// requested bytes (allocator rounding is not included).
pub const Census = struct {
    /// Roots passed in (repeats counted) and the distinct versions among them.
    roots: usize = 0,
    distinct_roots: usize = 0,
    /// Distinct tables (and buckets) and their slots reachable from any root. A table
    /// shared by several roots is counted once.
    tables: usize = 0,
    rows: usize = 0,
    /// What the same roots would need if each had a private copy: every root's
    /// reachable tables counted for that root alone.
    unshared_tables: usize = 0,
    unshared_rows: usize = 0,
    /// Distinct entries (key and value stored together) and their requested bytes.
    entries: usize = 0,
    entry_bytes: usize = 0,
    /// Requested bytes of the distinct tables.
    table_bytes: usize = 0,

    /// Size of everything reachable from the roots.
    pub fn liveBytes(self: Census) usize {
        return self.table_bytes + self.entry_bytes;
    }

    /// Table slots that more than one root reaches through the same table.
    pub fn sharedRows(self: Census) usize {
        return self.unshared_rows - self.rows;
    }
};

const AddrSet = std.AutoHashMapUnmanaged(usize, void);

const CensusWalker = struct {
    gpa: Allocator,
    census: *Census,
    seen_in_root: AddrSet = .empty,
    seen_overall: AddrSet = .empty,
    entries: AddrSet = .empty,

    fn deinit(w: *CensusWalker) void {
        w.seen_in_root.deinit(w.gpa);
        w.seen_overall.deinit(w.gpa);
        w.entries.deinit(w.gpa);
    }

    fn walk(w: *CensusWalker, node: *Node, level: u32) Allocator.Error!void {
        if ((try w.seen_in_root.getOrPut(w.gpa, @intFromPtr(node))).found_existing) return;
        const n = node.slotCount(level);
        w.census.unshared_tables += 1;
        w.census.unshared_rows += n;
        if (!(try w.seen_overall.getOrPut(w.gpa, @intFromPtr(node))).found_existing) {
            w.census.tables += 1;
            w.census.rows += n;
            w.census.table_bytes += Node.byteSize(n);
        }
        // Always descend into a table new to this root, even if another root already
        // reached it: the per-root totals need the full subtree.
        for (node.slots(n)) |slot| {
            if (slot.isEntry()) {
                const e = slot.entry();
                if (!(try w.entries.getOrPut(w.gpa, @intFromPtr(e))).found_existing) {
                    w.census.entries += 1;
                    w.census.entry_bytes += e.byteSize();
                }
            } else {
                try w.walk(slot.node(), level + 1);
            }
        }
    }
};

/// Walks every table reachable from `roots` (read-only) and reports sizes and how much
/// is shared. O(total rows x roots): for tests and reports, not for the hot path.
pub fn census(self: *const TrieIndex, roots: []const Root) Allocator.Error!Census {
    var result: Census = .{ .roots = roots.len };
    var walker: CensusWalker = .{ .gpa = self.gpa, .census = &result };
    defer walker.deinit();
    var distinct: AddrSet = .empty;
    defer distinct.deinit(self.gpa);

    for (roots) |root| {
        const node = root.node orelse {
            if (!(try distinct.getOrPut(self.gpa, 0)).found_existing) result.distinct_roots += 1;
            continue;
        };
        if (!(try distinct.getOrPut(self.gpa, @intFromPtr(node))).found_existing) result.distinct_roots += 1;
        walker.seen_in_root.clearRetainingCapacity();
        try walker.walk(node, 0);
    }
    return result;
}

pub const CheckError = Allocator.Error || error{
    /// A stored reference count differs from the number of references found.
    RefcountMismatch,
    /// Memory is allocated that no root can reach (a leak), or the reverse.
    LiveBytesMismatch,
};

const Tally = struct { expected: u32, actual: u32, bytes: usize };

const Checker = struct {
    gpa: Allocator,
    map: std.AutoHashMapUnmanaged(usize, Tally) = .empty,

    fn deinit(c: *Checker) void {
        c.map.deinit(c.gpa);
    }

    /// Records one reference to `node` and, the first time it is seen, descends.
    fn visitNode(c: *Checker, node: *Node, level: u32) Allocator.Error!void {
        const gop = try c.map.getOrPut(c.gpa, @intFromPtr(node));
        if (gop.found_existing) {
            gop.value_ptr.expected += 1;
            return;
        }
        const n = node.slotCount(level);
        gop.value_ptr.* = .{ .expected = 1, .actual = node.refs, .bytes = Node.byteSize(n) };
        for (node.slots(n)) |slot| {
            if (slot.isEntry()) try c.visitEntry(slot.entry()) else try c.visitNode(slot.node(), level + 1);
        }
    }

    fn visitEntry(c: *Checker, entry: *Entry) Allocator.Error!void {
        const gop = try c.map.getOrPut(c.gpa, @intFromPtr(entry));
        if (gop.found_existing) {
            gop.value_ptr.expected += 1;
        } else {
            gop.value_ptr.* = .{ .expected = 1, .actual = entry.refs, .bytes = entry.byteSize() };
        }
    }
};

/// Verifies the whole structure against `roots`, which must be exactly the roots in
/// use (one element per owner). Checks that
///   * every table and entry has a reference count equal to the number of references
///     found (owners plus slots pointing at it), and
///   * the bytes allocated right now equal the bytes reachable from the roots, so
///     nothing is leaked and nothing reachable has been freed.
/// For tests: it is O(reachable size) and allocates.
pub fn checkRefcounts(self: *const TrieIndex, roots: []const Root) CheckError!void {
    var checker: Checker = .{ .gpa = self.gpa };
    defer checker.deinit();
    for (roots) |root| {
        if (root.node) |node| try checker.visitNode(node, 0);
    }
    var reachable: usize = 0;
    var it = checker.map.valueIterator();
    while (it.next()) |tally| {
        if (tally.expected != tally.actual) return error.RefcountMismatch;
        reachable += tally.bytes;
    }
    if (reachable != self.stats.liveBytes()) return error.LiveBytesMismatch;
}

// --- structural digests and integrity (test and debug utilities) -------------------
//
// Nothing in the engine calls these: they exist so tests can prove that a version was
// not touched (`physicalDigest`), that a version has exactly the shape a tree built
// from scratch would have (`shapeDigest`), and that the trie obeys its own invariants
// (`checkStructure`). None of them allocates or modifies anything, and none of them is
// compiled into a build that does not call it.

/// 64-bit digest of the *logical and structural* content of `root`: the length, the
/// bitmap of every table, the position of every entry and every key and value byte.
/// It does not depend on addresses or reference counts, and it does not depend on the
/// order of the slots of a hash-exhaustion bucket (a bucket is a set: that order
/// depends on the insertion history, the contents do not).
///
/// Because the shape of the trie is canonical, two roots built with the same hash
/// function and seed hold the same keys and values if and only if their digests are
/// equal (up to hash collisions of the digest itself), whatever the history of
/// inserts, deletes, forks and in-place edits that produced them.
pub fn shapeDigest(root: Root) u64 {
    var w = std.hash.Wyhash.init(0x5348_4150);
    digestU64(&w, root.len);
    if (root.node) |node| digestU64(&w, shapeNode(node, 0)) else digestU64(&w, 0);
    return w.final();
}

fn digestU64(w: *std.hash.Wyhash, v: u64) void {
    w.update(std.mem.asBytes(&v));
}

/// Digest of one entry's key and value (lengths included, so the split is unambiguous).
fn entryContentDigest(e: *const Entry) u64 {
    var w = std.hash.Wyhash.init(0x454e_5452);
    digestU64(&w, e.key_len);
    w.update(e.key());
    digestU64(&w, e.value_len);
    w.update(e.value());
    return w.final();
}

fn shapeNode(node: *const Node, level: u32) u64 {
    var w = std.hash.Wyhash.init(0x4e4f_4445 + level);
    const n = node.slotCount(level);
    // `slots` takes a mutable node; reading through it changes nothing.
    const slots = @constCast(node).slots(n);
    if (level >= bucket_level) {
        // A set of entries: combine with an order-independent sum.
        var sum: u64 = 0;
        for (slots) |slot| sum +%= entryContentDigest(slot.entry());
        digestU64(&w, n);
        digestU64(&w, sum);
        return w.final();
    }
    digestU64(&w, node.bits);
    for (slots) |slot| {
        if (slot.isEntry()) {
            digestU64(&w, 1);
            digestU64(&w, entryContentDigest(slot.entry()));
        } else {
            digestU64(&w, 2);
            digestU64(&w, shapeNode(slot.node(), level + 1));
        }
    }
    return w.final();
}

/// 64-bit digest of the *physical* state reachable from `root`: the address and the
/// bitmap of every table, every slot exactly as stored (including the order of bucket
/// entries and which allocation each slot points at) and the bytes of every entry.
/// Reference counts are left out on purpose: a version that nobody writes to may
/// legitimately see them change when another branch forks from it or copies a path
/// next to it.
///
/// This is the witness for "this version must not change": if the digest of a version
/// that no branch has written to differs from the one recorded earlier, some write
/// reached memory it did not exclusively own, even when every `get` still looks right.
pub fn physicalDigest(root: Root) u64 {
    var w = std.hash.Wyhash.init(0x5048_5953);
    digestU64(&w, root.len);
    if (root.node) |node| {
        digestU64(&w, @intFromPtr(node));
        digestU64(&w, physicalNode(node, 0));
    } else {
        digestU64(&w, 0);
    }
    return w.final();
}

fn physicalNode(node: *const Node, level: u32) u64 {
    var w = std.hash.Wyhash.init(0x5048_4e44 + level);
    const n = node.slotCount(level);
    digestU64(&w, @intFromPtr(node));
    digestU64(&w, node.bits);
    for (@constCast(node).slots(n)) |slot| {
        digestU64(&w, slot.raw);
        if (slot.isEntry()) {
            digestU64(&w, entryContentDigest(slot.entry()));
        } else {
            digestU64(&w, physicalNode(slot.node(), level + 1));
        }
    }
    return w.final();
}

pub const StructureError = error{
    /// `root.len` differs from the number of entries found.
    LenMismatch,
    /// A table with no slots, or a table whose bitmap uses bits that level cannot have.
    BadTable,
    /// A non-root table whose only slot is an entry: canonical form moves such an
    /// entry up into the parent.
    UncollapsedTable,
    /// An entry whose key hashes to a different position than the one it is stored at.
    MisplacedEntry,
    /// A bucket with fewer than two entries, or with entries of different hashes or
    /// with the same key twice.
    BadBucket,
    /// A reference count of zero on a reachable table or entry.
    DeadNodeReachable,
};

/// Checks the invariants the persistent and the in-place code both promise to keep,
/// by walking `root` and re-hashing every key:
///   * every entry sits where its hash leads (fragment by fragment, level by level);
///   * no table is empty, and none but the root is a lone entry (canonical form);
///   * a bucket has at least two entries, all with the same full hash and distinct keys;
///   * `root.len` equals the number of entries;
///   * nothing reachable has a zero reference count.
/// Together with `checkRefcounts` this covers the structure; `shapeDigest` against a
/// freshly built tree then covers the contents. Does not allocate.
pub fn checkStructure(self: *const TrieIndex, root: Root) StructureError!void {
    var count: usize = 0;
    if (root.node) |node| try self.checkNode(node, 0, 0, &count);
    if (count != root.len) return error.LenMismatch;
}

/// `prefix` holds the hash fragments chosen on the way down (levels below `level`).
fn checkNode(self: *const TrieIndex, node: *const Node, level: u32, prefix: u64, count: *usize) StructureError!void {
    if (node.refs == 0) return error.DeadNodeReachable;
    const n = node.slotCount(level);
    if (n == 0) return error.BadTable;
    const slots = @constCast(node).slots(n);

    if (level >= bucket_level) {
        if (n < 2) return error.BadBucket;
        for (slots, 0..) |slot, i| {
            if (!slot.isEntry()) return error.BadBucket;
            const e = slot.entry();
            if (e.refs == 0) return error.DeadNodeReachable;
            if (self.hash_fn(self.seed, e.key()) != prefix) return error.BadBucket;
            for (slots[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.entry().key(), e.key())) return error.BadBucket;
            }
        }
        count.* += n;
        return;
    }

    // Level 12 has only 4 hash bits left, so only the first 16 positions exist there.
    if (level == bucket_level - 1 and node.bits >> 16 != 0) return error.BadTable;
    if (level > 0 and n == 1 and slots[0].isEntry()) return error.UncollapsedTable;

    var bits = node.bits;
    var pos: usize = 0;
    while (bits != 0) : (pos += 1) {
        const frag = @ctz(bits);
        bits &= bits - 1;
        const here = prefix | (@as(u64, frag) << @intCast(level * 5));
        const slot = slots[pos];
        if (slot.isEntry()) {
            const e = slot.entry();
            if (e.refs == 0) return error.DeadNodeReachable;
            const h = self.hash_fn(self.seed, e.key());
            // The hash bits consumed up to and including this level (level 12 is the last
            // one and ends exactly at bit 64).
            const used = (level + 1) * 5;
            const mask: u64 = if (used >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(used)) - 1;
            if (h & mask != here) return error.MisplacedEntry;
            count.* += 1;
        } else {
            try self.checkNode(slot.node(), level + 1, here, count);
        }
    }
}
