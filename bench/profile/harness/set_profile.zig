//! SET (new-key INSERT) cost investigation harness. Investigation tool, NOT part of the product.
//!
//! Two modules are linked and never mixed up:
//!   `engine`  the unmodified production Engine; every TIMING uses it.
//!   `inst`    a generated copy of trie_index.zig with counters (harness/make_instrumented_set.py);
//!             used for COUNTS only.
//!
//! Modes (argv):
//!   counts                         exact per-insert structural counts at several tree sizes
//!   timing <n> [libc|smp|fast]     index/engine timings at tree size n (allocator ablation)
//!   loop <n> <seconds> [alloc]     steady insert/restore loop (to attach `sample` to)
//!   micro                          hash / entry / table allocation micro-costs
//!
//! Build, run, before/after: bench/profile/index_bench.sh (it runs make_instrumented_set.py and
//! make_experiment_move.py, then zig build-exe with the modules engine, inst and mv).
//!
//! Insertion methodology (timing): the tree holds exactly n keys (ids 0..n). Each rep inserts a
//! batch of b FRESH keys (ids never used before in this process: every rep takes a new id range,
//! so no key is ever inserted twice and no insert is an overwrite), times only that loop, then
//! (untimed) deletes the batch again so the tree returns to exactly n keys (canonical shape:
//! same depth and fan-out every rep). Every timed batch is checked: dbsize grew by exactly b.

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

// --- helpers ------------------------------------------------------------------------------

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

fn nsBetween(a: Io.Timestamp, b: Io.Timestamp) f64 {
    return @floatFromInt(a.durationTo(b).toNanoseconds());
}

fn median(s: []f64) f64 {
    std.mem.sort(f64, s, {}, std.sort.asc(f64));
    return s[s.len / 2];
}

/// Counts allocator traffic (used by the counts mode; backing allocator is irrelevant there).
const Counting = struct {
    backing: Allocator,
    allocs: u64 = 0,
    frees: u64 = 0,
    bytes: u64 = 0,
    freed: u64 = 0,

    fn allocator(self: *Counting) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.backing.rawAlloc(len, alignment, ra) orelse return null;
        self.allocs += 1;
        self.bytes += len;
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

/// Single-threaded size-class freelist allocator WITHOUT locking: an estimate of the cheapest
/// plausible allocator, to size how much of an insert is allocator overhead (as in update_profile).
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

// --- part 1: exact structural counts ---------------------------------------------------------

const count_fields = [_][]const u8{
    "tables_visited", "tables_alloc",   "slots_alloc",   "entries_alloc", "slots_copied",  "retain_node",
    "retain_entry",   "release_node",   "release_entry", "hashes",        "ins_free_slot", "ins_free_slot_n",
    "ins_split",      "makepair_calls", "ins_bucket",    "ins_same_key",
};
const nf = count_fields.len;
const nc = nf + 4; // + allocs, bytes, frees, freed

fn snap(comptime Idx: type, c: *const Counting) [nc]u64 {
    var s: [nc]u64 = @splat(0);
    if (comptime @hasDecl(Idx, "prof")) {
        inline for (count_fields, 0..) |name, i| s[i] = @field(Idx.prof, name);
    }
    s[nf] = c.allocs;
    s[nf + 1] = c.bytes;
    s[nf + 2] = c.frees;
    s[nf + 3] = c.freed;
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
        self.depth[@min(after[0] - before[0], 19)] += 1;
        self.allocs[@min(after[nf] - before[nf], 39)] += 1;
    }
    fn avg(self: *const Acc, i: usize) f64 {
        return @as(f64, @floatFromInt(self.sum[i])) / @as(f64, @floatFromInt(self.ops));
    }
};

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

const CountResult = struct { allocs: u64, bytes: u64, frees: u64, freed: u64, live_len: usize, live_bytes: usize };

/// Inserts `m` fresh keys, one at a time, into a tree of exactly `n` keys. After each insert
/// the key is deleted again (not counted), so every insert meets a tree of exactly `n` keys.
/// `shared`: the old root stays alive (a fork's first SET): the counted op is `set` alone.
fn runCounts(comptime Idx: type, n: usize, m: usize, shared: bool, probe: bool, acc: *Acc) !CountResult {
    var c: Counting = .{ .backing = std.heap.smp_allocator };
    const idx = try Idx.create(c.allocator());
    var root = idx.emptyRoot();
    var kb: [key_len]u8 = undefined;
    const value: [value_len]u8 = @splat('v');
    for (0..n) |i| {
        makeKey(&kb, i);
        try setOp(idx, &root, &kb, &value);
    }
    for (0..m) |i| {
        makeKey(&kb, n + i);
        const before = snap(Idx, &c);
        // Engine.set first tries the in-place update (which, for a new key, hashes the key and
        // walks to the insertion point before returning ineligible).
        if (probe and (try idx.tryUpdateInPlace(root, &kb, &value)) != .ineligible) return error.InsertWasUpdate;
        const nr = try idx.set(root, &kb, &value);
        if (!shared) idx.release(root);
        acc.add(before, snap(Idx, &c));
        if (shared) {
            idx.release(nr); // the fork's root; `root` was never given up
        } else {
            root = nr;
            try delOp(idx, &root, &kb); // restore (not counted)
        }
    }
    if (root.len != n) return error.TreeNotRestored;
    const res: CountResult = .{ .allocs = c.allocs, .bytes = c.bytes, .frees = c.frees, .freed = c.freed, .live_len = root.len, .live_bytes = idx.stats.liveBytes() };
    idx.release(root);
    idx.deinit();
    return res;
}

