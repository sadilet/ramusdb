//! COW write-cost investigation harness (Phase 6.3; measurement tool, NOT part of the product).
//!
//! Three modules are linked and never mixed up:
//!   `engine`  the unmodified production Engine (timing arm `prod`, the reference);
//!   `cnt`     generated copy of trie_index.zig with the operation counters of
//!             make_instrumented.py, the experiment code and `pathInfo` (COUNTS only);
//!   `tim`     generated copy with the experiment code and NO counters (TIMING only).
//! See make_experiment_cow.py. `cnt` and `tim` are checked against production by the arm `prod`
//! (same timings within noise, same Stats) and by `selftest` (differential + refcount audit).
//!
//! What is measured. The state under test is "a branch `dev` that was forked from `main` and has
//! since received W0 uniform (or Zipf) updates, while `main` stays alive and untouched": the
//! regime of Phase 6.2 where writes are copy-on-write. After W0 writes, a window of M further
//! writes is observed.
//!
//!   counts    per window write: tables/bytes allocated, slots copied, retains and releases, frees,
//!             grouped by `k` = number of leading tables of the walked path the branch owns
//!             exclusively (refs == 1); plus the path shape per level (slots, privacy).
//!   time      ns per write of the window for the arms (see `Variant`).
//!   selftest  differential fuzz of the experiment code against the production fallback.
//!
//! Output: one record per line, `R <kind> key=value ...`; summarize_cow.py reads them.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Engine = @import("engine");
const cnt = @import("cnt");
const tim = @import("tim");

const key_len = 16;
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

/// Zipfian ranks 0..n-1 (YCSB generator of Gray et al.).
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

const Dist = enum { uniform, zipf };
const Op = enum { update, insert };

/// Key ids of `count` writes. update: existing ids 0..n-1 (uniform or Zipf, rank scrambled so
/// the hot keys are not adjacent ids); insert: fresh ids n, n+1, ...
fn buildStream(gpa: Allocator, n: usize, count: usize, dist: Dist, op: Op, theta: f64, seed: u64) ![]u32 {
    const s = try gpa.alloc(u32, count);
    var rng: Rng = .{ .s = seed };
    if (op == .insert) {
        for (s, 0..) |*x, i| x.* = @intCast(n + i);
        return s;
    }
    switch (dist) {
        .uniform => for (s) |*x| {
            x.* = @intCast(rng.below(n));
        },
        .zipf => {
            const z = Zipf.init(n, theta);
            for (s) |*x| {
                const rank = z.next(&rng);
                x.* = @intCast((@as(u64, rank) *% 0x9E3779B97F4A7C15 >> 7) % n);
            }
        },
    }
    return s;
}

/// Write-window size for a stage: long enough to be stable, short enough to stay in the stage.
var window_override: usize = 0;

fn windowFor(w0: usize) usize {
    if (window_override != 0) return window_override;
    return std.math.clamp(w0 / 4, 1000, 20000);
}

// --- drivers (the production Engine logic, over any index copy) ---------------------------

fn setOp(comptime Idx: type, idx: *Idx, root: *Idx.Root, key: []const u8, value: []const u8, comptime suffix: bool) !void {
    switch (try idx.trySetInPlace(root, key, value)) {
        .inserted, .updated => return,
        .ineligible => {},
        .exists => unreachable,
    }
    if (suffix) {
        if (try idx.setSharedSuffix(root, key, value)) return;
    }
    const nr = try idx.set(root.*, key, value);
    idx.release(root.*);
    root.* = nr;
}

fn delOp(comptime Idx: type, idx: *Idx, root: *Idx.Root, key: []const u8) !void {
    switch (try idx.tryDeleteInPlace(root, key)) {
        .removed, .absent => return,
        .ineligible => {},
    }
    const nr = try idx.delete(root.*, key);
    idx.release(root.*);
    root.* = nr;
}

