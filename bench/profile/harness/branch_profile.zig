//! Branch-economics harness (Phase 6.2; measurement tool, NOT part of the product).
//!
//! Links only the unmodified production Engine (`-Mengine=src/engine/engine.zig`). Everything
//! it reports comes from instrumentation that already exists in production:
//!   * `engine.index.stats`   exact allocs / bytes / frees, in-place updates / inserts, and
//!                            `in_place_fallbacks` (= copy-on-write writes: Engine.set calls
//!                            the persistent `Index.set` exactly once per fallback);
//!   * `Index.census`         tables / rows / entries / bytes reachable from a set of roots,
//!                            counted once when shared (shared vs unique memory);
//! plus two things this harness adds around the Engine, never inside it:
//!   * `Counting`             an allocator wrapper that counts calls and asks libc how many
//!                            bytes malloc really handed out (`malloc_size`), so the numbers
//!                            include allocator rounding, not only requested bytes;
//!   * `footprint()`          the process's `phys_footprint` (macOS `task_info`).
//! Timing passes use the plain allocator (no wrapper) and no census; memory passes use the
//! wrapper and census and are never used for ns/op.
//!
//! Output: one record per line, `R <kind> key=value ...`; `summarize_branch.py` reads them.
//! Modes: fork | diverge | branches | discard   (see `usage`). Build and run: branch_bench.sh

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Engine = @import("engine");
const Index = @typeInfo(@FieldType(Engine, "index")).pointer.child;
const Stats = Index.Stats;

const key_len = 16; // rbench "small" profile, as in the other harnesses
const value_len = 64;
const main_branch = Engine.default_branch;

// --- helpers -------------------------------------------------------------------------------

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
    fn f01(self: *Rng) f64 {
        return @as(f64, @floatFromInt(self.next() >> 11)) / 9007199254740992.0;
    }
};

/// Zipfian ranks 0..n-1 (rank 0 most popular), the generator of Gray et al. used by YCSB.
const Zipf = struct {
    n: f64,
    alpha: f64,
    zetan: f64,
    eta: f64,
    half_pow: f64,

    fn init(n: usize, theta: f64) Zipf {
        var zetan: f64 = 0;
        var i: usize = 1;
        while (i <= n) : (i += 1) zetan += 1.0 / std.math.pow(f64, @floatFromInt(i), theta);
        const zeta2 = 1.0 + 1.0 / std.math.pow(f64, 2.0, theta);
        const nf: f64 = @floatFromInt(n);
        return .{
            .n = nf,
            .alpha = 1.0 / (1.0 - theta),
            .zetan = zetan,
            .eta = (1.0 - std.math.pow(f64, 2.0 / nf, 1.0 - theta)) / (1.0 - zeta2 / zetan),
            .half_pow = std.math.pow(f64, 0.5, theta),
        };
    }

    fn next(z: *const Zipf, rng: *Rng) usize {
        const u = rng.f01();
        const uz = u * z.zetan;
        if (uz < 1.0) return 0;
        if (uz < 1.0 + z.half_pow) return 1;
        const r = z.n * std.math.pow(f64, z.eta * u - z.eta + 1.0, z.alpha);
        const k: usize = @intFromFloat(r);
        return @min(k, @as(usize, @intFromFloat(z.n)) - 1);
    }
};

fn makeKey(buf: *[key_len]u8, i: usize) void {
    _ = std.fmt.bufPrint(buf, "k{d:0>15}", .{i}) catch unreachable;
}

fn nsBetween(a: Io.Timestamp, b: Io.Timestamp) u64 {
    return @intCast(a.durationTo(b).toNanoseconds());
}

fn perOp(total: u64, ops: usize) f64 {
    return @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(@max(ops, 1)));
}

fn perOpU(total: usize, ops: usize) f64 {
    return perOp(@intCast(total), ops);
}

/// Process footprint in bytes (macOS); 0 if unavailable.
fn footprint() u64 {
    if (builtin.os.tag != .macos) return 0;
    var info: std.c.task_vm_info_data_t = undefined;
    var count: std.c.mach_msg_type_number_t = std.c.TASK.VM.INFO_COUNT;
    const kr = std.c.task_info(std.c.mach_task_self(), std.c.TASK.VM.INFO, @ptrCast(&info), &count);
    return if (kr == 0) info.phys_footprint else 0;
}