const count_sizes = [_]usize{ 0, 100, 1_000, 10_000, 100_000, 1_000_000 };

fn printCounts(out: *Io.Writer) !void {
    // modes: 0 = Index.set + release (exclusive), 1 = shared root, 2 = Engine.set (probe + set + release)
    inline for (.{ 0, 1, 2 }) |mode| {
        const shared = mode == 1;
        const probe = mode == 2;
        var accs: [count_sizes.len]Acc = @splat(.{});
        var same = true;
        for (count_sizes, 0..) |n, si| {
            const m: usize = @min(@max(n, 2000), 100_000);
            const ri = try runCounts(inst, n, m, shared, probe, &accs[si]);
            var scratch: Acc = .{};
            const rp = try runCounts(Prod, n, m, shared, probe, &scratch);
            same = same and ri.allocs == rp.allocs and ri.bytes == rp.bytes and ri.frees == rp.frees and ri.freed == rp.freed and ri.live_len == rp.live_len and ri.live_bytes == rp.live_bytes;
        }
        try out.print("\n## Per-INSERT counts into a tree of exactly n keys ({d}-byte keys, {d}-byte values), averages\n", .{ key_len, value_len });
        try out.print("## {s}\n\n", .{switch (mode) {
            0 => "EXCLUSIVE: Index.set then release(old) (the persistent insert; what Engine.set falls back to)",
            1 => "SHARED root: old version stays alive, nothing is released (first SET on a fork)",
            else => "ENGINE: tryUpdateInPlace probe (ineligible for a new key) + Index.set + release(old) = Engine.set of a new key",
        }});
        try out.print("{s:<44}", .{"n ="});
        for (count_sizes) |n| try out.print("{d:>11}", .{n});
        try out.print("\n", .{});
        const rows = [_]struct { name: []const u8, idx: usize }{
            .{ .name = "tables entered (path depth)", .idx = 0 },
            .{ .name = "tables allocated", .idx = 1 },
            .{ .name = "slots in allocated tables", .idx = 2 },
            .{ .name = "entries allocated", .idx = 3 },
            .{ .name = "slots copied and retained (copyRetain)", .idx = 4 },
            .{ .name = "refcount ++ on tables", .idx = 5 },
            .{ .name = "refcount ++ on entries", .idx = 6 },
            .{ .name = "release calls on tables", .idx = 7 },
            .{ .name = "release calls on entries", .idx = 8 },
            .{ .name = "hash calls", .idx = 9 },
            .{ .name = "makePair calls (extra tables of a split)", .idx = 13 },
            .{ .name = "allocator alloc calls", .idx = nf },
            .{ .name = "requested bytes allocated", .idx = nf + 1 },
            .{ .name = "allocator free calls", .idx = nf + 2 },
            .{ .name = "requested bytes freed", .idx = nf + 3 },
        };
        for (rows) |r| {
            try out.print("{s:<44}", .{r.name});
            for (&accs) |*a| try out.print("{d:>11.2}", .{a.avg(r.idx)});
            try out.print("\n", .{});
        }
        try out.print("{s:<44}", .{"share landing in a FREE slot (table +1 slot)"});
        for (&accs) |*a| try out.print("{d:>10.1}%", .{100 * a.avg(10)});
        try out.print("\n{s:<44}", .{"  avg slots of that table before the insert"});
        for (&accs) |*a| {
            const f = a.avg(10);
            try out.print("{d:>11.2}", .{if (f > 0) a.avg(11) / f else 0});
        }
        try out.print("\n{s:<44}", .{"share that SPLIT an occupied slot (makePair)"});
        for (&accs) |*a| try out.print("{d:>10.1}%", .{100 * a.avg(12)});
        try out.print("\n{s:<44}", .{"share reaching a hash-exhausted bucket"});
        for (&accs) |*a| try out.print("{d:>10.1}%", .{100 * a.avg(14)});
        try out.print("\n{s:<44}", .{"inserts that were really overwrites (must be 0)"});
        for (&accs) |*a| try out.print("{d:>11.0}", .{a.avg(15) * @as(f64, @floatFromInt(a.ops))});
        try out.print("\n", .{});
        if (!shared) {
            for ([_]usize{ 4, 5 }) |si| {
                try out.print("Path-depth histogram, n={d} (tables entered -> share):", .{count_sizes[si]});
                for (accs[si].depth, 0..) |cnt, d| {
                    if (cnt != 0) try out.print(" {d}:{d:.1}%", .{ d, 100.0 * @as(f64, @floatFromInt(cnt)) / @as(f64, @floatFromInt(accs[si].ops)) });
                }
                try out.print("\nAllocator calls per insert histogram, n={d}:", .{count_sizes[si]});
                for (accs[si].allocs, 0..) |cnt, k| {
                    if (cnt != 0) try out.print(" {d}:{d:.1}%", .{ k, 100.0 * @as(f64, @floatFromInt(cnt)) / @as(f64, @floatFromInt(accs[si].ops)) });
                }
                try out.print("\n", .{});
            }
        }
        try out.print("Instrumented copy == production allocation behaviour: {s}\n", .{if (same) "YES" else "NO - MEASUREMENT INVALID"});
    }
}

// --- part 2: timing ---------------------------------------------------------------------------

const Stat = struct {
    allocs: usize,
    frees: usize,
    bytes: usize,
    freed: usize,
    fn of(s: anytype) Stat {
        return .{ .allocs = s.allocs, .frees = s.frees, .bytes = s.alloc_bytes, .freed = s.freed_bytes };
    }
};

/// A counter that older sources do not have (reads 0 there), so this harness also builds against
/// a baseline checkout (index_bench.sh build --src) that predates the in-place INSERT/DEL work.
fn statField(s: anytype, comptime name: []const u8) usize {
    return if (@hasField(@TypeOf(s), name)) @field(s, name) else 0;
}