/// A populated index with a forked writer root `w` and, when forked, the other owner `other`.
fn Rig(comptime Idx: type) type {
    return struct {
        const Self = @This();
        idx: *Idx,
        w: Idx.Root,
        other: ?Idx.Root,

        fn build(gpa: Allocator, n: usize, forked: bool) !Self {
            const idx = try Idx.create(gpa);
            var root = idx.emptyRoot();
            var kb: [key_len]u8 = undefined;
            const vb: [value_len]u8 = @splat('p');
            for (0..n) |i| {
                makeKey(&kb, i);
                try setOp(Idx, idx, &root, &kb, &vb, false);
            }
            if (forked) idx.retain(root);
            return .{ .idx = idx, .w = root, .other = if (forked) root else null };
        }

        fn warm(self: *Self, stream: []const u32, comptime suffix: bool) !void {
            var kb: [key_len]u8 = undefined;
            const vb: [value_len]u8 = @splat('w');
            for (stream) |id| {
                makeKey(&kb, id);
                try setOp(Idx, self.idx, &self.w, &kb, &vb, suffix);
            }
        }

        fn deinit(self: *Self) void {
            self.idx.release(self.w);
            if (self.other) |o| self.idx.release(o);
            self.idx.deinit();
        }
    };
}

fn fillKeys(gpa: Allocator, stream: []const u32) ![]u8 {
    const buf = try gpa.alloc(u8, stream.len * key_len);
    for (stream, 0..) |id, i| makeKey(buf[i * key_len ..][0..key_len], id);
    return buf;
}

// --- counts ------------------------------------------------------------------------------

const nprof = std.meta.fieldNames(cnt.Prof).len;

const Acc = struct {
    ops: u64 = 0,
    prof: [nprof]u64 = @splat(0),
    // allocs, alloc_bytes, frees, freed_bytes
    st: [4]u64 = @splat(0),

    fn add(a: *Acc, p0: cnt.Prof, p1: cnt.Prof, s0: cnt.Stats, s1: cnt.Stats) void {
        a.ops += 1;
        inline for (comptime std.meta.fieldNames(cnt.Prof), 0..) |name, i| {
            a.prof[i] += @field(p1, name) - @field(p0, name);
        }
        a.st[0] += s1.allocs - s0.allocs;
        a.st[1] += s1.alloc_bytes - s0.alloc_bytes;
        a.st[2] += s1.frees - s0.frees;
        a.st[3] += s1.freed_bytes - s0.freed_bytes;
    }

    fn merge(a: *Acc, b: Acc) void {
        a.ops += b.ops;
        for (&a.prof, b.prof) |*x, y| x.* += y;
        for (&a.st, b.st) |*x, y| x.* += y;
    }
};

fn printAcc(out: *Io.Writer, a: Acc, total_ops: u64, kind: []const u8, tags: []const u8, k: usize) !void {
    const o: f64 = @floatFromInt(@max(a.ops, 1));
    try out.print("R {s} {s} k={d} ops={d} share={d:.4}", .{ kind, tags, k, a.ops, @as(f64, @floatFromInt(a.ops)) / @as(f64, @floatFromInt(@max(total_ops, 1))) });
    inline for (comptime std.meta.fieldNames(cnt.Prof), 0..) |name, i| {
        try out.print(" {s}={d:.3}", .{ name, @as(f64, @floatFromInt(a.prof[i])) / o });
    }
    const names = [4][]const u8{ "allocs", "alloc_bytes", "frees", "freed_bytes" };
    for (names, a.st) |nm, v| try out.print(" {s}={d:.3}", .{ nm, @as(f64, @floatFromInt(v)) / o });
    try out.print("\n", .{});
}

