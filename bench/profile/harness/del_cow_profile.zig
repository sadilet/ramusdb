//! Shared-path DEL investigation harness (Phase 6.4; measurement tool, NOT part of the product).
//!
//! Three modules are linked and never mixed up (same scheme as cow_profile.zig):
//!   `engine`  the unmodified production Engine (timing arm `prod`, the reference);
//!   `cnt`     generated copy of trie_index.zig with the operation counters of make_instrumented.py,
//!             the experiment (`tryDeleteSuffixExp`) and the probe `delPathInfo` (COUNTS only);
//!   `tim`     generated copy with the experiment and the probe, NO counters (TIMING only).
//! See make_experiment_del.py. The copies run production logic in arm `base` and the experiment in arm
//! `suffix`; `prod` checks the copies against the real `Engine.del`.
//!
//! State under test: `main` holds N keys; `dev` was forked from it and has since received W0 writes
//! (`--warm set`: SET updates of existing keys, uniform or Zipf, through the production `setConsuming`;
//! `--warm del`: DELs of W0 distinct keys through the production DEL), while `main` stays alive and
//! untouched. Then a window of M DELs on `dev` is observed: distinct existing keys (`--op hit`) or
//! absent keys (`--op miss`). `solo` is the same without the fork (exclusive in-place DEL).
//! Phase 6.4b: `prod_solo` is the production `Engine.del` without the fork (the exclusive-DEL gate), and
//! `--audit 1` checks the production arms after the window (checkIndex, census, what dropping the fork
//! frees). Write each invocation's output to its own file: stdout is written positionally (L89i).
//!
//!   counts    per window DEL: allocations, bytes, frees, slots copied, retains, releases, grouped by
//!             `k` (leading exclusively owned tables of the walked path) and by collapse (tables that
//!             vanish by canonical collapse); path shape per level; exact audit at the end.
//!   time      ns per DEL of the window for the arms (`Variant`), interleaved, order rotating.
//!   bykt      per-DEL timestamps grouped by (k, in place, collapse).
//!   selftest  differential fuzz of the experiment against the production fallback (4 hash configs),
//!             branch isolation witness, and an OOM sweep at every allocation of the experiment.
//!
//! Output: one record per line, `R <kind> key=value ...`; summarize_del_cow.py reads them.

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

// --- helpers (as in cow_profile.zig, cf. L70) -------------------------------------------------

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

/// Zipf rank -> key id, scrambled so hot keys are not adjacent ids (as cow_profile.zig).
fn scramble(rank: usize, n: usize) u32 {
    return @intCast((@as(u64, rank) *% 0x9E3779B97F4A7C15 >> 7) % n);
}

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
const Warm = enum { set, del };
const Op = enum { hit, miss };

/// `count` SET-update ids (with repeats) over 0..n-1.
fn setStream(gpa: Allocator, n: usize, count: usize, dist: Dist, theta: f64, seed: u64) ![]u32 {
    const s = try gpa.alloc(u32, count);
    var rng: Rng = .{ .s = seed };
    switch (dist) {
        .uniform => for (s) |*x| {
            x.* = @intCast(rng.below(n));
        },
        .zipf => {
            const z = Zipf.init(n, theta);
            for (s) |*x| x.* = scramble(z.next(&rng), n);
        },
    }
    return s;
}

/// `count` DISTINCT ids over 0..n-1, in deletion order: uniform = a random permutation prefix;
/// zipf = first occurrences of a Zipf stream (hot keys first).
fn distinctIds(gpa: Allocator, n: usize, count: usize, dist: Dist, theta: f64, seed: u64) ![]u32 {
    std.debug.assert(count <= n);
    const s = try gpa.alloc(u32, count);
    errdefer gpa.free(s);
    var rng: Rng = .{ .s = seed };
    switch (dist) {
        .uniform => {
            const perm = try gpa.alloc(u32, n);
            defer gpa.free(perm);
            for (perm, 0..) |*x, i| x.* = @intCast(i);
            for (0..count) |i| {
                const j = i + rng.below(n - i);
                std.mem.swap(u32, &perm[i], &perm[j]);
                s[i] = perm[i];
            }
        },
        .zipf => {
            const z = Zipf.init(n, theta);
            const seen = try gpa.alloc(bool, n);
            defer gpa.free(seen);
            @memset(seen, false);
            var got: usize = 0;
            var draws: usize = 0;
            while (got < count) : (draws += 1) {
                if (draws > 64 * count + 1_000_000) return error.ZipfExhausted;
                const id = scramble(z.next(&rng), n);
                if (seen[id]) continue;
                seen[id] = true;
                s[got] = id;
                got += 1;
            }
        },
    }
    return s;
}

/// The warm-up stream and the window keys of one cell. Identical for every arm.
const Plan = struct {
    warm: []u32,
    win: []u32,

    fn build(gpa: Allocator, n: usize, w0: usize, m: usize, dist: Dist, warm: Warm, op: Op, theta: f64) !Plan {
        const seed = 0xD31E7E + @as(u64, @backingInt(dist)) * 7919 + @as(u64, @backingInt(warm)) * 104729;
        var p: Plan = undefined;
        switch (warm) {
            .set => {
                p.warm = try setStream(gpa, n, w0, dist, theta, seed);
                errdefer gpa.free(p.warm);
                p.win = if (op == .hit) try distinctIds(gpa, n, m, dist, theta, seed ^ 0xABCDEF) else try gpa.alloc(u32, m);
            },
            .del => {
                const all = try distinctIds(gpa, n, if (op == .hit) w0 + m else w0, dist, theta, seed);
                defer gpa.free(all);
                p.warm = try gpa.dupe(u32, all[0..w0]);
                errdefer gpa.free(p.warm);
                p.win = if (op == .hit) try gpa.dupe(u32, all[w0..]) else try gpa.alloc(u32, m);
            },
        }
        if (op == .miss) for (p.win, 0..) |*x, i| {
            x.* = @intCast(n + i); // never inserted
        };
        return p;
    }

    fn deinit(p: *Plan, gpa: Allocator) void {
        gpa.free(p.warm);
        gpa.free(p.win);
    }
};