const Window = struct {
    allocs: usize = 0,
    frees: usize = 0,
    bytes: usize = 0,
    freed: usize = 0,
    fn add(w: *Window, a: Stat, b: Stat) void {
        w.allocs += b.allocs - a.allocs;
        w.frees += b.frees - a.frees;
        w.bytes += b.bytes - a.bytes;
        w.freed += b.freed - a.freed;
    }
};

const T = struct {
    io: Io,
    out: *Io.Writer,
    gpa: Allocator,
    n: usize,
    b: usize,
    reps: usize,
    keys: []u8,
    value: [value_len]u8 = @splat('v'),

    fn key(t: *const T, id: usize) []const u8 {
        return t.keys[id * key_len ..][0..key_len];
    }
    /// First id of the fresh range used by rep `r` (two ranges of b ids per rep).
    fn base(t: *const T, r: usize) usize {
        return t.n + r * 2 * t.b;
    }
    fn totalIds(t: *const T) usize {
        return t.n + (t.reps + 1) * 2 * t.b;
    }

    fn report(t: *const T, label: []const u8, samples: []f64, ops_per_rep: usize, w: Window, ip: ?[3]usize, note: []const u8) !void {
        const lo = std.mem.min(f64, samples);
        const hi = std.mem.max(f64, samples);
        const med = median(samples);
        const ops = @as(f64, @floatFromInt(ops_per_rep * samples.len));
        try t.out.print("  {s:<56} {d:>7.1} ns/op (min {d:.1}, max {d:.1})  allocs {d:.3}  frees {d:.3}  bytes {d:.1}  freed {d:.1}", .{
            label,                                   med,                                    lo,                                     hi,
            @as(f64, @floatFromInt(w.allocs)) / ops, @as(f64, @floatFromInt(w.frees)) / ops, @as(f64, @floatFromInt(w.bytes)) / ops, @as(f64, @floatFromInt(w.freed)) / ops,
        });
        if (ip) |p| try t.out.print("  inplace_inserts {d} inplace_updates {d} fallbacks {d}", .{ p[0], p[1], p[2] });
        try t.out.print("{s}\n", .{note});
    }
};

fn timeUpd(t: *const T, idx: *Prod, rp: *Prod.Root, order: []const u32, rounds: usize, comptime use_set: bool) !f64 {
    const t0 = stampNow(t);
    for (0..rounds) |_| for (order) |i| {
        if (use_set) {
            if ((try idx.trySetInPlace(rp, t.key(i), &t.value)) != .updated) return error.BadUpdate;
        } else {
            if ((try idx.tryUpdateInPlace(rp.*, t.key(i), &t.value)) != .done) return error.BadUpdate;
        }
    };
    return nsBetween(t0, stampNow(t)) / @as(f64, @floatFromInt(rounds * order.len));
}

fn eng(e: *Engine) *Prod {
    return e.index;
}

fn stampNow(t: *const T) Io.Timestamp {
    return Io.Timestamp.now(t.io, .awake);
}