/// Shape of the paths of `ids` as seen from root `r` (per level: how many reach it, mean slots, how
/// many tables there are exclusively owned).
fn emitPathShape(out: *Io.Writer, idx: *cnt, r: cnt.Root, ids: []const u32, tags: []const u8) !void {
    var reach: [14]u64 = @splat(0);
    var nsum: [14]u64 = @splat(0);
    var priv: [14]u64 = @splat(0);
    var kb: [key_len]u8 = undefined;
    var kdist: [15]u64 = @splat(0);
    for (ids) |id| {
        makeKey(&kb, id);
        const pi = idx.pathInfo(r, &kb);
        for (0..pi.depth) |l| {
            reach[l] += 1;
            nsum[l] += pi.levels[l].n;
            priv[l] += @intFromBool(pi.levels[l].refs == 1);
        }
        kdist[pi.excl_prefix] += 1;
    }
    const t: f64 = @floatFromInt(ids.len);
    for (0..14) |l| {
        if (reach[l] == 0) continue;
        const rc: f64 = @floatFromInt(reach[l]);
        const n_avg = @as(f64, @floatFromInt(nsum[l])) / rc;
        try out.print("R path {s} lvl={d} reach={d:.4} slots={d:.2} table_bytes={d:.1} private={d:.4}\n", .{ tags, l, rc / t, n_avg, 8.0 + 8.0 * n_avg, @as(f64, @floatFromInt(priv[l])) / rc });
    }
    try out.print("R kdist {s}", .{tags});
    for (kdist, 0..) |c, k| if (c != 0) try out.print(" k{d}={d:.4}", .{ k, @as(f64, @floatFromInt(c)) / t });
    try out.print("\n", .{});
}

fn runCounts(gpa: Allocator, out: *Io.Writer, n: usize, w0: usize, m: usize, dist: Dist, op: Op, theta: f64, comptime suffix: bool) !void {
    const total = w0 + m;
    const stream = try buildStream(gpa, n, total, dist, op, theta, 0xC0FFEE + @as(u64, @backingInt(dist)));
    defer gpa.free(stream);
    var rig = try Rig(cnt).build(gpa, n, true);
    defer rig.deinit();
    try rig.warm(stream[0..w0], false);
    const win = stream[w0..];
    const keys = try fillKeys(gpa, win);
    defer gpa.free(keys);

    const variant = if (suffix) "suffix" else "base";
    var tag_buf: [160]u8 = undefined;
    const tags = try std.fmt.bufPrint(&tag_buf, "variant={s} dist={s} op={s} n={d} w0={d} m={d}", .{ variant, @tagName(dist), @tagName(op), n, w0, m });

    if (!suffix) try emitPathShape(out, rig.idx, rig.w, win[0..@min(win.len, 20000)], tags);

    var by_k: [15]Acc = @splat(.{});
    var all: Acc = .{};
    const vb: [value_len]u8 = @splat('x');
    const st = &rig.idx.stats;
    for (win, 0..) |_, i| {
        const key = keys[i * key_len ..][0..key_len];
        const pi = rig.idx.pathInfo(rig.w, key);
        const p0 = cnt.prof;
        const s0 = st.*;
        try setOp(cnt, rig.idx, &rig.w, key, &vb, suffix);
        const p1 = cnt.prof;
        const s1 = st.*;
        by_k[pi.excl_prefix].add(p0, p1, s0, s1);
        all.add(p0, p1, s0, s1);
    }
    try printAcc(out, all, all.ops, "cnt", tags, 99);
    for (by_k, 0..) |a, k| if (a.ops != 0) try printAcc(out, a, all.ops, "cnt", tags, k);
    // exact in-place vs fallback split in this window is visible from k: k == depth means in place
    try out.print("R census {s} fallbacks={d} in_place_updates={d} in_place_inserts={d}\n", .{ tags, st.in_place_fallbacks, st.in_place_updates, st.in_place_inserts });
    // Full audit at scale: exact refcounts (checkRefcounts also proves liveBytes == reachable bytes),
    // and a content digest that must be identical for the base and the suffix variant.
    const roots = [_]cnt.Root{ rig.w, rig.other.? };
    try rig.idx.checkRefcounts(&roots);
    try rig.idx.checkStructure(rig.w);
    try out.print("R audit {s} refcounts=ok structure=ok digest_w={x} digest_other={x} len_w={d} live_bytes={d}\n", .{
        tags, cnt.shapeDigest(rig.w), cnt.shapeDigest(rig.other.?), rig.w.len, st.liveBytes(),
    });
    try out.flush();
}

// --- timing ------------------------------------------------------------------------------

const Variant = enum {
    solo, // no fork: the in-place write the COW penalty is measured against
    prod, // production Engine (reference for the generated copies)
    base, // generated copy, production logic
    suffix, // exclusive-prefix write
    base_pf, // production logic + prefetch in copyRetain
    suffix_pf, // exclusive-prefix write + prefetch
};

