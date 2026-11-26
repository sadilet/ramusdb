//! UPDATE-cost investigation harness (investigation tool, NOT part of the product).
//!
//! Links two things that are never mixed up:
//!   `engine`  the unmodified production Engine (src/engine/engine.zig); every timing uses it.
//!   `inst`    a generated copy of trie_index.zig with operation counters
//!             (bench/profile/harness/make_instrumented.py); used for COUNTS only, never for timing.
//!
//! Modes (argv): counts | timing [n] | loop [n] [seconds] [smp|fast]
//! Build and run: bench/profile/index_bench.sh

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Engine = @import("engine");
const inst = @import("inst");
const Prod = @typeInfo(@FieldType(Engine, "index")).pointer.child;

const key_len = 16; // rbench "small" profile
const value_len = 64;
const main_branch = Engine.default_branch;

// --- helpers ----------------------------------------------------------------------------

const Rng = struct {
    s: u64,
    fn next(self: *Rng) u64 {
        self.s ^= self.s >> 12;
        self.s ^= self.s << 25;
        self.s ^= self.s >> 27;
        return self.s *% 0x2545F4914F6CDD1D;
    }
    fn below(self: *Rng, n: usize) usize {
        return @intCast((self.next() >> 11) % n);
    }
};

fn makeKey(buf: *[key_len]u8, i: usize) void {
    _ = std.fmt.bufPrint(buf, "k{d:0>15}", .{i}) catch unreachable;
}

/// Counts allocator traffic and the power-of-two size class every request lands in
/// (the SmpAllocator rounds every request up to a power of two).
const Counting = struct {
    backing: Allocator,
    allocs: u64 = 0,
    frees: u64 = 0,
    bytes: u64 = 0,
    freed: u64 = 0,
    rounded: u64 = 0,
    class_allocs: [24]u64 = @splat(0),

    fn allocator(self: *Counting) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn classOf(len: usize) usize {
        const l = std.math.ceilPowerOfTwo(usize, @max(len, 8)) catch unreachable;
        return std.math.log2(l);
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.backing.rawAlloc(len, alignment, ra) orelse return null;
        self.allocs += 1;
        self.bytes += len;
        const c = classOf(len);
        self.rounded += @as(u64, 1) << @intCast(c);
        self.class_allocs[@min(c, 23)] += 1;
        return p;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, ra);
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, ra);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ra);
        self.frees += 1;
        self.freed += memory.len;
    }
};

/// A single-threaded size-class freelist allocator with NO locking, used only to estimate how
/// much of an UPDATE is allocator overhead (SmpAllocator vs. the cheapest plausible design).
const Fast = struct {
    const Free = struct { next: ?*Free };
    const classes = 24;
    const slab_len = 1 << 20;
    free_lists: [classes]?*Free = @splat(null),
    cur: [classes]usize = @splat(0),
    end: [classes]usize = @splat(0),

    fn allocator(self: *Fast) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn classOf(len: usize, alignment: std.mem.Alignment) usize {
        const l = std.math.ceilPowerOfTwo(usize, @max(len, 8, alignment.toByteUnits())) catch unreachable;
        return std.math.log2(l);
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Fast = @ptrCast(@alignCast(ctx));
        const c = classOf(len, alignment);
        if (c >= classes) return null;
        if (self.free_lists[c]) |f| {
            self.free_lists[c] = f.next;
            return @ptrCast(f);
        }
        const slot = @as(usize, 1) << @intCast(c);
        if (self.cur[c] + slot > self.end[c]) {
            const n = @max(slab_len, slot);
            const slab = std.heap.page_allocator.rawAlloc(n, std.mem.Alignment.fromByteUnits(16384), ra) orelse return null;
            self.cur[c] = @intFromPtr(slab);
            self.end[c] = self.cur[c] + n;
        }
        const p = self.cur[c];
        self.cur[c] += slot;
        return @ptrFromInt(p);
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, _: usize) void {
        const self: *Fast = @ptrCast(@alignCast(ctx));
        const c = classOf(memory.len, alignment);
        const f: *Free = @ptrCast(@alignCast(memory.ptr));
        f.next = self.free_lists[c];
        self.free_lists[c] = f;
    }
};

fn nsBetween(a: Io.Timestamp, b: Io.Timestamp) f64 {
    return @floatFromInt(a.durationTo(b).toNanoseconds());
}

// --- part 1: exact operation counts -------------------------------------------------------