/// Window length for a stage: long enough to be stable, short enough to stay in the stage.
var window_override: usize = 0;

fn windowFor(w0: usize) usize {
    if (window_override != 0) return window_override;
    return std.math.clamp(w0 / 4, 1000, 20000);
}

fn fillKeys(gpa: Allocator, ids: []const u32) ![]u8 {
    const buf = try gpa.alloc(u8, ids.len * key_len);
    for (ids, 0..) |id, i| makeKey(buf[i * key_len ..][0..key_len], id);
    return buf;
}

// --- drivers (the production Engine logic, over any index copy) -------------------------------

/// The engine's SET today (Phase 6.3b): `setConsuming`.
fn setOp(comptime Idx: type, idx: *Idx, root: *Idx.Root, key: []const u8, value: []const u8) !void {
    _ = try idx.setConsuming(root, key, value);
}

/// The engine's DEL: `Engine.del` with `tryDeleteInPlace` (base) or the experiment (suffix) first.
fn delOp(comptime Idx: type, idx: *Idx, root: *Idx.Root, key: []const u8, comptime suffix: bool) !bool {
    const r = if (suffix) try idx.tryDeleteSuffixExp(root, key) else try idx.tryDeleteInPlace(root, key);
    switch (r) {
        .removed => return true,
        .absent => return false,
        .ineligible => {},
    }
    const nr = try idx.delete(root.*, key);
    const existed = nr.len != root.len;
    idx.release(root.*);
    root.* = nr;
    return existed;
}

/// A populated index with the writer root `w` and, when forked, the other owner `other` (`main`).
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
                try setOp(Idx, idx, &root, &kb, &vb);
            }
            if (forked) idx.retain(root);
            return .{ .idx = idx, .w = root, .other = if (forked) root else null };
        }

        /// Warm-up with production logic in every arm, so every arm starts from the same state.
        fn warm(self: *Self, plan: Plan, how: Warm) !void {
            var kb: [key_len]u8 = undefined;
            const vb: [value_len]u8 = @splat('w');
            for (plan.warm) |id| {
                makeKey(&kb, id);
                switch (how) {
                    .set => try setOp(Idx, self.idx, &self.w, &kb, &vb),
                    .del => _ = try delOp(Idx, self.idx, &self.w, &kb, false),
                }
            }
        }

        fn deinit(self: *Self) void {
            self.idx.release(self.w);
            if (self.other) |o| self.idx.release(o);
            self.idx.deinit();
        }
    };
}

// --- counts ---------------------------------------------------------------------------------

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
};

fn printAcc(out: *Io.Writer, a: Acc, total_ops: u64, tags: []const u8, group: []const u8) !void {
    const o: f64 = @floatFromInt(@max(a.ops, 1));
    try out.print("R cnt {s} group={s} ops={d} share={d:.4}", .{ tags, group, a.ops, @as(f64, @floatFromInt(a.ops)) / @as(f64, @floatFromInt(@max(total_ops, 1))) });
    inline for (comptime std.meta.fieldNames(cnt.Prof), 0..) |name, i| {
        try out.print(" {s}={d:.3}", .{ name, @as(f64, @floatFromInt(a.prof[i])) / o });
    }
    const names = [4][]const u8{ "allocs", "alloc_bytes", "frees", "freed_bytes" };
    for (names, a.st) |nm, v| try out.print(" {s}={d:.3}", .{ nm, @as(f64, @floatFromInt(v)) / o });
    try out.print("\n", .{});
}

/// Shape of the DEL paths of `ids` from root `r`: per level how many reach it, mean slots, share of
/// exclusively owned tables; distributions of k, of collapse depth and of the leaf table size.
fn emitPathShape(out: *Io.Writer, idx: *cnt, r: cnt.Root, keys: []const u8, count: usize, tags: []const u8) !void {
    var reach: [14]u64 = @splat(0);
    var nsum: [14]u64 = @splat(0);
    var priv: [14]u64 = @splat(0);
    var kdist: [15]u64 = @splat(0);
    var cdist: [15]u64 = @splat(0);
    var shared_len: [15]u64 = @splat(0);
    var leaf2: u64 = 0;
    var found: u64 = 0;
    for (0..count) |i| {
        const pi = idx.delPathInfo(r, keys[i * key_len ..][0..key_len]);
        for (0..pi.depth) |l| {
            reach[l] += 1;
            nsum[l] += pi.n[l];
            priv[l] += @intFromBool(l < pi.excl_prefix);
        }
        kdist[pi.excl_prefix] += 1;
        shared_len[pi.depth - pi.excl_prefix] += 1;
        cdist[pi.collapse] += 1;
        leaf2 += @intFromBool(pi.leaf_n == 2);
        found += @intFromBool(pi.found);
    }
    const t: f64 = @floatFromInt(count);
    for (0..14) |l| {
        if (reach[l] == 0) continue;
        const rc: f64 = @floatFromInt(reach[l]);
        try out.print("R path {s} lvl={d} reach={d:.4} slots={d:.2} private={d:.4}\n", .{ tags, l, rc / t, @as(f64, @floatFromInt(nsum[l])) / rc, @as(f64, @floatFromInt(priv[l])) / rc });
    }
    try out.print("R kdist {s}", .{tags});
    for (kdist, 0..) |c, k| if (c != 0) try out.print(" k{d}={d:.4}", .{ k, @as(f64, @floatFromInt(c)) / t });
    try out.print("\nR sdist {s}", .{tags});
    for (shared_len, 0..) |c, k| if (c != 0) try out.print(" s{d}={d:.4}", .{ k, @as(f64, @floatFromInt(c)) / t });
    try out.print("\nR cdist {s}", .{tags});
    for (cdist, 0..) |c, k| if (c != 0) try out.print(" c{d}={d:.4}", .{ k, @as(f64, @floatFromInt(c)) / t });
    try out.print(" leaf2={d:.4} found={d:.4}\n", .{ @as(f64, @floatFromInt(leaf2)) / t, @as(f64, @floatFromInt(found)) / t });
}