fn runTiming(t: *T, gpa: Allocator) !void {
    const n = t.n;
    const b = t.b;
    const reps = t.reps;
    const out = t.out;

    var engine = try Engine.init(gpa);
    defer engine.deinit();

    // --- growth from empty: the dataset setup, timed per decade (context) ------------------------
    {
        try out.print("  growth from empty (Engine.set of ids 0..n, one pass; includes every table growth):\n", .{});
        var lo: usize = 0;
        var hi: usize = 100;
        while (lo < n) : ({
            lo = hi;
            hi *= 10;
        }) {
            const end = @min(hi, n);
            const before = Stat.of(engine.index.stats);
            const t0 = stampNow(t);
            for (lo..end) |i| try engine.set(main_branch, t.key(i), &t.value);
            const t1 = stampNow(t);
            const after = Stat.of(engine.index.stats);
            const cnt: f64 = @floatFromInt(end - lo);
            try out.print("    ids [{d:>8},{d:>8})  {d:>7.1} ns/insert  allocs {d:.2} frees {d:.2} bytes {d:.0}\n", .{
                lo,                                                        end,                                                       nsBetween(t0, t1) / cnt, @as(f64, @floatFromInt(after.allocs - before.allocs)) / cnt,
                @as(f64, @floatFromInt(after.frees - before.frees)) / cnt, @as(f64, @floatFromInt(after.bytes - before.bytes)) / cnt,
            });
        }
    }
    if ((try engine.dbsize(main_branch)) != n) return error.BadSetup;

    var samples = try gpa.alloc(f64, reps);
    defer gpa.free(samples);

    // --- context: GET / UPDATE / DEL on the same tree ----------------------------------------------
    {
        const probe = @min(n, 100_000);
        const rounds = @max(1, 50_000 / @max(probe, 1));
        const order = try gpa.alloc(u32, probe);
        defer gpa.free(order);
        var rng: Rng = .{ .s = 0xD1B54A32D192ED03 };
        for (order) |*o| o.* = @intCast(rng.below(@max(n, 1)));
        if (n > 0) {
            var sink: usize = 0;
            // GET existing
            for (0..reps + 1) |rep| {
                const t0 = stampNow(t);
                for (0..rounds) |_| for (order) |i| {
                    sink +%= (try engine.get(main_branch, t.key(i))).?.len;
                };
                const t1 = stampNow(t);
                if (rep > 0) samples[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(rounds * probe));
            }
            try t.report("GET existing (Engine.get)", samples, rounds * probe, .{}, null, "");
            // GET miss with FRESH ids: the traversal an insert must do before it changes anything
            for (0..reps + 1) |rep| {
                const t0 = stampNow(t);
                for (0..rounds) |_| for (order) |i| {
                    sink +%= @intFromBool((try engine.get(main_branch, t.key(t.n + (i % t.b) + rep * 0))) == null);
                };
                const t1 = stampNow(t);
                if (rep > 0) samples[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(rounds * probe));
            }
            try t.report("GET miss, fresh key (traversal only)", samples, rounds * probe, .{}, null, "");
            // UPDATE existing, exclusive (in place)
            var w: Window = .{};
            for (0..reps + 1) |rep| {
                const a = Stat.of(engine.index.stats);
                const t0 = stampNow(t);
                for (0..rounds) |_| for (order) |i| try engine.set(main_branch, t.key(i), &t.value);
                const t1 = stampNow(t);
                if (rep > 0) {
                    samples[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(rounds * probe));
                    w.add(a, Stat.of(engine.index.stats));
                }
            }
            try t.report("UPDATE existing (Engine.set, exclusive, in place)", samples, rounds * probe, w, null, "");
            // Same process, same root, interleaved batches (alternating order): the old update walk
            // against the combined set walk, so binary layout and machine drift cancel out.
            // (Only when the source under test has Index.trySetInPlace.)
            if (comptime @hasDecl(Prod, "trySetInPlace")) {
                const idx = engine.index;
                const rp = &engine.branches.getPtr(main_branch).?.root;
                const sa = try gpa.alloc(f64, reps);
                defer gpa.free(sa);
                const sb = try gpa.alloc(f64, reps);
                defer gpa.free(sb);
                for (0..reps + 1) |rep| {
                    var ta: f64 = undefined;
                    var tb: f64 = undefined;
                    if (rep % 2 == 0) {
                        ta = try timeUpd(t, idx, rp, order, rounds, false);
                        tb = try timeUpd(t, idx, rp, order, rounds, true);
                    } else {
                        tb = try timeUpd(t, idx, rp, order, rounds, true);
                        ta = try timeUpd(t, idx, rp, order, rounds, false);
                    }
                    if (rep > 0) {
                        sa[rep - 1] = ta;
                        sb[rep - 1] = tb;
                    }
                }
                try t.report("UPDATE existing, Index.tryUpdateInPlace (old walk, A/B)", sa, rounds * probe, .{}, null, "");
                try t.report("UPDATE existing, Index.trySetInPlace (combined walk, A/B)", sb, rounds * probe, .{}, null, "");
            }
            std.mem.doNotOptimizeAway(sink);
        }
    }

    // --- INSERT, exclusive Engine ------------------------------------------------------------------
    {
        var w: Window = .{};
        var fb_total: usize = 0;
        var ipu_total: usize = 0;
        var ipi_total: usize = 0;
        for (0..reps + 1) |rep| {
            const id0 = t.base(rep);
            const s0 = engine.index.stats;
            const a = Stat.of(s0);
            const t0 = stampNow(t);
            for (0..b) |i| try engine.set(main_branch, t.key(id0 + i), &t.value);
            const t1 = stampNow(t);
            const s1 = engine.index.stats;
            if ((try engine.dbsize(main_branch)) != n + b) return error.NotAllNewKeys;
            if (rep > 0) {
                samples[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(b));
                w.add(a, Stat.of(s1));
                fb_total += statField(s1, "in_place_fallbacks") - statField(s0, "in_place_fallbacks");
                ipu_total += statField(s1, "in_place_updates") - statField(s0, "in_place_updates");
                ipi_total += statField(s1, "in_place_inserts") - statField(s0, "in_place_inserts");
            }
            for (0..b) |i| _ = try engine.del(main_branch, t.key(id0 + i)); // restore, untimed
            if ((try engine.dbsize(main_branch)) != n) return error.NotRestored;
        }
        try t.report("INSERT new key, exclusive (Engine.set)", samples, b, w, .{ ipi_total, ipu_total, fb_total }, "");
    }

    // --- INSERT, persistent Index.set + release (exclusive root) ------------------------------------
    {
        const idx = engine.index;
        var root = idx.emptyRoot();
        for (0..n) |i| {
            const nr = try idx.set(root, t.key(i), &t.value);
            idx.release(root);
            root = nr;
        }
        var w: Window = .{};
        for (0..reps + 1) |rep| {
            const id0 = t.base(rep);
            const a = Stat.of(idx.stats);
            const t0 = stampNow(t);
            for (0..b) |i| {
                const nr = try idx.set(root, t.key(id0 + i), &t.value);
                idx.release(root);
                root = nr;
            }
            const t1 = stampNow(t);
            if (rep > 0) {
                samples[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(b));
                w.add(a, Stat.of(idx.stats));
            }
            if (root.len != n + b) return error.NotAllNewKeys;
            for (0..b) |i| {
                const nr = try idx.delete(root, t.key(id0 + i));
                idx.release(root);
                root = nr;
            }
        }
        try t.report("INSERT new key, persistent (Index.set + release old)", samples, b, w, null, "");

        // Cost split: build only (old roots kept alive), then release them. Valid only where build + release ~ inline.
        const roots = try gpa.alloc(@TypeOf(root), b + 1);
        defer gpa.free(roots);
        var build_s = try gpa.alloc(f64, reps);
        defer gpa.free(build_s);
        var rel_s = try gpa.alloc(f64, reps);
        defer gpa.free(rel_s);
        for (0..reps + 1) |rep| {
            const id0 = t.base(rep);
            roots[0] = root;
            const t0 = stampNow(t);
            for (0..b) |i| roots[i + 1] = try idx.set(roots[i], t.key(id0 + i), &t.value);
            const t1 = stampNow(t);
            for (0..b) |i| idx.release(roots[i]);
            const t2 = stampNow(t);
            root = roots[b];
            if (rep > 0) {
                build_s[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(b));
                rel_s[rep - 1] = nsBetween(t1, t2) / @as(f64, @floatFromInt(b));
            }
            for (0..b) |i| {
                const nr = try idx.delete(root, t.key(id0 + i));
                idx.release(root);
                root = nr;
            }
        }
        try t.report("SPLIT: Index.set only (old roots kept alive)", build_s, b, .{}, null, "");
        try t.report("SPLIT: release of the superseded roots", rel_s, b, .{}, null, "");
        idx.release(root);
    }

    // --- INSERT, in place (Index.tryInsertInPlace, exclusive root) -----------------------------------
    // Same methodology as the persistent row above: n keys, batches of FRESH ids, restore untimed
    // (here by in-place delete), root exclusive throughout. Skipped when the source under test has no
    // Index.tryInsertInPlace / tryDeleteInPlace (a baseline build).
    if (comptime @hasDecl(Prod, "tryInsertInPlace") and @hasDecl(Prod, "tryDeleteInPlace")) {
        const idx = engine.index;
        var root = idx.emptyRoot();
        for (0..n) |i| {
            const nr = try idx.set(root, t.key(i), &t.value);
            idx.release(root);
            root = nr;
        }
        var w: Window = .{};
        var inserted: usize = 0;
        for (0..reps + 1) |rep| {
            const id0 = t.base(rep);
            const a = Stat.of(idx.stats);
            const t0 = stampNow(t);
            for (0..b) |i| {
                if ((try idx.tryInsertInPlace(&root, t.key(id0 + i), &t.value)) != .inserted) return error.NotInPlace;
            }
            const t1 = stampNow(t);
            if (rep > 0) {
                samples[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(b));
                w.add(a, Stat.of(idx.stats));
                inserted += b;
            }
            if (root.len != n + b) return error.NotAllNewKeys;
            for (0..b) |i| {
                if ((try idx.tryDeleteInPlace(&root, t.key(id0 + i))) != .removed) return error.NotRestored;
            }
            if (root.len != n) return error.NotRestored;
        }
        try t.report("INSERT new key, in place (Index.tryInsertInPlace, exclusive root)", samples, b, w, null, "");
        idx.release(root);
    }

    // --- INSERT with a fully shared root: B forks, one new-key SET each -----------------------------
    {
        const names = try gpa.alloc([16]u8, b);
        defer gpa.free(names);
        const ns = try gpa.alloc([]const u8, b);
        defer gpa.free(ns);
        for (names, 0..) |*nm, i| ns[i] = std.fmt.bufPrint(nm, "f{d}", .{i}) catch unreachable;
        var w: Window = .{};
        for (0..reps + 1) |rep| {
            const id0 = t.base(rep);
            for (ns) |nm| try engine.createBranch(nm, main_branch);
            const a = Stat.of(engine.index.stats);
            const t0 = stampNow(t);
            for (ns, 0..) |nm, i| try engine.set(nm, t.key(id0 + i), &t.value);
            const t1 = stampNow(t);
            const z = Stat.of(engine.index.stats);
            if ((try engine.dbsize(ns[0])) != n + 1) return error.NotAllNewKeys;
            if (rep > 0) {
                samples[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(b));
                w.add(a, z);
            }
            for (ns) |nm| try engine.deleteBranch(nm);
        }
        try t.report("INSERT new key, fully shared root (1 SET per fork)", samples, b, w, null, "");
    }

    // --- INSERT sustained on a fork (parent alive) --------------------------------------------------
    {
        var w: Window = .{};
        for (0..reps + 1) |rep| {
            const id0 = t.base(rep);
            try engine.createBranch("fork", main_branch);
            const a = Stat.of(engine.index.stats);
            const t0 = stampNow(t);
            for (0..b) |i| try engine.set("fork", t.key(id0 + i), &t.value);
            const t1 = stampNow(t);
            const z = Stat.of(engine.index.stats);
            if ((try engine.dbsize("fork")) != n + b) return error.NotAllNewKeys;
            if (rep > 0) {
                samples[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(b));
                w.add(a, z);
            }
            try engine.deleteBranch("fork");
        }
        try t.report("INSERT new key, sustained on a fork (parent alive)", samples, b, w, null, "");
    }

    // --- INSERT on the parent after branching, then after the fork is dropped -------------------------
    {
        var w7: Window = .{};
        var w8: Window = .{};
        var s8 = try gpa.alloc(f64, reps);
        defer gpa.free(s8);
        for (0..reps + 1) |rep| {
            const id0 = t.base(rep);
            try engine.createBranch("snap", main_branch);
            const a = Stat.of(engine.index.stats);
            const t0 = stampNow(t);
            for (0..b) |i| try engine.set(main_branch, t.key(id0 + i), &t.value);
            const t1 = stampNow(t);
            const z = Stat.of(engine.index.stats);
            try engine.deleteBranch("snap"); // exclusivity regained
            const a2 = Stat.of(engine.index.stats);
            const t2 = stampNow(t);
            for (0..b) |i| try engine.set(main_branch, t.key(id0 + b + i), &t.value);
            const t3 = stampNow(t);
            const z2 = Stat.of(engine.index.stats);
            if ((try engine.dbsize(main_branch)) != n + 2 * b) return error.NotAllNewKeys;
            if (rep > 0) {
                samples[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(b));
                s8[rep - 1] = nsBetween(t2, t3) / @as(f64, @floatFromInt(b));
                w7.add(a, z);
                w8.add(a2, z2);
            }
            for (0..2 * b) |i| _ = try engine.del(main_branch, t.key(id0 + i));
            if ((try engine.dbsize(main_branch)) != n) return error.NotRestored;
        }
        try t.report("INSERT new key, parent after branching (fork alive)", samples, b, w7, null, "");
        try t.report("INSERT new key, after dropping the fork (exclusive again)", s8, b, w8, null, "");
    }

    // --- modelled lower bound of a hypothetical in-place insert ---------------------------------------
    // NOT an implementation: what such a fast path would still have to pay at minimum, built from
    // the same allocator and the real traversal: lookup of the fresh key (a miss walk), ONE new
    // table (the leaf table plus a slot, modelled as 64 B with a 56 B copy), ONE entry (92 B with
    // key and value copied), and freeing the old table (modelled as freeing the previous op's table).
    {
        const kept = try gpa.alloc([]align(8) u8, b);
        defer gpa.free(kept);
        var sink: usize = 0;
        for (0..reps + 1) |rep| {
            const id0 = t.base(rep);
            var prev_t: ?[]align(8) u8 = null;
            const t0 = stampNow(t);
            for (0..b) |i| {
                const k = t.key(id0 + i);
                sink +%= @intFromBool((try engine.get(main_branch, k)) == null);
                const tb = try gpa.alignedAlloc(u8, .@"8", 64);
                @memset(tb[0..56], 1);
                const e = try gpa.alignedAlloc(u8, .@"8", 12 + key_len + value_len);
                @memcpy(e[12..][0..key_len], k);
                @memcpy(e[12 + key_len ..][0..value_len], &t.value);
                if (prev_t) |p| gpa.free(p);
                prev_t = tb;
                kept[i] = e;
            }
            const t1 = stampNow(t);
            if (prev_t) |p| gpa.free(p);
            for (kept) |e| gpa.free(e);
            if (rep > 0) samples[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(b));
        }
        std.mem.doNotOptimizeAway(sink);
        try t.report("MODEL lower bound, in-place insert (walk + 1 table + 1 entry)", samples, b, .{}, null, "  [hypothetical, not an implementation]");
    }

    try out.print("\n# done n={d} liveBytes={d} dbsize={d}\n", .{ n, engine.index.stats.liveBytes(), try engine.dbsize(main_branch) });
}