const TimeRes = struct { ns_op: f64, allocs: f64, bytes: f64, fallbacks: f64, in_place: f64 };

fn runTimeCopy(io: Io, gpa: Allocator, n: usize, w0: usize, m: usize, stream: []const u32, comptime suffix: bool, forked: bool, pf: bool) !TimeRes {
    tim.exp_prefetch = false; // build and warm-up without prefetch so that every arm starts from the same state
    var rig = try Rig(tim).build(gpa, n, forked);
    defer rig.deinit();
    try rig.warm(stream[0..w0], false);
    const win = stream[w0 .. w0 + m];
    const keys = try fillKeys(gpa, win);
    defer gpa.free(keys);
    const vb: [value_len]u8 = @splat('x');
    const st = &rig.idx.stats;
    const s0 = st.*;
    tim.exp_prefetch = pf;
    const t0 = Io.Timestamp.now(io, .awake);
    for (0..m) |i| try setOp(tim, rig.idx, &rig.w, keys[i * key_len ..][0..key_len], &vb, suffix);
    const t1 = Io.Timestamp.now(io, .awake);
    tim.exp_prefetch = false;
    const s1 = st.*;
    return .{
        .ns_op = perOp(nsBetween(t0, t1), m),
        .allocs = perOp(s1.allocs - s0.allocs, m),
        .bytes = perOp(s1.alloc_bytes - s0.alloc_bytes, m),
        .fallbacks = perOp(s1.in_place_fallbacks - s0.in_place_fallbacks, m),
        .in_place = perOp((s1.in_place_updates - s0.in_place_updates) + (s1.in_place_inserts - s0.in_place_inserts), m),
    };
}

fn runTimeProd(io: Io, gpa: Allocator, n: usize, w0: usize, m: usize, stream: []const u32) !TimeRes {
    var engine = try Engine.init(gpa);
    defer engine.deinit();
    var kb: [key_len]u8 = undefined;
    var vb: [value_len]u8 = @splat('p');
    for (0..n) |i| {
        makeKey(&kb, i);
        try engine.set(main_branch, &kb, &vb);
    }
    try engine.createBranch("dev", main_branch);
    vb = @splat('w');
    for (stream[0..w0]) |id| {
        makeKey(&kb, id);
        try engine.set("dev", &kb, &vb);
    }
    const win = stream[w0 .. w0 + m];
    const keys = try fillKeys(gpa, win);
    defer gpa.free(keys);
    vb = @splat('x');
    const st = &engine.index.stats;
    const s0 = st.*;
    const t0 = Io.Timestamp.now(io, .awake);
    for (0..m) |i| try engine.set("dev", keys[i * key_len ..][0..key_len], &vb);
    const t1 = Io.Timestamp.now(io, .awake);
    const s1 = st.*;
    return .{
        .ns_op = perOp(nsBetween(t0, t1), m),
        .allocs = perOp(s1.allocs - s0.allocs, m),
        .bytes = perOp(s1.alloc_bytes - s0.alloc_bytes, m),
        .fallbacks = perOp(s1.in_place_fallbacks - s0.in_place_fallbacks, m),
        .in_place = perOp((s1.in_place_updates - s0.in_place_updates) + (s1.in_place_inserts - s0.in_place_inserts), m),
    };
}

fn runTime(io: Io, gpa: Allocator, out: *Io.Writer, n: usize, w0: usize, dist: Dist, op: Op, stream: []const u32, v: Variant, rep: usize) !void {
    const m = windowFor(w0);
    const r = switch (v) {
        .solo => try runTimeCopy(io, gpa, n, w0, m, stream, false, false, false),
        .prod => try runTimeProd(io, gpa, n, w0, m, stream),
        .base => try runTimeCopy(io, gpa, n, w0, m, stream, false, true, false),
        .suffix => try runTimeCopy(io, gpa, n, w0, m, stream, true, true, false),
        .base_pf => try runTimeCopy(io, gpa, n, w0, m, stream, false, true, true),
        .suffix_pf => try runTimeCopy(io, gpa, n, w0, m, stream, true, true, true),
    };
    try out.print("R time variant={s} dist={s} op={s} n={d} w0={d} m={d} rep={d} ns_op={d:.1} allocs={d:.3} bytes={d:.1} fallbacks={d:.4} in_place={d:.4}\n", .{
        @tagName(v), @tagName(dist), @tagName(op), n, w0, m, rep, r.ns_op, r.allocs, r.bytes, r.fallbacks, r.in_place,
    });
    try out.flush();
}