fn runCounts(gpa: Allocator, out: *Io.Writer, n: usize, w0: usize, m: usize, dist: Dist, warm: Warm, op: Op, theta: f64, comptime suffix: bool) !void {
    var plan = try Plan.build(gpa, n, w0, m, dist, warm, op, theta);
    defer plan.deinit(gpa);
    var rig = try Rig(cnt).build(gpa, n, true);
    defer rig.deinit();
    try rig.warm(plan, warm);
    const keys = try fillKeys(gpa, plan.win);
    defer gpa.free(keys);

    var tag_buf: [200]u8 = undefined;
    const tags = try std.fmt.bufPrint(&tag_buf, "variant={s} dist={s} warm={s} op={s} n={d} w0={d} m={d}", .{ if (suffix) "suffix" else "base", @tagName(dist), @tagName(warm), @tagName(op), n, w0, m });

    if (!suffix) try emitPathShape(out, rig.idx, rig.w, keys, @min(m, 20000), tags);

    var by_k: [15]Acc = @splat(.{});
    var by_c: [4]Acc = @splat(.{});
    var by_kc: [15][2]Acc = @splat(@splat(.{}));
    var all: Acc = .{};
    const st = &rig.idx.stats;
    const e0 = cnt.exp_del;
    const live0 = st.liveBytes();
    var existed: usize = 0;
    for (0..m) |i| {
        const key = keys[i * key_len ..][0..key_len];
        const pi = rig.idx.delPathInfo(rig.w, key);
        const p0 = cnt.prof;
        const s0 = st.*;
        existed += @intFromBool(try delOp(cnt, rig.idx, &rig.w, key, suffix));
        const p1 = cnt.prof;
        const s1 = st.*;
        all.add(p0, p1, s0, s1);
        by_k[pi.excl_prefix].add(p0, p1, s0, s1);
        by_c[@min(pi.collapse, 3)].add(p0, p1, s0, s1);
        by_kc[pi.excl_prefix][@intFromBool(pi.collapse > 0)].add(p0, p1, s0, s1);
    }
    try printAcc(out, all, all.ops, tags, "all");
    var gb: [16]u8 = undefined;
    for (by_k, 0..) |a, k| if (a.ops != 0) try printAcc(out, a, all.ops, tags, try std.fmt.bufPrint(&gb, "k{d}", .{k}));
    for (by_c, 0..) |a, c| if (a.ops != 0) try printAcc(out, a, all.ops, tags, try std.fmt.bufPrint(&gb, "c{d}", .{c}));
    for (by_kc, 0..) |row, k| for (row, 0..) |a, c| if (a.ops != 0) try printAcc(out, a, all.ops, tags, try std.fmt.bufPrint(&gb, "k{d}c{d}", .{ k, c }));
    const e1 = cnt.exp_del;
    try out.print("R outcome {s} existed={d} in_place_deletes={d} in_place_misses={d} fallbacks={d} exp_node={d} exp_entry={d} exp_climb={d} exp_climb_tables={d} exp_miss={d} exp_empty={d} live_delta_per_op={d:.2}\n", .{
        tags,                existed,                                                                                                 st.in_place_deletes, st.in_place_delete_misses,         st.in_place_delete_fallbacks,
        e1.node - e0.node,   e1.entry - e0.entry,                                                                                     e1.climb - e0.climb, e1.climb_tables - e0.climb_tables, e1.miss - e0.miss,
        e1.empty - e0.empty, (@as(f64, @floatFromInt(st.liveBytes())) - @as(f64, @floatFromInt(live0))) / @as(f64, @floatFromInt(m)),
    });
    // Exact audit at scale: refcounts (also proves live bytes == reachable bytes), structure, and
    // content digests that must be identical for base and suffix (and `other` must never change).
    const roots = [_]cnt.Root{ rig.w, rig.other.? };
    try rig.idx.checkRefcounts(&roots);
    try rig.idx.checkStructure(rig.w);
    try rig.idx.checkStructure(rig.other.?);
    try out.print("R audit {s} refcounts=ok structure=ok digest_w={x} digest_other={x} len_w={d} live_bytes={d}\n", .{
        tags, cnt.shapeDigest(rig.w), cnt.shapeDigest(rig.other.?), rig.w.len, st.liveBytes(),
    });
    try out.flush();
}