const nc = 16;
const row_names = [nc][]const u8{
    "tables entered (path depth)", "tables entered by get",      "tables allocated",      "slots in allocated tables",
    "entries allocated",           "slots copied (copyRetain)",  "refcount ++ on tables", "refcount ++ on entries",
    "release calls on tables",     "release calls on entries",   "hash calls",            "allocator alloc calls",
    "requested bytes allocated",   "size-class bytes allocated", "allocator free calls",  "requested bytes freed",
};

fn snap(comptime Idx: type, c: *const Counting) [nc]u64 {
    var s: [nc]u64 = @splat(0);
    if (comptime @hasDecl(Idx, "prof")) {
        const p = Idx.prof;
        s[0] = p.tables_visited;
        s[1] = p.get_tables;
        s[2] = p.tables_alloc;
        s[3] = p.slots_alloc;
        s[4] = p.entries_alloc;
        s[5] = p.slots_copied;
        s[6] = p.retain_node;
        s[7] = p.retain_entry;
        s[8] = p.release_node;
        s[9] = p.release_entry;
        s[10] = p.hashes;
    }
    s[11] = c.allocs;
    s[12] = c.bytes;
    s[13] = c.rounded;
    s[14] = c.frees;
    s[15] = c.freed;
    return s;
}

const Acc = struct {
    sum: [nc]u64 = @splat(0),
    ops: u64 = 0,
    depth: [20]u64 = @splat(0),
    allocs: [40]u64 = @splat(0),

    fn add(self: *Acc, before: [nc]u64, after: [nc]u64) void {
        for (0..nc) |i| self.sum[i] += after[i] - before[i];
        self.ops += 1;
        self.depth[@min(after[0] - before[0] + after[1] - before[1], 19)] += 1;
        self.allocs[@min(after[11] - before[11], 39)] += 1;
    }
};

const CountResult = struct { allocs: u64, bytes: u64, frees: u64, freed: u64, live_len: usize, live_bytes: usize };

fn setOp(idx: anytype, root: anytype, k: []const u8, v: []const u8) !void {
    const nr = try idx.set(root.*, k, v);
    idx.release(root.*);
    root.* = nr;
}

fn delOp(idx: anytype, root: anytype, k: []const u8) !void {
    const nr = try idx.delete(root.*, k);
    idx.release(root.*);
    root.* = nr;
}

/// Runs the fixed operation sequence against `Idx` and fills per-phase accumulators.
fn runCounts(comptime Idx: type, n: usize, m: usize, accs: *[6]Acc, class_delta: *[24]u64) !CountResult {
    var c: Counting = .{ .backing = std.heap.smp_allocator };
    const idx = try Idx.create(c.allocator());
    var root = idx.emptyRoot();
    var rng: Rng = .{ .s = 0x9E3779B97F4A7C15 };
    var kb: [key_len]u8 = undefined;
    const value: [value_len]u8 = @splat('v');
    var sink: usize = 0;

    // 0: insert new keys
    for (0..n) |i| {
        makeKey(&kb, i);
        const b = snap(Idx, &c);
        try setOp(idx, &root, &kb, &value);
        accs[0].add(b, snap(Idx, &c));
    }
    // 1: update existing keys, same value size (the benchmark workload)
    const class_before = c.class_allocs;
    for (0..m) |_| {
        makeKey(&kb, rng.below(n));
        const b = snap(Idx, &c);
        try setOp(idx, &root, &kb, &value);
        accs[1].add(b, snap(Idx, &c));
    }
    for (0..24) |i| class_delta[i] = c.class_allocs[i] - class_before[i];
    // 2: get existing
    for (0..m) |_| {
        makeKey(&kb, rng.below(n));
        const b = snap(Idx, &c);
        sink +%= idx.get(root, &kb).?.len;
        accs[2].add(b, snap(Idx, &c));
    }
    // 3: get missing
    for (0..m) |_| {
        makeKey(&kb, n + rng.below(n));
        const b = snap(Idx, &c);
        sink +%= @intFromBool(idx.get(root, &kb) == null);
        accs[3].add(b, snap(Idx, &c));
    }
    // 4: delete existing (10% of the keys), 5: delete the same keys again (now missing)
    const d = n / 10;
    for (0..d) |i| {
        makeKey(&kb, i * 10);
        const b = snap(Idx, &c);
        try delOp(idx, &root, &kb);
        accs[4].add(b, snap(Idx, &c));
    }
    for (0..d) |i| {
        makeKey(&kb, i * 10);
        const b = snap(Idx, &c);
        try delOp(idx, &root, &kb);
        accs[5].add(b, snap(Idx, &c));
    }
    std.mem.doNotOptimizeAway(sink);
    const res: CountResult = .{ .allocs = c.allocs, .bytes = c.bytes, .frees = c.frees, .freed = c.freed, .live_len = root.len, .live_bytes = idx.stats.liveBytes() };
    idx.release(root);
    idx.deinit();
    return res;
}