/// Counts allocator traffic and the bytes libc really reserved (`malloc_size`).
const Counting = struct {
    backing: Allocator,
    allocs: u64 = 0,
    frees: u64 = 0,
    bytes_req: u64 = 0, // requested, cumulative
    live_req: u64 = 0,
    live_malloc: u64 = 0, // bytes malloc reserved for live blocks
    live_blocks: u64 = 0,

    fn allocator(self: *Counting) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn msize(p: [*]u8, len: usize) u64 {
        if (builtin.os.tag == .macos) return std.c.malloc_size(p);
        return std.mem.alignForward(usize, len, 16);
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.backing.rawAlloc(len, alignment, ra) orelse return null;
        self.allocs += 1;
        self.bytes_req += len;
        self.live_req += len;
        self.live_malloc += msize(p, len);
        self.live_blocks += 1;
        return p;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const old = msize(memory.ptr, memory.len);
        if (!self.backing.rawResize(memory, alignment, new_len, ra)) return false;
        self.live_req = self.live_req - memory.len + new_len;
        self.live_malloc = self.live_malloc - old + msize(memory.ptr, new_len);
        return true;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const old = msize(memory.ptr, memory.len);
        const p = self.backing.rawRemap(memory, alignment, new_len, ra) orelse return null;
        self.live_req = self.live_req - memory.len + new_len;
        self.live_malloc = self.live_malloc - old + msize(p, new_len);
        return p;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.live_malloc -= msize(memory.ptr, memory.len);
        self.backing.rawFree(memory, alignment, ra);
        self.frees += 1;
        self.live_req -= memory.len;
        self.live_blocks -= 1;
    }
};

fn initValue() [value_len]u8 {
    var v: [value_len]u8 = undefined;
    for (&v, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));
    return v;
}

fn populate(engine: *Engine, n: usize) !void {
    var kb: [key_len]u8 = undefined;
    var vb = initValue();
    for (0..n) |i| {
        makeKey(&kb, i);
        std.mem.writeInt(u64, vb[0..8], i, .little);
        try engine.set(main_branch, &kb, &vb);
    }
}

fn sortedMedian(xs: []u64) u64 {
    std.mem.sort(u64, xs, {}, std.sort.asc(u64));
    return xs[xs.len / 2];
}

fn pct(sorted: []const u64, p: f64) u64 {
    const i: usize = @intFromFloat(@floor(p * @as(f64, @floatFromInt(sorted.len - 1))));
    return sorted[i];
}

const Out = *Io.Writer;

// --- snapshots -------------------------------------------------------------------------------

/// Live memory right now, from three independent sources: the index's own exact counters
/// (requested bytes), the wrapper's `malloc_size` sum, and the process footprint.
fn emitLive(out: Out, e: *Engine, c: *const Counting) !void {
    const st = e.index.stats;
    try out.print(" live_idx={d} live_idx_allocs={d} mal_live={d} mal_blocks={d} foot={d}", .{ st.liveBytes(), st.liveAllocs(), c.live_malloc, c.live_blocks, footprint() });
}

fn emitCensus(out: Out, comptime prefix: []const u8, c: Index.Census) !void {
    try out.print(" {s}_tables={d} {s}_rows={d} {s}_entries={d} {s}_bytes={d} {s}_unshared_tables={d} {s}_unshared_rows={d}", .{
        prefix, c.tables, prefix, c.rows, prefix, c.entries, prefix, c.liveBytes(), prefix, c.unshared_tables, prefix, c.unshared_rows,
    });
}

/// One memory record: live counters first (the census allocates), then a census of each
/// branch in `per` alone and of all branches together. `all_matches_live` cross-checks the
/// index's exact live bytes against the walked bytes.
fn emitMem(out: Out, e: *Engine, c: *const Counting, fields: []const u8, per: []const []const u8) !void {
    try out.print("R mem {s}", .{fields});
    try emitLive(out, e, c);
    if (per.len == 2) {
        try emitCensus(out, "main", try e.index.census(&.{e.branches.get(per[0]).?.root}));
        try emitCensus(out, "dev", try e.index.census(&.{e.branches.get(per[1]).?.root}));
    }
    const all = try e.census();
    try emitCensus(out, "all", all);
    try out.print(" all_matches_live={d}\n", .{@intFromBool(all.liveBytes() == e.index.stats.liveBytes())});
}

// --- fork cost -------------------------------------------------------------------------------