// --- timing ---------------------------------------------------------------------------------

const Variant = enum {
    solo, // no fork: the exclusive in-place DEL the shared-path cost is measured against
    prod, // production Engine.del on the fork (reference for the generated copies)
    base, // generated copy, production logic, on the fork
    suffix, // generated copy, shared-suffix experiment, on the fork
    solo_exp, // no fork, DEL through the experiment's entry point: does its presence cost the exclusive path?
    prod_solo, // production Engine.del, no fork: the exclusive DEL of whatever engine this binary links (Phase 6.4b gate)
};

const TimeRes = struct {
    ns_op: f64,
    allocs: f64,
    bytes: f64,
    frees: f64,
    freed: f64,
    in_place: f64,
    fallback: f64,
    existed: usize,
    /// `--audit` (prod arms only), measured after the timed window: live index bytes, whether
    /// `Engine.checkIndex` passed, the census total, and what dropping the fork frees.
    audit: ?struct { live: usize, census: usize, drop_frees: usize, drop_freed: usize, after_drop: usize } = null,
};

var audit_mode = false;

fn resFrom(comptime S: type, s0: S, s1: S, t: u64, m: usize, existed: usize) TimeRes {
    return .{
        .ns_op = perOp(t, m),
        .allocs = perOp(s1.allocs - s0.allocs, m),
        .bytes = perOp(s1.alloc_bytes - s0.alloc_bytes, m),
        .frees = perOp(s1.frees - s0.frees, m),
        .freed = perOp(s1.freed_bytes - s0.freed_bytes, m),
        .in_place = perOp((s1.in_place_deletes - s0.in_place_deletes) + (s1.in_place_delete_misses - s0.in_place_delete_misses), m),
        .fallback = perOp(s1.in_place_delete_fallbacks - s0.in_place_delete_fallbacks, m),
        .existed = existed,
    };
}

fn runTimeCopy(io: Io, gpa: Allocator, n: usize, m: usize, plan: Plan, warm: Warm, comptime suffix: bool, forked: bool) !TimeRes {
    var rig = try Rig(tim).build(gpa, n, forked);
    defer rig.deinit();
    try rig.warm(plan, warm);
    const keys = try fillKeys(gpa, plan.win);
    defer gpa.free(keys);
    const st = &rig.idx.stats;
    const s0 = st.*;
    var existed: usize = 0;
    const t0 = Io.Timestamp.now(io, .awake);
    for (0..m) |i| existed += @intFromBool(try delOp(tim, rig.idx, &rig.w, keys[i * key_len ..][0..key_len], suffix));
    const t1 = Io.Timestamp.now(io, .awake);
    return resFrom(tim.Stats, s0, st.*, nsBetween(t0, t1), m, existed);
}

fn runTimeProd(io: Io, gpa: Allocator, n: usize, m: usize, plan: Plan, warm: Warm, forked: bool) !TimeRes {
    var engine = try Engine.init(gpa);
    defer engine.deinit();
    var kb: [key_len]u8 = undefined;
    var vb: [value_len]u8 = @splat('p');
    for (0..n) |i| {
        makeKey(&kb, i);
        try engine.set(main_branch, &kb, &vb);
    }
    const br = if (forked) "dev" else main_branch;
    if (forked) try engine.createBranch("dev", main_branch);
    vb = @splat('w');
    for (plan.warm) |id| {
        makeKey(&kb, id);
        switch (warm) {
            .set => try engine.set(br, &kb, &vb),
            .del => _ = try engine.del(br, &kb),
        }
    }
    const keys = try fillKeys(gpa, plan.win);
    defer gpa.free(keys);
    const st = &engine.index.stats;
    const s0 = st.*;
    var existed: usize = 0;
    const t0 = Io.Timestamp.now(io, .awake);
    for (0..m) |i| existed += @intFromBool(try engine.del(br, keys[i * key_len ..][0..key_len]));
    const t1 = Io.Timestamp.now(io, .awake);
    var r = resFrom(@TypeOf(st.*), s0, st.*, nsBetween(t0, t1), m, existed);
    if (audit_mode) {
        try engine.checkIndex();
        const live = st.liveBytes();
        const census = (try engine.census()).liveBytes();
        const f0 = st.*;
        if (forked) try engine.deleteBranch("dev");
        try engine.checkIndex();
        r.audit = .{ .live = live, .census = census, .drop_frees = st.frees - f0.frees, .drop_freed = st.freed_bytes - f0.freed_bytes, .after_drop = st.liveBytes() };
    }
    return r;
}

fn runTime(io: Io, gpa: Allocator, out: *Io.Writer, n: usize, w0: usize, m: usize, dist: Dist, warm: Warm, op: Op, plan: Plan, v: Variant, rep: usize) !void {
    const r = switch (v) {
        .solo => try runTimeCopy(io, gpa, n, m, plan, warm, false, false),
        .prod => try runTimeProd(io, gpa, n, m, plan, warm, true),
        .prod_solo => try runTimeProd(io, gpa, n, m, plan, warm, false),
        .base => try runTimeCopy(io, gpa, n, m, plan, warm, false, true),
        .suffix => try runTimeCopy(io, gpa, n, m, plan, warm, true, true),
        .solo_exp => try runTimeCopy(io, gpa, n, m, plan, warm, true, false),
    };
    try out.print("R time variant={s} dist={s} warm={s} op={s} n={d} w0={d} m={d} rep={d} ns_op={d:.1} allocs={d:.3} bytes={d:.1} frees={d:.3} freed={d:.1} in_place={d:.4} fallback={d:.4} existed={d}\n", .{
        @tagName(v), @tagName(dist), @tagName(warm), @tagName(op), n, w0, m, rep, r.ns_op, r.allocs, r.bytes, r.frees, r.freed, r.in_place, r.fallback, r.existed,
    });
    if (r.audit) |a| try out.print("R paudit variant={s} dist={s} warm={s} op={s} n={d} w0={d} m={d} rep={d} check=ok live_bytes={d} census_bytes={d} drop_frees={d} drop_freed={d} live_after_drop={d}\n", .{
        @tagName(v), @tagName(dist), @tagName(warm), @tagName(op), n, w0, m, rep, a.live, a.census, a.drop_frees, a.drop_freed, a.after_drop,
    });
    try out.flush();
}