fn timingMain(io: Io, out: *Io.Writer, gpa: Allocator, n: usize, alloc_name: []const u8) !void {
    const b: usize = @max(n / 10, 10);
    const reps: usize = std.math.clamp(1_000_000 / b, 7, 2001);
    var t: T = .{ .io = io, .out = out, .gpa = gpa, .n = n, .b = b, .reps = reps, .keys = undefined };
    t.keys = try std.heap.page_allocator.alloc(u8, t.totalIds() * key_len);
    defer std.heap.page_allocator.free(t.keys);
    for (0..t.totalIds()) |i| makeKey(t.keys[i * key_len ..][0..key_len], i);
    try out.print("# set_profile timing n={d} batch={d} reps={d} (rep 0 discarded) optimize={s} allocator={s}\n", .{ n, b, reps, @tagName(builtin.mode), alloc_name });
    try out.print("# keys={d}B values={d}B; each batch inserts fresh ids (never reused in this process); tree restored to n keys after each batch\n\n", .{ key_len, value_len });
    try runTiming(&t, gpa);
}

// --- part 2b: the "move" model (see make_experiment_move.py) --------------------------------------------

/// Same tree, same keys, alternating batches: production persistent insert (set + release, with
/// retain/release traffic) vs the move-model copy (identical table rebuilding, no sibling
/// refcount traffic). Roots are handed between the two type-identical modules by pointer cast.
fn moveMain(io: Io, out: *Io.Writer, gpa: Allocator, n: usize, alloc_name: []const u8) !void {
    const mv = @import("mv");
    const b: usize = @max(n / 10, 10);
    const reps: usize = std.math.clamp(1_000_000 / b, 7, 301);
    const total = n + (reps + 1) * 2 * b;
    const keys = try std.heap.page_allocator.alloc(u8, total * key_len);
    defer std.heap.page_allocator.free(keys);
    for (0..total) |i| makeKey(keys[i * key_len ..][0..key_len], i);
    const value: [value_len]u8 = @splat('v');
    const kk = struct {
        fn at(ks: []const u8, id: usize) []const u8 {
            return ks[id * key_len ..][0..key_len];
        }
    };
    comptime {
        if (@sizeOf(Prod.Root) != @sizeOf(mv.Root)) @compileError("Root layouts differ");
    }
    if (comptime !@hasDecl(Prod, "tryDeleteInPlace")) {
        try out.print("move mode restores the tree with Index.tryDeleteInPlace, which this source does not have\n", .{});
        return;
    }

    const pidx = try Prod.create(gpa);
    const midx = try mv.create(gpa);
    var proot = pidx.emptyRoot();
    for (0..n) |i| {
        const nr = try pidx.set(proot, kk.at(keys, i), &value);
        pidx.release(proot);
        proot = nr;
    }
    var mroot: mv.Root = .{ .node = @ptrCast(proot.node), .len = proot.len };
    var ps = try gpa.alloc(f64, reps);
    defer gpa.free(ps);
    var ms = try gpa.alloc(f64, reps);
    defer gpa.free(ms);
    try out.print("# set_profile move n={d} batch={d} reps={d} (rep 0 discarded) allocator={s}\n", .{ n, b, reps, alloc_name });
    for (0..reps + 1) |rep| {
        const id0 = n + rep * 2 * b;
        // production persistent insert
        const t0 = Io.Timestamp.now(io, .awake);
        for (0..b) |i| {
            const nr = try pidx.set(proot, kk.at(keys, id0 + i), &value);
            pidx.release(proot);
            proot = nr;
        }
        const t1 = Io.Timestamp.now(io, .awake);
        if (proot.len != n + b) return error.NotAllNewKeys;
        for (0..b) |i| _ = try pidx.tryDeleteInPlace(&proot, kk.at(keys, id0 + i));
        if (proot.len != n) return error.NotRestored;
        // move model on the same tree
        mroot = .{ .node = @ptrCast(proot.node), .len = proot.len };
        const t2 = Io.Timestamp.now(io, .awake);
        for (0..b) |i| {
            const nr = try midx.set(mroot, kk.at(keys, id0 + b + i), &value);
            midx.release(mroot);
            mroot = nr;
        }
        const t3 = Io.Timestamp.now(io, .awake);
        if (mroot.len != n + b) return error.NotAllNewKeys;
        for (0..b) |i| _ = try midx.tryDeleteInPlace(&mroot, kk.at(keys, id0 + b + i));
        if (mroot.len != n) return error.NotRestored;
        proot = .{ .node = @ptrCast(mroot.node), .len = mroot.len };
        if (rep > 0) {
            ps[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(b));
            ms[rep - 1] = nsBetween(t2, t3) / @as(f64, @floatFromInt(b));
        }
    }
    const pm = median(ps);
    const mm = median(ms);
    try out.print("  persistent insert, production (retain + release cascade)   {d:>7.1} ns/op (min {d:.1}, max {d:.1})\n", .{ pm, std.mem.min(f64, ps), std.mem.max(f64, ps) });
    try out.print("  persistent insert, MOVE model (tables rebuilt, no sibling refcounts) {d:>7.1} ns/op (min {d:.1}, max {d:.1})\n", .{ mm, std.mem.min(f64, ms), std.mem.max(f64, ms) });
    try out.print("  refcount traffic share of the production insert   {d:.1} %\n", .{100 * (pm - mm) / pm});
    // leak the (valid but model-owned) tree on purpose: releasing it with production code would
    // double-free nothing but the model leaked removed entries, so liveBytes would not match.
}