fn printCounts(out: *Io.Writer, n: usize, m: usize) !void {
    var ia: [6]Acc = @splat(.{});
    var pa: [6]Acc = @splat(.{});
    var ci: [24]u64 = undefined;
    var cp: [24]u64 = undefined;
    const ri = try runCounts(inst, n, m, &ia, &ci);
    const rp = try runCounts(Prod, n, m, &pa, &cp);
    const labels = [6][]const u8{ "insert new", "UPDATE", "get hit", "get miss", "DEL hit", "DEL miss" };

    try out.print("\n## Per-operation counts, {d} keys ({d}-byte keys, {d}-byte values), averages\n\n", .{ n, key_len, value_len });
    try out.print("{s:<30}", .{""});
    for (labels) |l| try out.print("{s:>12}", .{l});
    try out.print("\n", .{});
    for (0..nc) |r| {
        try out.print("{s:<30}", .{row_names[r]});
        for (0..6) |p| {
            const a = &ia[p];
            var v: f64 = @floatFromInt(a.sum[r]);
            if (r == 0) v += @floatFromInt(a.sum[1]);
            if (r == 1) v = 0;
            try out.print("{d:>12.2}", .{v / @as(f64, @floatFromInt(a.ops))});
        }
        try out.print("\n", .{});
    }
    try out.print("\nPath-depth histogram for UPDATE (tables entered -> share of ops):", .{});
    for (ia[1].depth, 0..) |cnt, depth| {
        if (cnt != 0) try out.print(" {d}:{d:.1}%", .{ depth, 100.0 * @as(f64, @floatFromInt(cnt)) / @as(f64, @floatFromInt(ia[1].ops)) });
    }
    try out.print("\nAllocator calls per UPDATE histogram:", .{});
    for (ia[1].allocs, 0..) |cnt, k| {
        if (cnt != 0) try out.print(" {d}:{d:.1}%", .{ k, 100.0 * @as(f64, @floatFromInt(cnt)) / @as(f64, @floatFromInt(ia[1].ops)) });
    }
    try out.print("\nAllocation size classes per UPDATE (class -> allocator calls per op):", .{});
    for (ci, 0..) |cnt, k| {
        if (cnt != 0) try out.print(" {d}B:{d:.2}", .{ @as(u64, 1) << @intCast(k), @as(f64, @floatFromInt(cnt)) / @as(f64, @floatFromInt(m)) });
    }
    try out.print("\n", .{});

    // The instrumented copy must allocate exactly like production.
    const same = ri.allocs == rp.allocs and ri.bytes == rp.bytes and ri.frees == rp.frees and ri.freed == rp.freed and ri.live_len == rp.live_len and ri.live_bytes == rp.live_bytes;
    try out.print("Instrumented copy == production allocation behaviour: {s} (allocs {d}/{d}, bytes {d}/{d}, frees {d}/{d}, final live bytes {d}/{d})\n", .{
        if (same) "YES" else "NO - MEASUREMENT INVALID", ri.allocs, rp.allocs, ri.bytes, rp.bytes, ri.frees, rp.frees, ri.live_bytes, rp.live_bytes,
    });
}

// --- part 2: timing ----------------------------------------------------------------------