/// Cost of one back-to-back pair of clock reads (mean, ns). On Apple Silicon the clock ticks
/// at 24 MHz, so single readings are quantized to about 41 ns.
fn clockCost(io: Io) f64 {
    const reps = 100_000;
    const t0 = Io.Timestamp.now(io, .awake);
    var sink: i96 = 0;
    for (0..reps) |_| sink +%= Io.Timestamp.now(io, .awake).nanoseconds;
    const t1 = Io.Timestamp.now(io, .awake);
    std.mem.doNotOptimizeAway(sink);
    return perOp(nsBetween(t0, t1), reps);
}

fn runFork(io: Io, plain: Allocator, out: Out, n: usize, rep: usize, nforks: usize, mem: bool) !void {
    var counting: Counting = .{ .backing = plain };
    var engine = try Engine.init(if (mem) counting.allocator() else plain);
    defer engine.deinit();
    const stats = &engine.index.stats;

    const tp0 = Io.Timestamp.now(io, .awake);
    try populate(&engine, n);
    const tp1 = Io.Timestamp.now(io, .awake);
    const live_idx = stats.liveBytes();
    const mal = counting.live_malloc;
    const root_nodes = (try engine.census()).tables;

    const names = try plain.alloc(u8, nforks * 8);
    defer plain.free(names);
    for (0..nforks) |i| _ = std.fmt.bufPrint(names[i * 8 ..][0..8], "f{d:0>7}", .{i}) catch unreachable;

    // B (first, so that the branch table still has to grow): all forks as one timed block.
    const s0 = stats.*;
    const c0 = counting;
    const tb0 = Io.Timestamp.now(io, .awake);
    for (0..nforks) |i| try engine.createBranch(names[i * 8 ..][0..8], main_branch);
    const tb1 = Io.Timestamp.now(io, .awake);
    const s1 = stats.*;
    const c1 = counting;
    const refs = engine.branches.get(main_branch).?.root.node.?.refs;
    const live_after = stats.liveBytes();

    const td0 = Io.Timestamp.now(io, .awake);
    for (0..nforks) |i| try engine.deleteBranch(names[i * 8 ..][0..8]);
    const td1 = Io.Timestamp.now(io, .awake);

    // A: each fork timed on its own (the branch table keeps its capacity, so no growth).
    const lat = try plain.alloc(u64, nforks);
    defer plain.free(lat);
    for (0..nforks) |i| {
        const nm = names[i * 8 ..][0..8];
        const t0 = Io.Timestamp.now(io, .awake);
        try engine.createBranch(nm, main_branch);
        const t1 = Io.Timestamp.now(io, .awake);
        lat[i] = nsBetween(t0, t1);
    }
    for (0..nforks) |i| try engine.deleteBranch(names[i * 8 ..][0..8]);
    std.mem.sort(u64, lat, {}, std.sort.asc(u64));

    try out.print("R fork pass={s} rep={d} n={d} populate_ns_key={d:.1} live_idx={d} mal_live={d} mal_per_key={d:.1} idx_tables={d}", .{
        if (mem) "mem" else "time", rep, n, perOp(nsBetween(tp0, tp1), n), live_idx, mal, perOp(mal, n), root_nodes,
    });
    try out.print(" forks={d} batch_ns_fork={d:.1} lat_min={d} lat_p50={d} lat_p90={d} lat_p99={d} lat_max={d} clock_pair_ns={d:.1}", .{
        nforks, perOp(nsBetween(tb0, tb1), nforks), lat[0], pct(lat, 0.5), pct(lat, 0.9), pct(lat, 0.99), lat[lat.len - 1], clockCost(io),
    });
    try out.print(" idx_allocs={d} idx_bytes={d} idx_live_delta={d} eng_allocs_fork={d:.2} eng_bytes_fork={d:.1} eng_mal_fork={d:.1} root_refs={d} del_batch_ns_fork={d:.1}\n", .{
        s1.allocs - s0.allocs,                      s1.alloc_bytes - s0.alloc_bytes,
        live_after - live_idx,                      perOp(c1.allocs - c0.allocs, nforks),
        perOp(c1.bytes_req - c0.bytes_req, nforks), perOp(c1.live_malloc - c0.live_malloc, nforks),
        refs,                                       perOp(nsBetween(td0, td1), nforks),
    });
    try out.flush();
}

// --- write divergence ------------------------------------------------------------------------

const Dist = enum { uniform, zipf };
const Op = enum { update, insert };
const Arm = enum {
    /// No fork: the same writes on `main` (the unforked baseline).
    base,
    /// `dev` forked from `main`; writes go to `dev`, `main` stays alive and untouched.
    fork,
    /// Same fork, but the writes go to `main` while `dev` stays alive (symmetry check).
    forkmain,
    /// As `fork`, and `main` is deleted at `drop_at` writes: `dev` becomes sole owner again.
    drop,
};