// --- part 3: loop for `sample` ------------------------------------------------------------------------

fn loopMain(io: Io, out: *Io.Writer, gpa: Allocator, n: usize, seconds: usize) !void {
    const b: usize = @max(n / 10, 10);
    var engine = try Engine.init(gpa);
    defer engine.deinit();
    const total = n + 2 * b;
    const keys = try std.heap.page_allocator.alloc(u8, total * key_len);
    defer std.heap.page_allocator.free(keys);
    for (0..total) |i| makeKey(keys[i * key_len ..][0..key_len], i);
    const value: [value_len]u8 = @splat('v');
    for (0..n) |i| try engine.set(main_branch, keys[i * key_len ..][0..key_len], &value);
    try out.print("loop ready n={d} batch={d}; inserting fresh keys, restoring with in-place DEL\n", .{ n, b });
    try out.flush();
    const t_end = Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(@intCast(seconds)));
    var inserts: usize = 0;
    var ins_ns: f64 = 0;
    while (Io.Timestamp.now(io, .awake).nanoseconds < t_end.nanoseconds) {
        const t0 = Io.Timestamp.now(io, .awake);
        for (n..n + b) |i| try engine.set(main_branch, keys[i * key_len ..][0..key_len], &value);
        const t1 = Io.Timestamp.now(io, .awake);
        for (n..n + b) |i| _ = try engine.del(main_branch, keys[i * key_len ..][0..key_len]);
        inserts += b;
        ins_ns += nsBetween(t0, t1);
    }
    try out.print("loop done: {d} inserts, {d:.1} ns/insert (timed part only)\n", .{ inserts, ins_ns / @as(f64, @floatFromInt(inserts)) });
}