// --- timing by path class --------------------------------------------------------------------

fn clockPairNs(io: Io) f64 {
    const reps = 200_000;
    var sink: i96 = 0;
    const t0 = Io.Timestamp.now(io, .awake);
    for (0..reps) |_| {
        const a = Io.Timestamp.now(io, .awake);
        const b = Io.Timestamp.now(io, .awake);
        sink +%= a.durationTo(b).toNanoseconds();
    }
    const t1 = Io.Timestamp.now(io, .awake);
    std.mem.doNotOptimizeAway(sink);
    return perOp(nsBetween(t0, t1), reps);
}

/// Times every write of the window on its own and groups them by (k, in place?), where k is the
/// number of leading exclusively owned tables of the walked path and "in place" means the whole
/// path was exclusive. The probe (`pathInfo`) is outside the timed region; the cost of the clock
/// pair is measured separately and subtracted.
fn runByK(io: Io, gpa: Allocator, out: *Io.Writer, n: usize, w0: usize, m: usize, dist: Dist, stream: []const u32, comptime suffix: bool) !void {
    tim.exp_prefetch = false;
    var rig = try Rig(tim).build(gpa, n, true);
    defer rig.deinit();
    try rig.warm(stream[0..w0], false);
    const win = stream[w0 .. w0 + m];
    const keys = try fillKeys(gpa, win);
    defer gpa.free(keys);
    const times = try gpa.alloc(u64, m);
    defer gpa.free(times);
    const cls = try gpa.alloc(u8, m);
    defer gpa.free(cls);
    const vb: [value_len]u8 = @splat('x');
    const clock = clockPairNs(io);
    for (0..m) |i| {
        const key = keys[i * key_len ..][0..key_len];
        const pi = rig.idx.pathInfo(rig.w, key);
        cls[i] = @intCast(pi.excl_prefix * 2 + @intFromBool(pi.excl_prefix == pi.depth));
        const t0 = Io.Timestamp.now(io, .awake);
        try setOp(tim, rig.idx, &rig.w, key, &vb, suffix);
        const t1 = Io.Timestamp.now(io, .awake);
        times[i] = nsBetween(t0, t1);
    }
    for (0..32) |c| {
        var list: std.ArrayList(u64) = .empty;
        defer list.deinit(gpa);
        for (0..m) |i| if (cls[i] == c) try list.append(gpa, times[i]);
        if (list.items.len == 0) continue;
        std.mem.sort(u64, list.items, {}, std.sort.asc(u64));
        var sum: u64 = 0;
        for (list.items) |x| sum += x;
        try out.print("R bykt variant={s} dist={s} n={d} w0={d} m={d} k={d} in_place={} ops={d} share={d:.4} median_ns={d:.1} mean_ns={d:.1} clock_pair_ns={d:.1}\n", .{
            if (suffix) "suffix" else "base",                                     @tagName(dist),                                                  n,                                  w0,    m, c / 2, c % 2 == 1, list.items.len,
            @as(f64, @floatFromInt(list.items.len)) / @as(f64, @floatFromInt(m)), @as(f64, @floatFromInt(list.items[list.items.len / 2])) - clock, perOp(sum, list.items.len) - clock, clock,
        });
    }
    try out.flush();
}

// --- selftest: differential fuzz ----------------------------------------------------------

fn lowHash(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0x3ff; // 10 bits: forces deep one-slot chains and buckets
}

const max_branches = 6;