const Stream = struct {
    count: usize,
    idx: []u32, // key index of every write
    keys: []u8, // count * key_len bytes, formatted up front (not part of the timing)

    fn deinit(s: Stream, gpa: Allocator) void {
        gpa.free(s.idx);
        gpa.free(s.keys);
    }
};

/// `count` writes: updates of existing keys 0..n-1 (uniform or Zipf) or inserts of the new
/// keys n, n+1, ... (insert ignores `dist`).
fn buildStream(gpa: Allocator, n: usize, count: usize, dist: Dist, op: Op, theta: f64, seed: u64) !Stream {
    const idx = try gpa.alloc(u32, count);
    errdefer gpa.free(idx);
    var rng: Rng = .{ .s = seed | 1 };
    for (0..8) |_| _ = rng.next();
    var zipf: Zipf = undefined;
    if (op == .update and dist == .zipf) zipf = Zipf.init(n, theta);
    for (idx, 0..) |*x, i| {
        x.* = switch (op) {
            .insert => @intCast(n + i),
            .update => switch (dist) {
                .uniform => @intCast(rng.below(n)),
                .zipf => @intCast(zipf.next(&rng)),
            },
        };
    }
    const keys = try gpa.alloc(u8, count * key_len);
    for (idx, 0..) |x, i| makeKey(keys[i * key_len ..][0..key_len], x);
    return .{ .count = count, .idx = idx, .keys = keys };
}

/// Distinct keys written among the first `bounds[j]` writes, for every boundary.
fn uniqueAt(gpa: Allocator, s: Stream, key_space: usize, bounds: []const usize) ![]usize {
    const seen = try gpa.alloc(bool, key_space);
    defer gpa.free(seen);
    @memset(seen, false);
    const res = try gpa.alloc(usize, bounds.len);
    var u: usize = 0;
    var i: usize = 0;
    for (bounds, 0..) |b, j| {
        while (i < b) : (i += 1) {
            const k = s.idx[i];
            if (!seen[k]) {
                seen[k] = true;
                u += 1;
            }
        }
        res[j] = u;
    }
    return res;
}

const DivergeCfg = struct {
    n: usize,
    dist: Dist,
    op: Op,
    bounds: []const usize, // ascending write counts at which a window ends
    uniq: []const usize, // distinct keys written at each bound
    drop_at: usize,
    /// In-place updates of random existing keys on `main` before the fork, identical in every
    /// arm: warms the caches and the allocator without changing the tree's shape or size.
    warm: Stream,
};