// --- part 4: micro costs -------------------------------------------------------------------------------

fn microMain(io: Io, out: *Io.Writer, gpa: Allocator) !void {
    const iters: usize = 2_000_000;
    var kb: [key_len]u8 = undefined;
    var sink: u64 = 0;
    var s: [7]f64 = undefined;
    // Wyhash of a 16-byte key
    for (&s) |*x| {
        const t0 = Io.Timestamp.now(io, .awake);
        for (0..iters) |i| {
            makeKey(&kb, i);
            sink +%= std.hash.Wyhash.hash(0, &kb);
        }
        x.* = nsBetween(t0, Io.Timestamp.now(io, .awake)) / @as(f64, @floatFromInt(iters));
    }
    const with_fmt = median(&s);
    for (&s) |*x| {
        const t0 = Io.Timestamp.now(io, .awake);
        for (0..iters) |i| {
            makeKey(&kb, i);
            sink +%= kb[15];
        }
        x.* = nsBetween(t0, Io.Timestamp.now(io, .awake)) / @as(f64, @floatFromInt(iters));
    }
    const fmt_only = median(&s);
    try out.print("  Wyhash 16 B key (hash alone, key formatting subtracted)  {d:.2} ns  (with formatting {d:.2}, formatting alone {d:.2})\n", .{ with_fmt - fmt_only, with_fmt, fmt_only });

    // alloc + memcpy + free of an entry-sized block (92 B) and of a table-sized block (64 B), steady state
    const val: [value_len]u8 = @splat('v');
    makeKey(&kb, 7);
    for (&s) |*x| {
        const t0 = Io.Timestamp.now(io, .awake);
        for (0..iters) |_| {
            const e = try gpa.alignedAlloc(u8, .@"4", 12 + key_len + value_len);
            @memcpy(e[12..][0..key_len], &kb);
            @memcpy(e[12 + key_len ..][0..value_len], &val);
            sink +%= e[20];
            gpa.free(e);
        }
        x.* = nsBetween(t0, Io.Timestamp.now(io, .awake)) / @as(f64, @floatFromInt(iters));
    }
    try out.print("  entry-sized block: alloc 92 B + copy key/value + free (hot, same block)  {d:.1} ns\n", .{median(&s)});
    for (&s) |*x| {
        const t0 = Io.Timestamp.now(io, .awake);
        for (0..iters) |_| {
            const e = try gpa.alignedAlloc(u8, .@"8", 64);
            @memset(e, 1);
            std.mem.doNotOptimizeAway(e.ptr); // the compiler removes an unobserved alloc/free pair
            sink +%= e[20];
            gpa.free(e);
        }
        x.* = nsBetween(t0, Io.Timestamp.now(io, .awake)) / @as(f64, @floatFromInt(iters));
    }
    try out.print("  table-sized block: alloc 64 B + fill + free (hot, same block)  {d:.1} ns\n", .{median(&s)});
    const keep8 = try gpa.alloc([]align(8) u8, 500_000);
    defer gpa.free(keep8);
    var s_alloc: [7]f64 = undefined;
    for (&s, &s_alloc) |*x, *y| {
        const t0 = Io.Timestamp.now(io, .awake);
        for (keep8) |*p| {
            const e = try gpa.alignedAlloc(u8, .@"8", 64);
            @memset(e, 1);
            std.mem.doNotOptimizeAway(e.ptr);
            p.* = e;
        }
        const t1 = Io.Timestamp.now(io, .awake);
        for (keep8) |p| gpa.free(p);
        const t2 = Io.Timestamp.now(io, .awake);
        x.* = nsBetween(t0, t1) / @as(f64, @floatFromInt(keep8.len));
        y.* = nsBetween(t1, t2) / @as(f64, @floatFromInt(keep8.len));
    }
    try out.print("  table-sized block: alloc 64 B + fill, 500k kept live  {d:.1} ns;  free of those (in allocation order)  {d:.1} ns\n", .{ median(&s), median(&s_alloc) });
    // Retained entries (live set grows, free later): the alloc pattern of inserts that keep their entry
    const keep = try gpa.alloc([]align(4) u8, 500_000);
    defer gpa.free(keep);
    var s_free: [7]f64 = undefined;
    for (&s, &s_free) |*x, *y| {
        const t0 = Io.Timestamp.now(io, .awake);
        for (keep) |*p| {
            const e = try gpa.alignedAlloc(u8, .@"4", 12 + key_len + value_len);
            @memcpy(e[12..][0..key_len], &kb);
            @memcpy(e[12 + key_len ..][0..value_len], &val);
            p.* = e;
        }
        const t1 = Io.Timestamp.now(io, .awake);
        for (keep) |p| gpa.free(p);
        const t2 = Io.Timestamp.now(io, .awake);
        x.* = nsBetween(t0, t1) / @as(f64, @floatFromInt(keep.len));
        y.* = nsBetween(t1, t2) / @as(f64, @floatFromInt(keep.len));
    }
    try out.print("  entry-sized block: alloc 92 B + copy, 500k kept live  {d:.1} ns;  free of those (in allocation order)  {d:.1} ns\n", .{ median(&s), median(&s_free) });
    std.mem.doNotOptimizeAway(sink);
}