fn SelfTest(comptime Idx: type) type {
    return struct {
        const Side = struct {
            idx: *Idx,
            roots: [max_branches]Idx.Root = undefined,
            n: usize = 0,
        };

        fn fresh(gpa: Allocator, low: bool) !Side {
            const idx = try Idx.createWithOptions(gpa, if (low) .{ .hash_fn = lowHash } else .{});
            var s: Side = .{ .idx = idx };
            s.roots[0] = idx.emptyRoot();
            s.n = 1;
            return s;
        }

        fn run(gpa: Allocator, out: *Io.Writer, ops: usize, keyspace: usize, low: bool, seed: u64) !void {
            var a = try fresh(gpa, low);
            var b = try fresh(gpa, low);
            var rng: Rng = .{ .s = seed };
            var kb: [key_len]u8 = undefined;
            var vb: [value_len]u8 = undefined;
            const hits0 = Idx.exp_suffix_hits;
            var sets: u64 = 0;
            for (0..ops) |step| {
                const r = rng.below(100);
                const bi = rng.below(a.n);
                if (r < 62) {
                    makeKey(&kb, rng.below(keyspace));
                    _ = std.fmt.bufPrint(&vb, "{d:0>64}", .{step}) catch unreachable;
                    try setOp(Idx, a.idx, &a.roots[bi], &kb, &vb, false);
                    try setOp(Idx, b.idx, &b.roots[bi], &kb, &vb, true);
                    sets += 1;
                } else if (r < 78) {
                    makeKey(&kb, rng.below(keyspace));
                    try delOp(Idx, a.idx, &a.roots[bi], &kb);
                    try delOp(Idx, b.idx, &b.roots[bi], &kb);
                } else if (r < 90 and a.n < max_branches) {
                    a.idx.retain(a.roots[bi]);
                    a.roots[a.n] = a.roots[bi];
                    a.n += 1;
                    b.idx.retain(b.roots[bi]);
                    b.roots[b.n] = b.roots[bi];
                    b.n += 1;
                } else if (r < 95 and a.n > 1) {
                    a.idx.release(a.roots[bi]);
                    b.idx.release(b.roots[bi]);
                    a.n -= 1;
                    b.n -= 1;
                    a.roots[bi] = a.roots[a.n];
                    b.roots[bi] = b.roots[b.n];
                }
                if (step % 97 == 0 or step + 1 == ops) {
                    for (0..a.n) |i| {
                        if (Idx.shapeDigest(a.roots[i]) != Idx.shapeDigest(b.roots[i]) or a.roots[i].len != b.roots[i].len) {
                            try out.print("R selftest FAIL digest mismatch step={d} branch={d}\n", .{ step, i });
                            return error.Mismatch;
                        }
                        try a.idx.checkStructure(a.roots[i]);
                        try b.idx.checkStructure(b.roots[i]);
                    }
                    try a.idx.checkRefcounts(a.roots[0..a.n]);
                    try b.idx.checkRefcounts(b.roots[0..b.n]);
                }
            }
            for (0..a.n) |i| a.idx.release(a.roots[i]);
            for (0..b.n) |i| b.idx.release(b.roots[i]);
            const ok = a.idx.stats.liveBytes() == 0 and b.idx.stats.liveBytes() == 0;
            try out.print("R selftest {s} ops={d} keyspace={d} low_entropy_hash={} sets={d} suffix_hits={d} base_fallbacks={d} exp_fallbacks={d} base_allocs={d} exp_allocs={d} leak_free={}\n", .{
                if (ok) "ok" else "FAIL", ops, keyspace, low, sets, Idx.exp_suffix_hits - hits0, a.idx.stats.in_place_fallbacks, b.idx.stats.in_place_fallbacks, a.idx.stats.allocs, b.idx.stats.allocs, ok,
            });
            if (!ok) return error.Leak;
            a.idx.deinit();
            b.idx.deinit();
        }
    };
}