fn runArm(io: Io, plain: Allocator, out: Out, cfg: DivergeCfg, stream: Stream, arm: Arm, rep: usize, mem: bool) !void {
    var counting: Counting = .{ .backing = plain };
    const gpa = if (mem) counting.allocator() else plain;
    var engine = try Engine.init(gpa);
    defer engine.deinit();
    const stats = &engine.index.stats;
    try populate(&engine, cfg.n);
    const wb: []const u8 = switch (arm) {
        .base, .forkmain => main_branch,
        .fork, .drop => "dev",
    };
    var vb = initValue();
    var fields_buf: [256]u8 = undefined;
    for (0..cfg.warm.count) |i| {
        std.mem.writeInt(u64, vb[0..8], i, .little);
        try engine.set(main_branch, cfg.warm.keys[i * key_len ..][0..key_len], &vb);
    }
    if (arm != .base) try engine.createBranch("dev", main_branch);

    if (mem) {
        const f = try std.fmt.bufPrint(&fields_buf, "dist={s} op={s} arm={s} rep={d} n={d} at=0 uniq=0", .{ @tagName(cfg.dist), @tagName(cfg.op), @tagName(arm), rep, cfg.n });
        try emitMem(out, &engine, &counting, f, if (arm == .base or arm == .drop) &.{} else &.{ main_branch, "dev" });
    }

    var lo: usize = 0;
    for (cfg.bounds, cfg.uniq) |hi, uq| {
        const s0 = stats.*;
        const t0 = Io.Timestamp.now(io, .awake);
        var i = lo;
        while (i < hi) : (i += 1) {
            std.mem.writeInt(u64, vb[0..8], i, .little);
            try engine.set(wb, stream.keys[i * key_len ..][0..key_len], &vb);
        }
        const t1 = Io.Timestamp.now(io, .awake);
        const s1 = stats.*;
        const ops = hi - lo;
        const two = engine.hasBranch(main_branch) and engine.hasBranch("dev");
        if (mem) {
            const f = try std.fmt.bufPrint(&fields_buf, "dist={s} op={s} arm={s} rep={d} n={d} at={d} uniq={d}", .{ @tagName(cfg.dist), @tagName(cfg.op), @tagName(arm), rep, cfg.n, hi, uq });
            try emitMem(out, &engine, &counting, f, if (two) &.{ main_branch, "dev" } else &.{});
        } else {
            try out.print("R win dist={s} op={s} arm={s} rep={d} n={d} lo={d} hi={d} uniq={d} ns_op={d:.1} allocs_op={d:.3} bytes_op={d:.1} frees_op={d:.3} freed_op={d:.1} inplace={d} cow={d} live_idx={d}\n", .{
                @tagName(cfg.dist),            @tagName(cfg.op),                   @tagName(arm),                                rep,                              cfg.n,                                        lo,                                                                                        hi,                                            uq,
                perOp(nsBetween(t0, t1), ops), perOpU(s1.allocs - s0.allocs, ops), perOpU(s1.alloc_bytes - s0.alloc_bytes, ops), perOpU(s1.frees - s0.frees, ops), perOpU(s1.freed_bytes - s0.freed_bytes, ops), (s1.in_place_updates - s0.in_place_updates) + (s1.in_place_inserts - s0.in_place_inserts), s1.in_place_fallbacks - s0.in_place_fallbacks, s1.liveBytes(),
            });
        }
        if (arm == .drop and hi == cfg.drop_at) {
            const d0 = stats.*;
            const m0 = counting.live_malloc;
            const f0 = counting.frees;
            const td0 = Io.Timestamp.now(io, .awake);
            try engine.deleteBranch(main_branch);
            const td1 = Io.Timestamp.now(io, .awake);
            const d1 = stats.*;
            try out.print("R drop dist={s} op={s} arm={s} rep={d} n={d} at={d} ns={d} freed_idx={d} frees={d} freed_mal={d}\n", .{
                @tagName(cfg.dist), @tagName(cfg.op), @tagName(arm), rep, cfg.n, hi, nsBetween(td0, td1), d0.liveBytes() - d1.liveBytes(), d1.frees - d0.frees, if (mem) m0 - counting.live_malloc else 0,
            });
            _ = f0;
            if (mem) {
                const f = try std.fmt.bufPrint(&fields_buf, "dist={s} op={s} arm={s} rep={d} n={d} at={d} uniq={d} after_drop=1", .{ @tagName(cfg.dist), @tagName(cfg.op), @tagName(arm), rep, cfg.n, hi, uq });
                try emitMem(out, &engine, &counting, f, &.{});
            }
        }
        lo = hi;
    }
    if (mem) try engine.checkIndex();
    try out.flush();
}

// --- many branches ---------------------------------------------------------------------------

const DiscardOrder = enum { children, parent };