const Bench = struct {
    gpa: Allocator,
    idx: *Prod,
    root: Prod.Root,
    engine: *Engine,
    keys: []u8,
    order: []u32,
    perm: []u32,
    value: [value_len]u8 = @splat('v'),
    sink: u64 = 0,
    prev: ?[]u8 = null,

    fn key(self: *const Bench, i: usize) []const u8 {
        return self.keys[i * key_len ..][0..key_len];
    }

    fn updateIndex(self: *Bench) void {
        for (self.order) |i| {
            const nr = self.idx.set(self.root, self.key(i), &self.value) catch unreachable;
            self.idx.release(self.root);
            self.root = nr;
        }
    }
    fn updateEngine(self: *Bench) void {
        for (self.order) |i| self.engine.set(main_branch, self.key(i), &self.value) catch unreachable;
    }
    fn getIndex(self: *Bench) void {
        var s: u64 = 0;
        for (self.order) |i| s +%= self.idx.get(self.root, self.key(i)).?.len;
        self.sink +%= s;
    }
    fn hashOnly(self: *Bench) void {
        var s: u64 = 0;
        for (self.order) |i| s +%= std.hash.Wyhash.hash(0, self.key(i));
        self.sink +%= s;
    }
    /// Lower bound for "mutate the path in place, swap in a fresh entry": lookup + one entry
    /// allocation + key/value copy + one free. (Tables are not copied or refcounted at all.)
    fn lbEntrySwap(self: *Bench) void {
        for (self.order) |i| {
            const k = self.key(i);
            const v = self.idx.get(self.root, k).?;
            self.sink +%= v.len;
            const buf = self.gpa.alignedAlloc(u8, .@"8", 12 + key_len + value_len) catch unreachable;
            @memcpy(buf[12..][0..key_len], k);
            @memcpy(buf[12 + key_len ..][0..value_len], &self.value);
            if (self.prev) |p| self.gpa.free(p);
            self.prev = buf;
        }
    }
    /// Lower bound for "overwrite the value bytes of a uniquely owned entry": lookup + memcpy.
    fn lbValueOverwrite(self: *Bench) void {
        for (self.order) |i| {
            const v = self.idx.get(self.root, self.key(i)).?;
            @memcpy(@constCast(v)[0..value_len], &self.value);
        }
    }
};

fn median(s: []f64) f64 {
    std.mem.sort(f64, s, {}, std.sort.asc(f64));
    return s[s.len / 2];
}

const reps = 7;

fn measure(io: Io, out: *Io.Writer, label: []const u8, b: *Bench, comptime f: fn (*Bench) void) !void {
    var samples: [reps]f64 = undefined;
    f(b); // warm-up
    for (&samples) |*s| {
        const t0 = Io.Timestamp.now(io, .awake);
        f(b);
        const t1 = Io.Timestamp.now(io, .awake);
        s.* = nsBetween(t0, t1) / @as(f64, @floatFromInt(b.order.len));
    }
    const lo = std.mem.min(f64, &samples);
    const hi = std.mem.max(f64, &samples);
    const med = median(&samples);
    try out.print("  {s:<52} {d:>8.1} ns/op   (min {d:.1}, max {d:.1})\n", .{ label, med, lo, hi });
    try out.flush();
}

fn setup(gpa: Allocator, n: usize, m: usize) !Bench {
    const keys = try std.heap.page_allocator.alloc(u8, n * key_len);
    for (0..n) |i| makeKey(keys[i * key_len ..][0..key_len], i);
    const order = try std.heap.page_allocator.alloc(u32, m);
    var rng: Rng = .{ .s = 0xD1B54A32D192ED03 };
    for (order) |*o| o.* = @intCast(rng.below(n));
    const perm = try std.heap.page_allocator.alloc(u32, n);
    for (perm, 0..) |*p, i| p.* = @intCast(i);
    var i: usize = n;
    while (i > 1) : (i -= 1) std.mem.swap(u32, &perm[i - 1], &perm[rng.below(i)]);

    const eng = try gpa.create(Engine);
    eng.* = try Engine.init(gpa);
    var b: Bench = .{ .gpa = gpa, .idx = try Prod.create(gpa), .root = undefined, .engine = eng, .keys = keys, .order = order, .perm = perm };
    b.root = b.idx.emptyRoot();
    return b;
}

fn teardown(b: *Bench) void {
    if (b.prev) |p| b.gpa.free(p);
    b.idx.release(b.root);
    b.idx.deinit();
    b.engine.deinit();
    b.gpa.destroy(b.engine);
}