pub fn main(init: std.process.Init) !void {
    var buf: [16384]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), init.io, &buf);
    const out = &fw.interface;
    defer out.flush() catch {};

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const mode = if (args.len > 1) args[1] else "counts";
    const uses_smp = init.gpa.vtable == std.heap.smp_allocator.vtable;
    try out.print("# optimize={s} link_libc={} init.gpa is SmpAllocator={}\n", .{ @tagName(builtin.mode), builtin.link_libc, uses_smp });
    try out.print("# sizes: Node header 8 B, Slot 8 B, Entry header 12 B\n", .{});

    if (std.mem.eql(u8, mode, "counts")) {
        try printCounts(out);
    } else if (std.mem.eql(u8, mode, "move")) {
        const n: usize = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else 100_000;
        const which = if (args.len > 3) args[3] else "libc";
        var fast: Fast = .{};
        const gpa: Allocator = if (std.mem.eql(u8, which, "smp")) std.heap.smp_allocator else if (std.mem.eql(u8, which, "fast")) fast.allocator() else init.gpa;
        try moveMain(init.io, out, gpa, n, which);
    } else if (std.mem.eql(u8, mode, "micro")) {
        try microMain(init.io, out, init.gpa);
    } else if (std.mem.eql(u8, mode, "timing") or std.mem.eql(u8, mode, "loop")) {
        const n: usize = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else 100_000;
        const is_loop = std.mem.eql(u8, mode, "loop");
        const secs: usize = if (is_loop and args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 10;
        const which = if (args.len > (if (is_loop) @as(usize, 4) else 3)) args[if (is_loop) 4 else 3] else "libc";
        var fast: Fast = .{};
        const gpa: Allocator = if (std.mem.eql(u8, which, "smp")) std.heap.smp_allocator else if (std.mem.eql(u8, which, "fast")) fast.allocator() else init.gpa;
        if (is_loop) try loopMain(init.io, out, gpa, n, secs) else try timingMain(init.io, out, gpa, n, which);
    } else {
        try out.print("usage: set_profile counts | micro | timing <n> [libc|smp|fast] | loop <n> <seconds> [alloc]\n", .{});
    }
}