fn runBranches(io: Io, plain: Allocator, out: Out, n: usize, k: usize, w: usize, rep: usize, order: DiscardOrder, mem: bool) !void {
    var counting: Counting = .{ .backing = plain };
    var engine = try Engine.init(if (mem) counting.allocator() else plain);
    const pass: []const u8 = if (mem) "mem" else "time";
    defer engine.deinit();
    const stats = &engine.index.stats;
    try populate(&engine, n);
    var fb: [160]u8 = undefined;
    var f = try std.fmt.bufPrint(&fb, "scen=branches n={d} k={d} w={d} rep={d} step=base", .{ n, k, w, rep });
    if (mem) try emitMem(out, &engine, &counting, f, &.{});

    // Each branch gets its own disjoint set of w keys (a random permutation sliced), so every
    // written key is unique and no two branches write the same key.
    const perm = try plain.alloc(u32, n);
    defer plain.free(perm);
    for (perm, 0..) |*x, i| x.* = @intCast(i);
    var rng: Rng = .{ .s = 0x9E3779B97F4A7C15 ^ (@as(u64, k) << 20) ^ w };
    var i: usize = n;
    while (i > 1) : (i -= 1) std.mem.swap(u32, &perm[i - 1], &perm[rng.below(i)]);

    var nm: [16]u8 = undefined;
    const t0 = Io.Timestamp.now(io, .awake);
    for (0..k) |b| try engine.createBranch(std.fmt.bufPrint(&nm, "b{d}", .{b}) catch unreachable, main_branch);
    const t1 = Io.Timestamp.now(io, .awake);
    f = try std.fmt.bufPrint(&fb, "scen=branches n={d} k={d} w={d} rep={d} step=forked fork_ns={d:.1}", .{ n, k, w, rep, perOp(nsBetween(t0, t1), k) });
    if (mem) try emitMem(out, &engine, &counting, f, &.{});

    const keys = try plain.alloc(u8, w * key_len);
    defer plain.free(keys);
    var vb = initValue();
    for (0..k) |b| {
        const name = std.fmt.bufPrint(&nm, "b{d}", .{b}) catch unreachable;
        for (0..w) |j| makeKey(keys[j * key_len ..][0..key_len], perm[b * w + j]);
        const s0 = stats.*;
        const m0 = counting.live_malloc;
        const ta = Io.Timestamp.now(io, .awake);
        for (0..w) |j| {
            std.mem.writeInt(u64, vb[0..8], j, .little);
            try engine.set(name, keys[j * key_len ..][0..key_len], &vb);
        }
        const tb = Io.Timestamp.now(io, .awake);
        const s1 = stats.*;
        try out.print("R br_step pass={s} n={d} k={d} w={d} rep={d} i={d} ns_op={d:.1} allocs_op={d:.3} inplace={d} cow={d} live_idx={d} d_idx={d} mal_live={d} d_mal={d}\n", .{
            pass,                                      n,                                             k,                           w,
            rep,                                       b,                                             perOp(nsBetween(ta, tb), w), perOpU(s1.allocs - s0.allocs, w),
            s1.in_place_updates - s0.in_place_updates, s1.in_place_fallbacks - s0.in_place_fallbacks, s1.liveBytes(),              s1.liveBytes() - s0.liveBytes(),
            counting.live_malloc,                      counting.live_malloc - m0,
        });
    }
    f = try std.fmt.bufPrint(&fb, "scen=branches n={d} k={d} w={d} rep={d} step=diverged", .{ n, k, w, rep });
    if (mem) try emitMem(out, &engine, &counting, f, &.{});
    if (mem) try engine.checkIndex();

    // Discard: every branch is deleted, one by one.
    const base_idx = blk: {
        // what `main` alone holds is the populated size; recompute from the first record's equal
        // quantity: live after populate = live now - sum of per-branch deltas, so just census it.
        const c = try e_census_main(&engine);
        break :blk c;
    };
    if (order == .parent) try deleteStep(io, out, &engine, &counting, n, k, w, rep, pass, "parent", main_branch);
    for (0..k) |b| try deleteStep(io, out, &engine, &counting, n, k, w, rep, pass, "child", std.fmt.bufPrint(&nm, "b{d}", .{b}) catch unreachable);
    try out.print("R br_final pass={s} n={d} k={d} w={d} rep={d} order={s} live_idx={d} branches={d} main_bytes={d}\n", .{ pass, n, k, w, rep, @tagName(order), stats.liveBytes(), engine.branchCount(), base_idx });
    if (mem and order == .children) try engine.checkIndex();
    try out.flush();
}

fn e_census_main(e: *Engine) !usize {
    return (try e.index.census(&.{e.branches.get(main_branch).?.root})).liveBytes();
}

fn deleteStep(io: Io, out: Out, e: *Engine, c: *const Counting, n: usize, k: usize, w: usize, rep: usize, pass: []const u8, role: []const u8, name: []const u8) !void {
    const stats = &e.index.stats;
    const s0 = stats.*;
    const m0 = c.live_malloc;
    const t0 = Io.Timestamp.now(io, .awake);
    try e.deleteBranch(name);
    const t1 = Io.Timestamp.now(io, .awake);
    const s1 = stats.*;
    try out.print("R br_del pass={s} n={d} k={d} w={d} rep={d} role={s} ns={d} freed_idx={d} freed_mal={d} frees={d}\n", .{
        pass, n, k, w, rep, role, nsBetween(t0, t1), s0.liveBytes() - s1.liveBytes(), m0 - c.live_malloc, s1.frees - s0.frees,
    });
}

// --- discarding one diverged fork ---------------------------------------------------------------