fn runTiming(io: Io, out: *Io.Writer, gpa: Allocator, name: []const u8, n: usize, m: usize, full: bool) !void {
    try out.print("\n## Timing: {s}, {d} keys, {d} random ops per rep, median of {d}\n", .{ name, n, m, reps });
    var b = try setup(gpa, n, m);
    defer teardown(&b);

    // Build the same dataset in the standalone index and in the engine.
    const t0 = Io.Timestamp.now(io, .awake);
    for (0..n) |i| {
        const nr = try b.idx.set(b.root, b.key(i), &b.value);
        b.idx.release(b.root);
        b.root = nr;
    }
    const t1 = Io.Timestamp.now(io, .awake);
    for (0..n) |i| try b.engine.set(main_branch, b.key(i), &b.value);
    try out.print("  {s:<52} {d:>8.1} ns/op   (single pass, includes growth)\n", .{ "insert new key (index)", nsBetween(t0, t1) / @as(f64, @floatFromInt(n)) });

    try measure(io, out, "UPDATE via Engine.set (full engine path)", &b, Bench.updateEngine);
    try measure(io, out, "UPDATE via Index.set + release (no engine)", &b, Bench.updateIndex);
    if (!full) return;
    try measure(io, out, "GET via Index.get", &b, Bench.getIndex);
    try measure(io, out, "hash only (Wyhash of the 16-byte key)", &b, Bench.hashOnly);
    try measure(io, out, "LOWER BOUND A: get + new entry alloc/copy/free", &b, Bench.lbEntrySwap);
    try measure(io, out, "LOWER BOUND B: get + overwrite value bytes in place", &b, Bench.lbValueOverwrite);

    // DEL (10% of the keys, random order) and re-insert, alternating so the size stays ~constant.
    var del_s: [reps]f64 = undefined;
    var ins_s: [reps]f64 = undefined;
    const d = n / 10;
    for (0..reps + 1) |rep| {
        const a0 = Io.Timestamp.now(io, .awake);
        for (b.perm[0..d]) |i| {
            const nr = try b.idx.delete(b.root, b.key(i));
            b.idx.release(b.root);
            b.root = nr;
        }
        const a1 = Io.Timestamp.now(io, .awake);
        for (b.perm[0..d]) |i| {
            const nr = try b.idx.set(b.root, b.key(i), &b.value);
            b.idx.release(b.root);
            b.root = nr;
        }
        const a2 = Io.Timestamp.now(io, .awake);
        if (rep == 0) continue;
        del_s[rep - 1] = nsBetween(a0, a1) / @as(f64, @floatFromInt(d));
        ins_s[rep - 1] = nsBetween(a1, a2) / @as(f64, @floatFromInt(d));
    }
    try out.print("  {s:<52} {d:>8.1} ns/op\n", .{ "DEL existing key (Index.delete + release)", median(&del_s) });
    try out.print("  {s:<52} {d:>8.1} ns/op\n", .{ "insert a just-deleted key back (Index.set)", median(&ins_s) });
    std.mem.doNotOptimizeAway(b.sink);
}

fn runLoop(io: Io, out: *Io.Writer, gpa: Allocator, n: usize, seconds: u64) !void {
    var b = try setup(gpa, n, 100_000);
    defer teardown(&b);
    for (0..n) |i| {
        const nr = try b.idx.set(b.root, b.key(i), &b.value);
        b.idx.release(b.root);
        b.root = nr;
    }
    try out.print("loop: {d} keys loaded, updating for {d}s (attach `sample` to this pid; see bench/profile/README.md)\n", .{ n, seconds });
    try out.flush();
    const start = Io.Timestamp.now(io, .awake);
    var ops: u64 = 0;
    while (true) {
        b.updateIndex();
        ops += b.order.len;
        const now = Io.Timestamp.now(io, .awake);
        if (nsBetween(start, now) >= @as(f64, @floatFromInt(seconds)) * 1e9) {
            try out.print("loop done: {d} updates, {d:.1} ns/op\n", .{ ops, nsBetween(start, now) / @as(f64, @floatFromInt(ops)) });
            return;
        }
    }
}

// --- part 3: does the same UPDATE get slower when different cores execute it in turn? ------

const Shared = struct {
    idx: *Prod,
    root: Prod.Root,
    keys: []const u8,
    n: usize,
    batch: usize,
    value: [value_len]u8 = @splat('v'),
    next_ticket: std.atomic.Value(u32) = .init(0),
    now_serving: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    ops: std.atomic.Value(u64) = .init(0),
};