// --- timing by path class ---------------------------------------------------------------------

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

/// Times every DEL of the window on its own and groups them by (k, in place, collapse). The probe
/// is outside the timed region; the clock-pair cost is measured and subtracted.
fn runByK(io: Io, gpa: Allocator, out: *Io.Writer, n: usize, w0: usize, m: usize, dist: Dist, warm: Warm, plan: Plan, comptime suffix: bool) !void {
    var rig = try Rig(tim).build(gpa, n, true);
    defer rig.deinit();
    try rig.warm(plan, warm);
    const keys = try fillKeys(gpa, plan.win);
    defer gpa.free(keys);
    const times = try gpa.alloc(u64, m);
    defer gpa.free(times);
    const cls = try gpa.alloc(u8, m);
    defer gpa.free(cls);
    const clock = clockPairNs(io);
    for (0..m) |i| {
        const key = keys[i * key_len ..][0..key_len];
        const pi = rig.idx.delPathInfo(rig.w, key);
        cls[i] = @intCast(pi.excl_prefix * 4 + @as(u32, @intFromBool(pi.excl_prefix == pi.depth)) * 2 + @intFromBool(pi.collapse > 0));
        const t0 = Io.Timestamp.now(io, .awake);
        _ = try delOp(tim, rig.idx, &rig.w, key, suffix);
        const t1 = Io.Timestamp.now(io, .awake);
        times[i] = nsBetween(t0, t1);
    }
    for (0..64) |c| {
        var list: std.ArrayList(u64) = .empty;
        defer list.deinit(gpa);
        for (0..m) |i| if (cls[i] == c) try list.append(gpa, times[i]);
        if (list.items.len == 0) continue;
        std.mem.sort(u64, list.items, {}, std.sort.asc(u64));
        var sum: u64 = 0;
        for (list.items) |x| sum += x;
        try out.print("R bykt variant={s} dist={s} warm={s} n={d} w0={d} m={d} k={d} in_place={} collapse={} ops={d} share={d:.4} median_ns={d:.1} mean_ns={d:.1} clock_pair_ns={d:.1}\n", .{
            if (suffix) "suffix" else "base",                                     @tagName(dist),                                                  @tagName(warm),                     n,     w0, m, c / 4, (c / 2) % 2 == 1, c % 2 == 1, list.items.len,
            @as(f64, @floatFromInt(list.items.len)) / @as(f64, @floatFromInt(m)), @as(f64, @floatFromInt(list.items[list.items.len / 2])) - clock, perOp(sum, list.items.len) - clock, clock,
        });
    }
    try out.flush();
}

// --- selftest: differential fuzz, isolation witness, OOM sweep ---------------------------------

fn hash64(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key); // the production default
}
fn hash10(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0x3ff; // deep one-slot chains, buckets
}
fn hash3(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0x7; // 8 hash values: large buckets
}
fn hashConst(seed: u64, key: []const u8) u64 {
    _ = seed;
    _ = key;
    return 0x0123_4567_89ab_cdef; // collide-all: one chain, one bucket
}

/// Directed shape for the climb case (see `SelfTest.climb`): key ids are parsed from the key.
/// X (id 0): fragment 5 at level 0. Y (1) and Z (2): all fragments 0 up to level d, then 0 / 1 at
/// level d+1. W_l (10+l, l = 1..d): fragments 0 below level l, 1 at level l.
var directed_d: u32 = 1;
fn hashDirected(seed: u64, key: []const u8) u64 {
    _ = seed;
    const id = std.fmt.parseInt(u64, key[1..], 10) catch unreachable;
    const d: u6 = @intCast(directed_d);
    return switch (id) {
        0 => 5,
        1 => 0,
        2 => @as(u64, 1) << (5 * (d + 1)),
        else => @as(u64, 1) << @intCast(5 * (id - 10)),
    };
}

const HashCfg = struct { name: []const u8, f: tim.HashFn };
const hash_cfgs = [_]HashCfg{
    .{ .name = "wyhash64", .f = hash64 },
    .{ .name = "low10", .f = hash10 },
    .{ .name = "low3", .f = hash3 },
    .{ .name = "const", .f = hashConst },
};

const max_branches = 6;