fn runDiscard(io: Io, plain: Allocator, out: Out, n: usize, w: usize, who: []const u8, rep: usize, mem: bool) !void {
    var counting: Counting = .{ .backing = plain };
    var engine = try Engine.init(if (mem) counting.allocator() else plain);
    defer engine.deinit();
    const stats = &engine.index.stats;
    try populate(&engine, n);
    const base_idx = stats.liveBytes();
    const base_mal = counting.live_malloc;
    try engine.createBranch("dev", main_branch);
    const stream = try buildStream(plain, n, w, .uniform, .update, 0.99, 12345 + w);
    defer stream.deinit(plain);
    var vb = initValue();
    for (0..w) |i| {
        std.mem.writeInt(u64, vb[0..8], i, .little);
        try engine.set("dev", stream.keys[i * key_len ..][0..key_len], &vb);
    }
    const uq = (try uniqueAt(plain, stream, n, &.{w}))[0];
    const live_idx = stats.liveBytes();
    const live_mal = counting.live_malloc;
    try engine.checkIndex();

    const s0 = stats.*;
    const t0 = Io.Timestamp.now(io, .awake);
    try engine.deleteBranch(who);
    const t1 = Io.Timestamp.now(io, .awake);
    const s1 = stats.*;
    try out.print("R dsc pass={s} n={d} w={d} uniq={d} who={s} rep={d} ns={d} frees={d} freed_idx={d} freed_mal={d} live_before={d} live_after={d} base_idx={d} base_mal={d} mal_before={d} mal_after={d} back_to_base={d}\n", .{
        if (mem) "mem" else "time",      n,        w,              uq,       who,      rep,      nsBetween(t0, t1),    s1.frees - s0.frees,                      s0.liveBytes() - s1.liveBytes(),
        live_mal - counting.live_malloc, live_idx, s1.liveBytes(), base_idx, base_mal, live_mal, counting.live_malloc, @intFromBool(s1.liveBytes() == base_idx),
    });
    try engine.checkIndex();
    try out.flush();
}

// --- driver ----------------------------------------------------------------------------------

fn flag(args: []const [:0]const u8, name: []const u8) ?[]const u8 {
    var i: usize = 2;
    while (i + 1 < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], name)) return args[i + 1];
    }
    return null;
}

fn parseNum(s: []const u8) !usize {
    if (s.len > 1 and (s[s.len - 1] == 'k' or s[s.len - 1] == 'm')) {
        const mult: usize = if (s[s.len - 1] == 'k') 1000 else 1_000_000;
        return (try std.fmt.parseInt(usize, s[0 .. s.len - 1], 10)) * mult;
    }
    return std.fmt.parseInt(usize, s, 10);
}

fn flagNum(args: []const [:0]const u8, name: []const u8, default: usize) !usize {
    return if (flag(args, name)) |v| try parseNum(v) else default;
}

fn parseList(gpa: Allocator, s: []const u8) ![]usize {
    var list: std.ArrayList(usize) = .empty;
    var it = std.mem.tokenizeScalar(u8, s, ',');
    while (it.next()) |tok| try list.append(gpa, try parseNum(tok));
    return list.toOwnedSlice(gpa);
}

fn has(list: []const u8, item: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ',');
    while (it.next()) |tok| if (std.mem.eql(u8, tok, item)) return true;
    return false;
}

const usage =
    \\branch_profile <mode> [options]
    \\  fork      --sizes 1k,10k,100k,1m,5m --forks 1000 --reps 5
    \\  diverge   --n 1m --dists uniform,zipf --op update|insert --theta 0.99
    \\            --ckpts 100,300,1k,3k,10k,30k,100k,300k,1m --arms base,fork,forkmain,drop
    \\            --drop-at 10k --warmup 50k --reps 5 --pass time|mem|both
    \\  branches  --n 1m --ks 1,10,100 --ws 100,1k,10k --order children|parent
    \\  discard   --n 1m --ws 10k,100k,1m --who dev|main --reps 3
    \\
;