/// FIFO ticket lock: ownership rotates strictly between the waiting threads (and so between
/// cores), the closest user-space model of the server's one-batch-at-a-time handoff, without
/// futex sleeps.
fn mtWorker(sh: *Shared, seed: u64) void {
    var rng: Rng = .{ .s = seed };
    var ids: [256]u32 = undefined;
    var local: u64 = 0;
    while (!sh.stop.load(.monotonic)) {
        for (ids[0..sh.batch]) |*id| id.* = @intCast(rng.below(sh.n));
        const t = sh.next_ticket.fetchAdd(1, .monotonic);
        while (sh.now_serving.load(.acquire) != t) std.atomic.spinLoopHint();
        for (ids[0..sh.batch]) |i| {
            const k = sh.keys[@as(usize, i) * key_len ..][0..key_len];
            const nr = sh.idx.set(sh.root, k, &sh.value) catch unreachable;
            sh.idx.release(sh.root);
            sh.root = nr;
        }
        sh.now_serving.store(t +% 1, .release);
        local += sh.batch;
    }
    _ = sh.ops.fetchAdd(local, .monotonic);
}

fn runMt(io: Io, out: *Io.Writer, gpa: Allocator, n: usize, nthreads: usize, batch: usize, seconds: u64) !void {
    var b = try setup(gpa, n, 1);
    defer teardown(&b);
    for (0..n) |i| {
        const nr = try b.idx.set(b.root, b.key(i), &b.value);
        b.idx.release(b.root);
        b.root = nr;
    }
    var sh: Shared = .{ .idx = b.idx, .root = b.root, .keys = b.keys, .n = n, .batch = batch };
    var threads: [64]std.Thread = undefined;
    const t0 = Io.Timestamp.now(io, .awake);
    for (0..nthreads) |i| threads[i] = try std.Thread.spawn(.{}, mtWorker, .{ &sh, 0x1234567 + i * 7919 });
    try io.sleep(.fromSeconds(@intCast(seconds)), .awake);
    sh.stop.store(true, .monotonic);
    for (threads[0..nthreads]) |t| t.join();
    const t1 = Io.Timestamp.now(io, .awake);
    b.root = sh.root; // the lock holder updated the shared root
    const ops: f64 = @floatFromInt(sh.ops.load(.monotonic));
    try out.print("  threads={d:<2} batch={d:<3} {d:>8.1} ns per UPDATE under the lock (aggregate: {d:.0} updates/s)\n", .{ nthreads, batch, nsBetween(t0, t1) / ops, ops / (nsBetween(t0, t1) / 1e9) });
    try out.flush();
}

pub fn main(init: std.process.Init) !void {
    var buf: [8192]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), init.io, &buf);
    const out = &fw.interface;
    defer out.flush() catch {};
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const mode = if (args.len > 1) args[1] else "counts";

    const uses_smp = init.gpa.vtable == std.heap.smp_allocator.vtable;
    try out.print("# RamusDB UPDATE investigation harness\n", .{});
    try out.print("optimize={s} link_libc={} init.gpa is SmpAllocator={}\n", .{ @tagName(builtin.mode), builtin.link_libc, uses_smp });
    try out.print("sizes: Node header 8 B, Slot 8 B, Entry header 12 B\n", .{});

    if (std.mem.eql(u8, mode, "counts")) {
        try printCounts(out, 100_000, 200_000);
        try printCounts(out, 1_000_000, 200_000);
    } else if (std.mem.eql(u8, mode, "timing")) {
        const n = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else 100_000;
        const m: usize = @min(n, 200_000);
        try runTiming(init.io, out, init.gpa, "init.gpa (what the server uses)", n, m, true);
        try runTiming(init.io, out, std.heap.smp_allocator, "std.heap.smp_allocator (what a Linux build without libc would use)", n, m, false);
        var fast: Fast = .{};
        try runTiming(init.io, out, fast.allocator(), "unlocked size-class freelist (allocator ablation)", n, m, false);
    } else if (std.mem.eql(u8, mode, "mt")) {
        const n = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else 100_000;
        try out.print("\n## Same UPDATE, executed by T threads in FIFO turns (ticket lock), {d} keys, init.gpa\n", .{n});
        for ([_]usize{ 16, 1 }) |batch| {
            for ([_]usize{ 1, 2, 4, 8 }) |t| try runMt(init.io, out, init.gpa, n, t, batch, 3);
        }
    } else if (std.mem.eql(u8, mode, "loop")) {
        const n = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else 100_000;
        const secs = if (args.len > 3) try std.fmt.parseInt(u64, args[3], 10) else 10;
        const which = if (args.len > 4) args[4] else "smp";
        if (std.mem.eql(u8, which, "fast")) {
            var fast: Fast = .{};
            try runLoop(init.io, out, fast.allocator(), n, secs);
        } else try runLoop(init.io, out, init.gpa, n, secs);
    } else {
        try out.print("unknown mode {s}\n", .{mode});
    }
}