// --- main --------------------------------------------------------------------------------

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
    \\cow_profile <mode> [options]
    \\  counts    --n 1m --stages 0,1k,10k,100k,300k,1m --dists uniform,zipf --op update|insert --theta 0.99
    \\  time      --n 1m --stages ... --dists ... --op ... --variants solo,prod,base,suffix,base_pf,suffix_pf --reps 5 --alloc libc|smp --m <window override>
    \\  bykt      --n 1m --stages ... --dists ... --m 20000 --reps 3   (per-write time by exclusive-prefix depth)
    \\  selftest  --ops 200k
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
    try out.print("# RamusDB COW investigation harness: optimize={s} libc={} key={d}B value={d}B\n", .{ @tagName(builtin.mode), builtin.link_libc, key_len, value_len });

    const n = try flagNum(args, "--n", 1_000_000);
    const dists_s = flag(args, "--dists") orelse "uniform,zipf";
    const op: Op = if (std.mem.eql(u8, flag(args, "--op") orelse "update", "insert")) .insert else .update;
    const theta = if (flag(args, "--theta")) |t| try std.fmt.parseFloat(f64, t) else 0.99;

    if (std.mem.eql(u8, mode, "selftest")) {
        const ops = try flagNum(args, "--ops", 200_000);
        const T = SelfTest(tim);
        try T.run(gpa, out, ops, 3000, false, 1);
        try T.run(gpa, out, ops, 3000, true, 2);
        try T.run(gpa, out, ops, 300, false, 3);
        try T.run(gpa, out, ops, 300, true, 4);
        try T.run(gpa, out, ops, 40000, false, 5);
        const C = SelfTest(cnt);
        try C.run(gpa, out, ops / 4, 3000, false, 6);
        try C.run(gpa, out, ops / 4, 3000, true, 7);
        return;
    }

    if (std.mem.eql(u8, mode, "time")) window_override = try flagNum(args, "--m", 0);
    const alloc_name = flag(args, "--alloc") orelse "libc";
    const ga: Allocator = if (std.mem.eql(u8, alloc_name, "smp")) std.heap.smp_allocator else gpa;
    try out.print("# allocator={s}\n", .{alloc_name});
    const stages = try parseList(gpa, flag(args, "--stages") orelse "0,1k,10k,100k,300k,1m");
    if (std.mem.eql(u8, mode, "counts")) {
        for ([_]Dist{ .uniform, .zipf }) |dist| {
            if (!has(dists_s, @tagName(dist))) continue;
            if (op == .insert and dist == .zipf) continue;
            for (stages) |w0| {
                try runCounts(gpa, out, n, w0, windowFor(w0), dist, op, theta, false);
                try runCounts(gpa, out, n, w0, windowFor(w0), dist, op, theta, true);
            }
        }
    } else if (std.mem.eql(u8, mode, "time")) {
        const reps = try flagNum(args, "--reps", 5);
        const vs = flag(args, "--variants") orelse "solo,prod,base,suffix,base_pf,suffix_pf";
        var variants: std.ArrayList(Variant) = .empty;
        inline for (comptime std.meta.tags(Variant)) |tag| {
            if (has(vs, @tagName(tag))) try variants.append(gpa, tag);
        }
        for ([_]Dist{ .uniform, .zipf }) |dist| {
            if (!has(dists_s, @tagName(dist))) continue;
            if (op == .insert and dist == .zipf) continue;
            for (stages) |w0| {
                const m = windowFor(w0);
                const stream = try buildStream(gpa, n, w0 + m, dist, op, theta, 0xC0FFEE + @as(u64, @backingInt(dist)));
                defer gpa.free(stream);
                for (0..reps) |rep| {
                    for (0..variants.items.len) |j| {
                        try runTime(io, ga, out, n, w0, dist, op, stream, variants.items[(j + rep) % variants.items.len], rep);
                    }
                }
            }
        }
    } else if (std.mem.eql(u8, mode, "bykt")) {
        const m = try flagNum(args, "--m", 20000);
        const reps = try flagNum(args, "--reps", 3);
        for ([_]Dist{ .uniform, .zipf }) |dist| {
            if (!has(dists_s, @tagName(dist))) continue;
            for (stages) |w0| {
                const stream = try buildStream(gpa, n, w0 + m, dist, .update, theta, 0xC0FFEE + @as(u64, @backingInt(dist)));
                defer gpa.free(stream);
                for (0..reps) |_| {
                    try runByK(io, ga, out, n, w0, m, dist, stream, false);
                    try runByK(io, ga, out, n, w0, m, dist, stream, true);
                }
            }
        }
    } else {
        try out.print("{s}", .{usage});
    }
}