pub fn main(init: std.process.Init) !void {
    var buf: [16384]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), init.io, &buf);
    const out = &fw.interface;
    defer out.flush() catch {};
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        try out.print("{s}", .{usage});
        return;
    }
    const mode = args[1];

    try out.print("# RamusDB branch-economics harness: optimize={s} libc={} init.gpa is SmpAllocator={} key={d}B value={d}B\n", .{
        @tagName(builtin.mode), builtin.link_libc, gpa.vtable == std.heap.smp_allocator.vtable, key_len, value_len,
    });

    if (std.mem.eql(u8, mode, "fork")) {
        const sizes = try parseList(gpa, flag(args, "--sizes") orelse "1k,10k,100k,1m,5m");
        const forks = try flagNum(args, "--forks", 1000);
        const reps = try flagNum(args, "--reps", 5);
        // time pass: plain allocator, no counting; mem pass: counting wrapper (adds malloc_size
        // calls to every allocation and free, so its timings are not used)
        for (0..reps) |rep| for (sizes) |n| try runFork(io, gpa, out, n, rep, forks, false);
        for (sizes) |n| try runFork(io, gpa, out, n, 0, forks, true);
    } else if (std.mem.eql(u8, mode, "diverge")) {
        const n = try flagNum(args, "--n", 1_000_000);
        const reps = try flagNum(args, "--reps", 5);
        const dists = flag(args, "--dists") orelse "uniform,zipf";
        const arms_s = flag(args, "--arms") orelse "base,fork,forkmain,drop";
        const pass = flag(args, "--pass") orelse "both";
        const op: Op = if (std.mem.eql(u8, flag(args, "--op") orelse "update", "insert")) .insert else .update;
        const theta = if (flag(args, "--theta")) |t| try std.fmt.parseFloat(f64, t) else 0.99;
        const drop_at = try flagNum(args, "--drop-at", 10_000);
        const warm_n = try flagNum(args, "--warmup", 50_000);
        const ck = try parseList(gpa, flag(args, "--ckpts") orelse "100,300,1k,3k,10k,30k,100k,300k,1m");

        var bounds: std.ArrayList(usize) = .empty;
        try bounds.appendSlice(gpa, ck);
        if (has(arms_s, "drop")) try bounds.append(gpa, drop_at);
        std.mem.sort(usize, bounds.items, {}, std.sort.asc(usize));
        // drop duplicates
        var m: usize = 0;
        for (bounds.items) |b| {
            if (m == 0 or bounds.items[m - 1] != b) {
                bounds.items[m] = b;
                m += 1;
            }
        }
        const bs = bounds.items[0..m];
        const total = bs[bs.len - 1];

        const all_arms = [_]Arm{ .base, .fork, .forkmain, .drop };
        var arms: std.ArrayList(Arm) = .empty;
        for (all_arms) |a| if (has(arms_s, @tagName(a))) try arms.append(gpa, a);

        for ([_]Dist{ .uniform, .zipf }) |dist| {
            if (!has(dists, @tagName(dist))) continue;
            if (op == .insert and dist == .zipf) continue;
            const stream = try buildStream(gpa, n, total, dist, op, theta, 0xC0FFEE + @as(u64, @backingInt(dist)));
            defer stream.deinit(gpa);
            const uq = try uniqueAt(gpa, stream, n + total, bs);
            const warm = try buildStream(gpa, n, warm_n, .uniform, .update, theta, 0xFEED);
            defer warm.deinit(gpa);
            const cfg: DivergeCfg = .{ .n = n, .dist = dist, .op = op, .bounds = bs, .uniq = uq, .drop_at = drop_at, .warm = warm };
            if (has(pass, "time") or has(pass, "both")) {
                for (0..reps) |rep| {
                    // the order of the arms rotates every repetition
                    for (0..arms.items.len) |j| try runArm(io, gpa, out, cfg, stream, arms.items[(j + rep) % arms.items.len], rep, false);
                }
            }
            if (has(pass, "mem") or has(pass, "both")) {
                for (arms.items) |a| try runArm(io, gpa, out, cfg, stream, a, 0, true);
            }
        }
    } else if (std.mem.eql(u8, mode, "branches")) {
        const n = try flagNum(args, "--n", 1_000_000);
        const ks = try parseList(gpa, flag(args, "--ks") orelse "1,10,100");
        const ws = try parseList(gpa, flag(args, "--ws") orelse "100,1k,10k");
        const reps = try flagNum(args, "--reps", 3);
        const order: DiscardOrder = if (std.mem.eql(u8, flag(args, "--order") orelse "children", "parent")) .parent else .children;
        for (ks) |k| for (ws) |w| {
            if (k * w > n) continue;
            for (0..reps) |rep| try runBranches(io, gpa, out, n, k, w, rep, order, false);
            try runBranches(io, gpa, out, n, k, w, 0, order, true);
        };
    } else if (std.mem.eql(u8, mode, "discard")) {
        const n = try flagNum(args, "--n", 1_000_000);
        const ws = try parseList(gpa, flag(args, "--ws") orelse "10k,100k,1m");
        const who = flag(args, "--who") orelse "dev";
        const reps = try flagNum(args, "--reps", 5);
        for (ws) |w| {
            for (0..reps) |rep| try runDiscard(io, gpa, out, n, w, who, rep, false);
            try runDiscard(io, gpa, out, n, w, who, 0, true);
        }
    } else {
        try out.print("{s}", .{usage});
    }
}