fn SelfTest(comptime Idx: type) type {
    return struct {
        const Side = struct {
            idx: *Idx,
            roots: [max_branches]Idx.Root = undefined,
            n: usize = 0,
        };

        fn fresh(gpa: Allocator, hf: Idx.HashFn) !Side {
            const idx = try Idx.createWithOptions(gpa, .{ .hash_fn = hf });
            var s: Side = .{ .idx = idx };
            s.roots[0] = idx.emptyRoot();
            s.n = 1;
            return s;
        }

        /// Side `a` runs the production DEL, side `b` the experiment; SET, fork and drop are the
        /// same on both. Every 97 steps: equal shape digests and lengths, structure and exact
        /// refcounts on both. On `b`, every 5th DEL (small key spaces): the physical digest of
        /// every other version is unchanged by the DEL (branch isolation witness).
        fn run(gpa: Allocator, out: *Io.Writer, ops: usize, keyspace: usize, cfg: HashCfg, seed: u64) !void {
            var a = try fresh(gpa, cfg.f);
            var b = try fresh(gpa, cfg.f);
            var rng: Rng = .{ .s = seed };
            var kb: [key_len]u8 = undefined;
            var vb: [value_len]u8 = undefined;
            const e0 = Idx.exp_del;
            var dels: u64 = 0;
            var witnessed: u64 = 0;
            var other_digest: [max_branches]u64 = undefined;
            for (0..ops) |step| {
                const r = rng.below(100);
                const bi = rng.below(a.n);
                if (r < 45) {
                    makeKey(&kb, rng.below(keyspace));
                    _ = std.fmt.bufPrint(&vb, "{d:0>64}", .{step}) catch unreachable;
                    try setOp(Idx, a.idx, &a.roots[bi], &kb, &vb);
                    try setOp(Idx, b.idx, &b.roots[bi], &kb, &vb);
                } else if (r < 85) {
                    // 1 in 8 DELs targets a key that was never inserted
                    const id = if (rng.below(8) == 0) keyspace + rng.below(keyspace) else rng.below(keyspace);
                    makeKey(&kb, id);
                    const witness = keyspace <= 3000 and dels % 5 == 0;
                    if (witness) for (0..b.n) |j| {
                        other_digest[j] = Idx.physicalDigest(b.roots[j]);
                    };
                    const ea = try delOp(Idx, a.idx, &a.roots[bi], &kb, false);
                    const eb = try delOp(Idx, b.idx, &b.roots[bi], &kb, true);
                    if (ea != eb or a.roots[bi].len != b.roots[bi].len) {
                        try out.print("R selftest FAIL result mismatch step={d}\n", .{step});
                        return error.Mismatch;
                    }
                    if (witness) {
                        for (0..b.n) |j| {
                            if (j == bi or b.roots[j].node == b.roots[bi].node) continue;
                            if (Idx.physicalDigest(b.roots[j]) != other_digest[j]) {
                                try out.print("R selftest FAIL isolation step={d} branch={d}\n", .{ step, j });
                                return error.Isolation;
                            }
                        }
                        witnessed += 1;
                    }
                    dels += 1;
                } else if (r < 94 and a.n < max_branches) {
                    a.idx.retain(a.roots[bi]);
                    a.roots[a.n] = a.roots[bi];
                    a.n += 1;
                    b.idx.retain(b.roots[bi]);
                    b.roots[b.n] = b.roots[bi];
                    b.n += 1;
                } else if (r >= 94 and a.n > 1) {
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
            const e1 = Idx.exp_del;
            try out.print("R selftest {s} hash={s} ops={d} keyspace={d} dels={d} exp_node={d} exp_entry={d} exp_climb={d} exp_climb_tables={d} exp_miss={d} exp_empty={d} isolation_witnessed={d} base_allocs={d} exp_allocs={d} leak_free={}\n", .{
                if (ok) "ok" else "FAIL", cfg.name, ops, keyspace, dels, e1.node - e0.node, e1.entry - e0.entry, e1.climb - e0.climb, e1.climb_tables - e0.climb_tables, e1.miss - e0.miss, e1.empty - e0.empty, witnessed, a.idx.stats.allocs, b.idx.stats.allocs, ok,
            });
            if (!ok) return error.Leak;
            a.idx.deinit();
            b.idx.deinit();
        }

        /// Directed climb case of depth `d`: root {0: T1, 5: X}, T_l = {0: T_(l+1) or S, 1: W_l},
        /// S (level d+1) = {Y, Z}. Fork, privatize the root (SET X on the fork), then DEL W_1..W_d on
        /// the fork: each copies the shared T_l into an exclusive ONE-slot T_l' whose child stays
        /// shared. Then DEL Y collapses S to Z, which must climb over the d exclusive one-slot
        /// tables into the root. Base and experiment must agree; the experiment must report exactly
        /// one climb over d tables; `main` must be physically unchanged.
        fn climb(gpa: Allocator, out: *Io.Writer, d: u32) !void {
            directed_d = d;
            var sides: [2]Side = .{ try fresh(gpa, hashDirected), try fresh(gpa, hashDirected) };
            var kb: [key_len]u8 = undefined;
            const vb: [value_len]u8 = @splat('c');
            var main_digest: [2]u64 = undefined;
            var climb_tables: u64 = 0;
            var climbs: u64 = 0;
            inline for (0..2) |si| {
                const s = &sides[si];
                const ids = [_]usize{ 0, 1, 2 };
                for (ids) |id| {
                    makeKey(&kb, id);
                    try setOp(Idx, s.idx, &s.roots[0], &kb, &vb);
                }
                for (1..d + 1) |l| {
                    makeKey(&kb, 10 + l);
                    try setOp(Idx, s.idx, &s.roots[0], &kb, &vb);
                }
                s.idx.retain(s.roots[0]);
                s.roots[1] = s.roots[0];
                s.n = 2;
                main_digest[si] = Idx.physicalDigest(s.roots[0]);
                makeKey(&kb, 0);
                try setOp(Idx, s.idx, &s.roots[1], &kb, &vb); // privatize the root of the fork
                for (1..d + 1) |l| {
                    makeKey(&kb, 10 + l);
                    if (!try delOp(Idx, s.idx, &s.roots[1], &kb, si == 1)) return error.DirectedSetup;
                }
                const e0 = Idx.exp_del;
                makeKey(&kb, 1);
                if (!try delOp(Idx, s.idx, &s.roots[1], &kb, si == 1)) return error.DirectedSetup;
                if (si == 1) {
                    climbs = Idx.exp_del.climb - e0.climb;
                    climb_tables = Idx.exp_del.climb_tables - e0.climb_tables;
                }
                try s.idx.checkStructure(s.roots[1]);
                try s.idx.checkStructure(s.roots[0]);
                try s.idx.checkRefcounts(s.roots[0..2]);
                if (Idx.physicalDigest(s.roots[0]) != main_digest[si]) return error.Isolation;
            }
            const same = Idx.shapeDigest(sides[0].roots[1]) == Idx.shapeDigest(sides[1].roots[1]) and
                Idx.shapeDigest(sides[0].roots[0]) == Idx.shapeDigest(sides[1].roots[0]) and
                sides[1].roots[1].len == 2;
            const ok = same and climbs == 1 and climb_tables == d;
            for (&sides) |*s| {
                s.idx.release(s.roots[0]);
                s.idx.release(s.roots[1]);
                if (s.idx.stats.liveBytes() != 0) return error.Leak;
                s.idx.deinit();
            }
            try out.print("R climb {s} d={d} climbs={d} climb_tables={d} digests_equal={}\n", .{ if (ok) "ok" else "FAIL", d, climbs, climb_tables, same });
            if (!ok) return error.Climb;
        }

        /// OOM sweep of the experiment: on a forked, partly diverged index, each of `cases` random
        /// DELs is failed at its 0th, 1st, ... allocation until it succeeds. After every failure the
        /// physical digest, node and length of every root, live bytes, live allocations, root
        /// references and the experiment's outcome counters equal their values before the call, and
        /// the refcounts and structure check; then the same DEL is retried.
        fn oom(gpa: Allocator, out: *Io.Writer, keyspace: usize, cases: usize, cfg: HashCfg, seed: u64) !void {
            var fa = std.testing.FailingAllocator.init(gpa, .{});
            const idx = try Idx.createWithOptions(fa.allocator(), .{ .hash_fn = cfg.f });
            var roots: [3]Idx.Root = undefined;
            roots[0] = idx.emptyRoot();
            var rng: Rng = .{ .s = seed };
            var kb: [key_len]u8 = undefined;
            const vb: [value_len]u8 = @splat('o');
            for (0..keyspace) |i| {
                makeKey(&kb, i);
                try setOp(Idx, idx, &roots[0], &kb, &vb);
            }
            idx.retain(roots[0]);
            roots[1] = roots[0];
            // diverge root 1 a little (privatizes the top) and fork it once more (root 2)
            for (0..keyspace / 8) |_| {
                makeKey(&kb, rng.below(keyspace));
                try setOp(Idx, idx, &roots[1], &kb, &vb);
            }
            idx.retain(roots[1]);
            roots[2] = roots[1];
            for (0..keyspace / 16) |_| {
                makeKey(&kb, rng.below(keyspace));
                try setOp(Idx, idx, &roots[1], &kb, &vb);
            }
            var failures: u64 = 0;
            var deepest: usize = 0;
            const e_start = Idx.exp_del;
            for (0..cases) |_| {
                const t = 1 + rng.below(2); // root 1 or 2: both have shared tables below an exclusive top (mostly)
                makeKey(&kb, rng.below(keyspace + keyspace / 8));
                var digests: [3]u64 = undefined;
                for (roots, 0..) |r, j| digests[j] = Idx.physicalDigest(r);
                const nodes = [3]?*anyopaque{ roots[0].node, roots[1].node, roots[2].node };
                const lens = [3]usize{ roots[0].len, roots[1].len, roots[2].len };
                const s0 = idx.stats;
                const e0 = Idx.exp_del;
                var point: usize = 0;
                while (true) : (point += 1) {
                    fa.fail_index = fa.alloc_index + point;
                    if (idx.tryDeleteSuffixExp(&roots[t], &kb)) |res| {
                        fa.fail_index = std.math.maxInt(usize);
                        deepest = @max(deepest, point);
                        if (res == .ineligible) {
                            const nr = try idx.delete(roots[t], &kb);
                            idx.release(roots[t]);
                            roots[t] = nr;
                        }
                        break;
                    } else |err| {
                        fa.fail_index = std.math.maxInt(usize);
                        if (err != error.OutOfMemory) return err;
                        failures += 1;
                        for (roots, 0..) |r, j| {
                            if (Idx.physicalDigest(r) != digests[j] or @as(?*anyopaque, r.node) != nodes[j] or r.len != lens[j]) {
                                try out.print("R oom FAIL root={d} point={d}\n", .{ j, point });
                                return error.OomNotAtomic;
                            }
                        }
                        const s1 = idx.stats;
                        const e1 = Idx.exp_del;
                        if (s1.liveBytes() != s0.liveBytes() or s1.liveAllocs() != s0.liveAllocs() or s1.liveRootRefs() != s0.liveRootRefs() or
                            s1.in_place_deletes != s0.in_place_deletes or e1.node != e0.node or e1.entry != e0.entry or e1.climb != e0.climb or e1.miss != e0.miss)
                        {
                            try out.print("R oom FAIL stats point={d}\n", .{point});
                            return error.OomNotAtomic;
                        }
                        try idx.checkRefcounts(&roots);
                    }
                }
                for (roots) |r| try idx.checkStructure(r);
                try idx.checkRefcounts(&roots);
            }
            for (roots) |r| idx.release(r);
            const ok = idx.stats.liveBytes() == 0;
            const e_end = Idx.exp_del;
            try out.print("R oom {s} hash={s} keyspace={d} cases={d} induced_failures={d} deepest_point={d} exp_node={d} exp_entry={d} exp_climb={d} exp_miss={d} leak_free={}\n", .{
                if (ok) "ok" else "FAIL", cfg.name, keyspace, cases, failures, deepest, e_end.node - e_start.node, e_end.entry - e_start.entry, e_end.climb - e_start.climb, e_end.miss - e_start.miss, ok,
            });
            if (!ok) return error.Leak;
            idx.deinit();
        }
    };
}

// --- main -----------------------------------------------------------------------------------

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
    \\del_cow_profile <mode> [options]
    \\  counts    --n 1m --stages 0,1k,10k,100k,300k,1m --dists uniform,zipf --warm set|del --op hit|miss --theta 0.99 --m <window>
    \\  time      (as counts) --variants solo,prod,base,suffix --reps 5
    \\  bykt      --n 1m --stages ... --dists ... --warm ... --m 20000 --reps 3
    \\  selftest  --ops 100k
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
    try out.print("# RamusDB shared-path DEL harness: optimize={s} libc={} key={d}B value={d}B\n", .{ @tagName(builtin.mode), builtin.link_libc, key_len, value_len });

    if (std.mem.eql(u8, mode, "selftest")) {
        const ops = try flagNum(args, "--ops", 100_000);
        const T = SelfTest(tim);
        for (hash_cfgs, 0..) |cfg, i| {
            try T.run(gpa, out, ops, 3000, cfg, 11 + i);
            try T.run(gpa, out, ops, 300, cfg, 21 + i);
            try out.flush();
        }
        for (1..11) |d| try T.climb(gpa, out, @intCast(d));
        try SelfTest(cnt).climb(gpa, out, 3);
        try T.run(gpa, out, ops, 40000, hash_cfgs[0], 31);
        const C = SelfTest(cnt);
        try C.run(gpa, out, ops / 4, 3000, hash_cfgs[0], 41);
        try C.run(gpa, out, ops / 4, 3000, hash_cfgs[1], 42);
        for (hash_cfgs, 0..) |cfg, i| {
            try T.oom(gpa, out, 2000, 400, cfg, 51 + i);
            try T.oom(gpa, out, 200, 400, cfg, 61 + i);
            try out.flush();
        }
        return;
    }

    const n = try flagNum(args, "--n", 1_000_000);
    const dists_s = flag(args, "--dists") orelse "uniform,zipf";
    const warm: Warm = if (std.mem.eql(u8, flag(args, "--warm") orelse "set", "del")) .del else .set;
    const op: Op = if (std.mem.eql(u8, flag(args, "--op") orelse "hit", "miss")) .miss else .hit;
    const theta = if (flag(args, "--theta")) |t| try std.fmt.parseFloat(f64, t) else 0.99;
    window_override = try flagNum(args, "--m", 0);
    audit_mode = (try flagNum(args, "--audit", 0)) != 0;
    const stages = try parseList(gpa, flag(args, "--stages") orelse "0,1k,10k,100k,300k,1m");

    for ([_]Dist{ .uniform, .zipf }) |dist| {
        if (!has(dists_s, @tagName(dist))) continue;
        for (stages) |w0| {
            const m = windowFor(w0);
            if (warm == .del and op == .hit and w0 + m > n) continue;
            if (std.mem.eql(u8, mode, "counts")) {
                try runCounts(gpa, out, n, w0, m, dist, warm, op, theta, false);
                try runCounts(gpa, out, n, w0, m, dist, warm, op, theta, true);
            } else if (std.mem.eql(u8, mode, "time")) {
                const reps = try flagNum(args, "--reps", 5);
                const vs = flag(args, "--variants") orelse "solo,prod,base,suffix";
                var variants: std.ArrayList(Variant) = .empty;
                defer variants.deinit(gpa);
                inline for (comptime std.meta.tags(Variant)) |tag| {
                    if (has(vs, @tagName(tag))) try variants.append(gpa, tag);
                }
                var plan = try Plan.build(gpa, n, w0, m, dist, warm, op, theta);
                defer plan.deinit(gpa);
                for (0..reps) |rep| {
                    for (0..variants.items.len) |j| {
                        try runTime(io, gpa, out, n, w0, m, dist, warm, op, plan, variants.items[(j + rep) % variants.items.len], rep);
                    }
                }
            } else if (std.mem.eql(u8, mode, "bykt")) {
                const reps = try flagNum(args, "--reps", 3);
                var plan = try Plan.build(gpa, n, w0, m, dist, warm, op, theta);
                defer plan.deinit(gpa);
                for (0..reps) |_| {
                    try runByK(io, gpa, out, n, w0, m, dist, warm, plan, false);
                    try runByK(io, gpa, out, n, w0, m, dist, warm, plan, true);
                }
            } else {
                try out.print("{s}", .{usage});
                return;
            }
        }
    }
}
