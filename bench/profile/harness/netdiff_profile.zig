//! Phase 7a net-DIFF validation harness (experiment; NOT part of the product).
//!
//! Links one generated engine tree (`-Mengine=bench/build/profile/netdiff/{ctl,origin}/engine.zig`,
//! made by make_experiment_netdiff.py) or the production engine (`src/engine/engine.zig`). Modes that
//! need DIFF require the `origin` tree (`@hasDecl(Engine, "diffRoots")`).
//!
//!   selftest  correctness: directed cases + randomized multi-branch fuzz against model maps, five
//!             hash configurations; every check compares b0/b1/b2/b3 and LIMIT with the oracle,
//!             checks refcounts (origins included), structure, origin physical digests, GETs.
//!   diff      DIFF latency, work counts and allocations per scenario and variant (cold / warm).
//!   diffcol   the same for collision-heavy hash functions.
//!   mem       exact memory retention per lifecycle scenario (live bytes, census of all roots vs
//!             current roots = bytes pinned only by origins).
//!   write     SET / DEL cost per window and arm (base, fork, forkmain, drop, parentrw, snaps).
//!   forkcost  BRANCH + DELBRANCH pairs on a populated tree.
//!
//! Output: `R <kind> key=value ...` records on stdout; summarize_netdiff.py reads them.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Engine = @import("engine");
const Index = @typeInfo(@FieldType(Engine, "index")).pointer.child;
const Root = Index.Root;

const has_origin = @hasDecl(Engine, "diffRoots");
const main_branch = Engine.default_branch;
const key_len = 16;
const value_len = 64;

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

fn makeKey(buf: *[key_len]u8, i: u64) void {
    _ = std.fmt.bufPrint(buf, "k{d:0>15}", .{i}) catch unreachable;
}

fn keyId(key: []const u8) u64 {
    return std.fmt.parseInt(u64, key[1..], 10) catch unreachable;
}

fn makeValue(buf: *[value_len]u8, ver: u64) void {
    for (buf, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));
    std.mem.writeInt(u64, buf[0..8], ver, .little);
}

fn now(io: Io) Io.Timestamp {
    return Io.Timestamp.now(io, .awake);
}

fn nsBetween(a: Io.Timestamp, b: Io.Timestamp) u64 {
    return @intCast(a.durationTo(b).toNanoseconds());
}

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

fn median(xs: []u64) u64 {
    std.mem.sort(u64, xs, {}, std.sort.asc(u64));
    return xs[xs.len / 2];
}

/// Counts allocator calls (any allocation by anything using this allocator).
const Counting = struct {
    backing: Allocator,
    allocs: u64 = 0,
    bytes: u64 = 0,

    fn allocator(self: *Counting) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.allocs += 1;
        self.bytes += len;
        return self.backing.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(m, a, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.allocs += 1;
        return self.backing.rawRemap(m, a, n, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(m, a, ra);
    }
};

/// Streams a large buffer to push the tree out of the caches before a "cold" measurement.
const Evictor = struct {
    buf: []u8,
    fn run(self: *Evictor) void {
        var i: usize = 0;
        while (i < self.buf.len) : (i += 64) self.buf[i] +%= 1;
        std.mem.doNotOptimizeAway(self.buf[self.buf.len / 2]);
    }
};

const Out = *Io.Writer;

fn populate(engine: *Engine, n: usize) !void {
    var kb: [key_len]u8 = undefined;
    var vb: [value_len]u8 = undefined;
    for (0..n) |i| {
        makeKey(&kb, i);
        makeValue(&vb, i);
        try engine.set(main_branch, &kb, &vb);
    }
}

fn setVer(engine: *Engine, branch: []const u8, id: u64, ver: u64) !void {
    var kb: [key_len]u8 = undefined;
    var vb: [value_len]u8 = undefined;
    makeKey(&kb, id);
    makeValue(&vb, ver);
    try engine.set(branch, &kb, &vb);
}

fn delId(engine: *Engine, branch: []const u8, id: u64) !bool {
    var kb: [key_len]u8 = undefined;
    makeKey(&kb, id);
    return engine.del(branch, &kb);
}

/// A seeded random permutation of 0..n (u32 ids).
fn permutation(gpa: Allocator, n: usize, seed: u64) ![]u32 {
    const p = try gpa.alloc(u32, n);
    for (p, 0..) |*x, i| x.* = @intCast(i);
    var r: Rng = .{ .s = seed };
    var i = n;
    while (i > 1) {
        i -= 1;
        const j = r.below(i + 1);
        std.mem.swap(u32, &p[i], &p[j]);
    }
    return p;
}

// --- hash configurations (as the ownership tests) ------------------------------------------

fn hFull(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key);
}
fn h12(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0xFFF;
}
fn h10(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0x3FF;
}
fn h3(seed: u64, key: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, key) & 0x7;
}
fn hAll(seed: u64, key: []const u8) u64 {
    _ = seed;
    _ = key;
    return 0x5A5A;
}
const hash_cfgs = [_]struct { name: []const u8, f: Index.HashFn }{
    .{ .name = "wyhash64", .f = hFull },
    .{ .name = "12bit", .f = h12 },
    .{ .name = "10bit", .f = h10 },
    .{ .name = "3bit", .f = h3 },
    .{ .name = "collide_all", .f = hAll },
};

// --- DIFF dispatch --------------------------------------------------------------------------

const Variant = enum { b0, b1, b2, b3 };

/// Timing sink: counts kinds and folds a byte of every key (keeps the walk observable).
const Sink = struct {
    added: u64 = 0,
    updated: u64 = 0,
    removed: u64 = 0,
    chk: u64 = 0,
    fn emit(s: *Sink, kind: Index.DiffKind, key: []const u8) Index.DiffStop!void {
        switch (kind) {
            .added => s.added += 1,
            .updated => s.updated += 1,
            .removed => s.removed += 1,
        }
        s.chk +%= key[key.len - 1];
    }
    fn total(s: Sink) u64 {
        return s.added + s.updated + s.removed;
    }
};

fn runVariant(idx: *const Index, a: Root, b: Root, v: Variant, comptime counting: bool, counts: *Index.DiffCounts, ctx: anytype, comptime emit: fn (@TypeOf(ctx), Index.DiffKind, []const u8) Index.DiffStop!void) Index.DiffStop!void {
    switch (v) {
        .b0 => try idx.diffExp(a, b, .b0, counting, counts, ctx, emit),
        .b1 => try idx.diffExp(a, b, .b1, counting, counts, ctx, emit),
        .b2 => try idx.diffExp(a, b, .b2, counting, counts, ctx, emit),
        .b3 => try idx.diffLookupExp(a, b, ctx, emit),
    }
}

// --- correctness: model-based --------------------------------------------------------------

const Map = std.AutoHashMapUnmanaged(u32, u32); // key id -> value version
const n_slots = 12;
const slot_names = [n_slots][]const u8{ "main", "b1", "b2", "b3", "b4", "b5", "b6", "b7", "b8", "b9", "b10", "b11" };

/// Test keys/values have variable length; version 0 is the empty value.
fn tKey(buf: []u8, id: u32) []const u8 {
    return std.fmt.bufPrint(buf, "s{d}", .{id}) catch unreachable;
}
fn tVal(buf: []u8, ver: u32) []const u8 {
    if (ver == 0) return buf[0..0];
    return std.fmt.bufPrint(buf, "v{d}-{s}", .{ ver, "abcdefghij"[0 .. ver % 10] }) catch unreachable;
}

const ModelSlot = struct {
    live: bool = false,
    cur: Map = .empty,
    origin: ?Map = null,
    origin_digest: u64 = 0,
};

const Coverage = struct {
    checks: u64 = 0,
    diffs_checked: u64 = 0,
    limit_checks: u64 = 0,
    changes_seen: [3]u64 = .{ 0, 0, 0 },
    empty_diffs: u64 = 0,
    untouched_diffs: u64 = 0,
    counts: Index.DiffCounts = .{},
};

const Fuzz = struct {
    gpa: Allocator,
    engine: Engine,
    m: [n_slots]ModelSlot = @splat(.{}),
    pool: u32,
    rng: Rng,
    cov: *Coverage,

    fn init(gpa: Allocator, hash: Index.HashFn, pool: u32, seed: u64, cov: *Coverage) !Fuzz {
        var f: Fuzz = .{ .gpa = gpa, .engine = try Engine.initWithOptions(gpa, .{ .hash_fn = hash }), .pool = pool, .rng = .{ .s = seed | 1 }, .cov = cov };
        f.m[0].live = true;
        return f;
    }

    fn deinit(f: *Fuzz) void {
        for (&f.m) |*s| {
            s.cur.deinit(f.gpa);
            if (s.origin) |*o| o.deinit(f.gpa);
        }
        f.engine.deinit(); // asserts no live root refs and no live bytes (leak check)
    }

    fn set(f: *Fuzz, slot: usize, id: u32, ver: u32) !void {
        var kb: [32]u8 = undefined;
        var vb: [32]u8 = undefined;
        try f.engine.set(slot_names[slot], tKey(&kb, id), tVal(&vb, ver));
        try f.m[slot].cur.put(f.gpa, id, ver);
    }

    fn del(f: *Fuzz, slot: usize, id: u32) !void {
        var kb: [32]u8 = undefined;
        const existed = try f.engine.del(slot_names[slot], tKey(&kb, id));
        if (existed != f.m[slot].cur.remove(id)) return error.DelResultMismatch;
    }

    fn branch(f: *Fuzz, src: usize, dst: usize) !void {
        try f.engine.createBranch(slot_names[dst], slot_names[src]);
        f.m[dst] = .{ .live = true, .cur = try f.m[src].cur.clone(f.gpa), .origin = try f.m[src].cur.clone(f.gpa) };
        const r = try f.engine.diffRoots(slot_names[dst]);
        f.m[dst].origin_digest = Index.physicalDigest(r.origin);
    }

    fn delBranch(f: *Fuzz, slot: usize) !void {
        try f.engine.deleteBranch(slot_names[slot]);
        f.m[slot].cur.deinit(f.gpa);
        if (f.m[slot].origin) |*o| o.deinit(f.gpa);
        f.m[slot] = .{};
    }

    fn originVer(f: *Fuzz, slot: usize, id: u32) ?u32 {
        return if (f.m[slot].origin) |o| o.get(id) else null;
    }

    fn randomLive(f: *Fuzz, include_main: bool) ?usize {
        var c: [n_slots]usize = undefined;
        var k: usize = 0;
        for (f.m, 0..) |s, i| if (s.live and (include_main or i != 0)) {
            c[k] = i;
            k += 1;
        };
        return if (k == 0) null else c[f.rng.below(k)];
    }

    fn randomDead(f: *Fuzz) ?usize {
        var c: [n_slots]usize = undefined;
        var k: usize = 0;
        for (f.m, 0..) |s, i| if (!s.live) {
            c[k] = i;
            k += 1;
        };
        return if (k == 0) null else c[f.rng.below(k)];
    }

    /// One random operation.
    fn step(f: *Fuzz) !void {
        const r = f.rng.below(100);
        const slot = f.randomLive(true) orelse return;
        const id: u32 = @intCast(f.rng.below(f.pool));
        if (r < 38) {
            try f.set(slot, id, @intCast(f.rng.below(5)));
        } else if (r < 58) {
            try f.del(slot, id);
        } else if (r < 66) {
            // SET back to the fork-point value (or delete if absent at the fork)
            if (f.originVer(slot, id)) |v| try f.set(slot, id, v) else try f.del(slot, id);
        } else if (r < 72) {
            // same-value rewrite
            if (f.m[slot].cur.get(id)) |v| try f.set(slot, id, v);
        } else if (r < 76) {
            // insert then delete a key absent at the fork
            const fresh: u32 = f.pool + @as(u32, @intCast(f.rng.below(f.pool)));
            try f.set(slot, fresh, 1);
            try f.del(slot, fresh);
        } else if (r < 80) {
            // delete then reinsert the fork-point value
            if (f.originVer(slot, id)) |v| {
                try f.del(slot, id);
                try f.set(slot, id, v);
            }
        } else if (r < 90) {
            const dst = f.randomDead() orelse return;
            try f.branch(slot, dst);
        } else {
            const victim = f.randomLive(false) orelse return;
            try f.delBranch(victim);
        }
    }

    const Collect = struct {
        gpa: Allocator,
        got: std.AutoHashMapUnmanaged(u32, Index.DiffKind) = .empty,
        dup: bool = false,
        oom: bool = false,
        fn emit(c: *Collect, kind: Index.DiffKind, key: []const u8) Index.DiffStop!void {
            const id: u32 = std.fmt.parseInt(u32, key[1..], 10) catch unreachable;
            const gop = c.got.getOrPut(c.gpa, id) catch {
                c.oom = true;
                return;
            };
            if (gop.found_existing) c.dup = true;
            gop.value_ptr.* = kind;
        }
        fn emitVoid(c: *Collect, kind: Index.DiffKind, key: []const u8) void {
            emit(c, kind, key) catch {};
        }
    };

    /// Expected net changes of `slot` from the model maps.
    fn expected(f: *Fuzz, slot: usize, out: *std.AutoHashMapUnmanaged(u32, Index.DiffKind)) !void {
        const o = f.m[slot].origin.?;
        const c = f.m[slot].cur;
        var it = o.iterator();
        while (it.next()) |e| {
            if (c.get(e.key_ptr.*)) |v| {
                if (!valuesEqual(v, e.value_ptr.*)) try out.put(f.gpa, e.key_ptr.*, .updated);
            } else try out.put(f.gpa, e.key_ptr.*, .removed);
        }
        var it2 = c.iterator();
        while (it2.next()) |e| {
            if (!o.contains(e.key_ptr.*)) try out.put(f.gpa, e.key_ptr.*, .added);
        }
    }

    fn valuesEqual(a: u32, b: u32) bool {
        var ba: [32]u8 = undefined;
        var bb: [32]u8 = undefined;
        return std.mem.eql(u8, tVal(&ba, a), tVal(&bb, b));
    }

    fn sameSet(a: *const std.AutoHashMapUnmanaged(u32, Index.DiffKind), b: *const std.AutoHashMapUnmanaged(u32, Index.DiffKind)) bool {
        if (a.count() != b.count()) return false;
        var it = a.iterator();
        while (it.next()) |e| {
            const k = b.get(e.key_ptr.*) orelse return false;
            if (k != e.value_ptr.*) return false;
        }
        return true;
    }

    /// Full verification of every live branch against the model.
    fn check(f: *Fuzz) !void {
        f.cov.checks += 1;
        try f.engine.checkIndex();
        var kb: [32]u8 = undefined;
        var vb: [32]u8 = undefined;
        for (&f.m, 0..) |*s, slot| {
            if (!s.live) continue;
            const name = slot_names[slot];
            // GETs agree with the model (the engine patch did not break reads).
            for (0..2 * f.pool) |i| {
                const id: u32 = @intCast(i);
                const got = try f.engine.get(name, tKey(&kb, id));
                if (s.cur.get(id)) |v| {
                    if (got == null or !std.mem.eql(u8, got.?, tVal(&vb, v))) return error.GetMismatch;
                } else if (got != null) return error.GetMismatch;
            }
            const cur_root = f.engine.branches.get(name).?.root;
            try f.engine.index.checkStructure(cur_root);
            if (slot == 0) {
                if (f.engine.diffRoots(name)) |_| return error.MainHasOrigin else |e| if (e != error.NotDerivative) return e;
                continue;
            }
            const r = try f.engine.diffRoots(name);
            try f.engine.index.checkStructure(r.origin);
            if (Index.physicalDigest(r.origin) != s.origin_digest) return error.OriginChanged;
            if (r.origin.node == r.current.node) f.cov.untouched_diffs += 1;

            var exp: std.AutoHashMapUnmanaged(u32, Index.DiffKind) = .empty;
            defer exp.deinit(f.gpa);
            try f.expected(slot, &exp);
            if (exp.count() == 0) f.cov.empty_diffs += 1;
            var it = exp.valueIterator();
            while (it.next()) |k| f.cov.changes_seen[@backingInt(k.*)] += 1;

            for ([_]Variant{ .b0, .b1, .b2, .b3 }) |v| {
                var col: Collect = .{ .gpa = f.gpa };
                defer col.got.deinit(f.gpa);
                var counts: Index.DiffCounts = .{};
                const before = f.engine.index.stats.allocs;
                runVariant(&f.engine.index.*, r.origin, r.current, v, true, &counts, &col, Collect.emit) catch unreachable;
                if (f.engine.index.stats.allocs != before) return error.DiffAllocated;
                if (col.oom) return error.OutOfMemory;
                if (col.dup) return error.DuplicateChange;
                if (!sameSet(&col.got, &exp)) {
                    std.debug.print("mismatch: variant {s} branch {s} expected {d} got {d}\n", .{ @tagName(v), name, exp.count(), col.got.count() });
                    return error.DiffMismatch;
                }
                if (v == .b0) f.cov.counts.add(counts);
                f.cov.diffs_checked += 1;
            }
            // LIMIT semantics through the engine entry point
            const total = exp.count();
            const lim = f.rng.below(total + 3);
            var col: Collect = .{ .gpa = f.gpa };
            defer col.got.deinit(f.gpa);
            const more = try f.engine.diff(name, lim, &col, Collect.emitVoid);
            if (col.got.count() != @min(lim, total)) return error.LimitCount;
            if (more != (total > lim)) return error.LimitMore;
            var it3 = col.got.iterator();
            while (it3.next()) |e| {
                const k = exp.get(e.key_ptr.*) orelse return error.LimitWrongChange;
                if (k != e.value_ptr.*) return error.LimitWrongKind;
            }
            f.cov.limit_checks += 1;
        }
    }

    fn expectCounts(f: *Fuzz, slot: usize, added: usize, updated: usize, removed: usize) !void {
        try f.check();
        var exp: std.AutoHashMapUnmanaged(u32, Index.DiffKind) = .empty;
        defer exp.deinit(f.gpa);
        try f.expected(slot, &exp);
        var c = [3]usize{ 0, 0, 0 };
        var it = exp.valueIterator();
        while (it.next()) |k| c[@backingInt(k.*)] += 1;
        if (c[0] != added or c[1] != updated or c[2] != removed) {
            std.debug.print("directed: expected a/u/r {d}/{d}/{d}, model {d}/{d}/{d}\n", .{ added, updated, removed, c[0], c[1], c[2] });
            return error.DirectedMismatch;
        }
    }
};

fn directed(gpa: Allocator, out: Out, cov: *Coverage) !void {
    for (hash_cfgs) |hc| {
        for ([_]u32{ 3, 64, 1000 }) |pool| {
            var f = try Fuzz.init(gpa, hc.f, pool, 7, cov);
            defer f.deinit();
            for (0..pool) |i| try f.set(0, @intCast(i), @intCast(i % 4 + 1));
            const d = 1;
            // no changes (untouched): origin and current are one table
            try f.branch(0, d);
            const r0 = try f.engine.diffRoots(slot_names[d]);
            if (r0.origin.node != r0.current.node) return error.NotShared;
            try f.expectCounts(d, 0, 0, 0);
            // ADDED, UPDATED, REMOVED
            try f.set(d, pool + 1, 1);
            try f.expectCounts(d, 1, 0, 0);
            try f.set(d, 0, 9);
            try f.expectCounts(d, 1, 1, 0);
            try f.del(d, 1);
            try f.expectCounts(d, 1, 1, 1);
            try f.delBranch(d);
            // SET back to original
            try f.branch(0, d);
            try f.set(d, 2, 8);
            try f.set(d, 2, f.m[0].cur.get(2).?);
            try f.expectCounts(d, 0, 0, 0);
            // insert then delete
            try f.set(d, pool + 5, 3);
            try f.del(d, pool + 5);
            try f.expectCounts(d, 0, 0, 0);
            // delete then reinsert the original value
            try f.del(d, 0);
            try f.set(d, 0, f.m[0].cur.get(0).?);
            try f.expectCounts(d, 0, 0, 0);
            // same-value rewrite of every key
            for (0..pool) |i| try f.set(d, @intCast(i), f.m[0].cur.get(@intCast(i)).?);
            try f.expectCounts(d, 0, 0, 0);
            try f.delBranch(d);
            // empty current: delete everything
            try f.branch(0, d);
            for (0..pool) |i| try f.del(d, @intCast(i));
            if (f.engine.branches.get(slot_names[d]).?.root.node != null) return error.NotEmpty;
            try f.expectCounts(d, 0, 0, pool);
            try f.delBranch(d);
            // large divergence: update all, delete half, insert as many new
            try f.branch(0, d);
            for (0..pool) |i| try f.set(d, @intCast(i), 7);
            for (0..pool / 2) |i| try f.del(d, @intCast(2 * i));
            for (0..pool) |i| try f.set(d, pool + @as(u32, @intCast(i)), 2);
            try f.check();
            try f.delBranch(d);
            // multiple independent forks while the parent evolves
            try f.branch(0, 2);
            try f.set(0, 0, 6);
            try f.branch(0, 3);
            try f.set(0, 1, 6);
            try f.set(2, pool + 9, 1);
            try f.set(3, 2, 5);
            try f.expectCounts(2, 1, 0, 0); // the parent's later writes are not in b2's diff
            try f.check();
            // nested fork, parent deleted
            try f.branch(3, 4);
            try f.set(4, 2, 6); // b3 had set key 2 to 5 before b4 forked from it
            try f.delBranch(3);
            try f.expectCounts(4, 0, 1, 0);
            try f.check();
        }
        // empty origin: fork of an empty branch
        {
            var f = try Fuzz.init(gpa, hc.f, 100, 9, cov);
            defer f.deinit();
            try f.branch(0, 1); // main is empty
            for (0..100) |i| try f.set(1, @intCast(i), 1);
            try f.expectCounts(1, 100, 0, 0);
            // empty origin and empty current
            try f.branch(0, 2);
            try f.expectCounts(2, 0, 0, 0);
        }
        try out.print("R selftest_directed hash={s} ok=1\n", .{hc.name});
    }
}

fn selftest(gpa: Allocator, out: Out, seeds: usize, ops: usize, check_every: usize) !void {
    var cov: Coverage = .{};
    try directed(gpa, out, &cov);
    var cov_f: Coverage = .{};
    for (0..seeds) |seed| {
        const hc = hash_cfgs[seed % hash_cfgs.len];
        const pools = [_]u32{ 8, 64, 512, 2000 };
        const pool = pools[(seed / hash_cfgs.len) % pools.len];
        var f = try Fuzz.init(gpa, hc.f, pool, 0x9E3779B97F4A7C15 *% (seed + 1), &cov_f);
        defer f.deinit();
        for (0..ops) |i| {
            f.step() catch |e| {
                std.debug.print("seed {d} step {d}: {s}\n", .{ seed, i, @errorName(e) });
                return e;
            };
            if ((i + 1) % check_every == 0) f.check() catch |e| {
                std.debug.print("seed {d} check after step {d} (hash {s}, pool {d}): {s}\n", .{ seed, i, hc.name, pool, @errorName(e) });
                return e;
            };
        }
        try f.check();
    }
    for ([_]struct { n: []const u8, c: *Coverage }{ .{ .n = "directed", .c = &cov }, .{ .n = "fuzz", .c = &cov_f } }) |x| {
        const c = x.c;
        try out.print("R selftest_cov part={s} seeds={d} ops={d} checks={d} diffs_checked={d} limit_checks={d} added={d} updated={d} removed={d} empty_diffs={d} untouched={d} table_pairs={d} entry_pairs={d} one_sided_tables={d} entry_vs_table_a={d} entry_vs_table_b={d} bucket_pairs={d} bucket_key_cmps={d}\n", .{
            x.n,                  seeds,                     ops,                       c.checks,                  c.diffs_checked,       c.limit_checks,
            c.changes_seen[0],    c.changes_seen[1],         c.changes_seen[2],         c.empty_diffs,             c.untouched_diffs,     c.counts.table_pairs,
            c.counts.entry_pairs, c.counts.one_sided_tables, c.counts.entry_vs_table_a, c.counts.entry_vs_table_b, c.counts.bucket_pairs, c.counts.bucket_key_cmps,
        });
    }
}

// --- DIFF timing ----------------------------------------------------------------------------

const Scen = enum { untouched, noop1, setback1, insdel1, delre1, upd01, upd1, upd10, fixed1k, mix1, upd1par, upd50, upd100, del100 };

/// Key id -> current version (null = absent) for every key the scenario touched on `exp`.
const Track = std.AutoHashMapUnmanaged(u64, ?u64);

const DiffCtx = struct {
    gpa: Allocator,
    io: Io,
    out: Out,
    engine: *Engine,
    counting: *Counting,
    evict: *Evictor,
    n: usize,
    perm: []const u32,
    reps: usize,
    variants: []const Variant,
    label: []const u8,
};

fn applyScen(c: *DiffCtx, s: Scen, track: *Track, offset: usize) !void {
    const n = c.n;
    const take = struct {
        fn f(cx: *DiffCtx, off: usize, i: usize) u64 {
            return cx.perm[(off + i) % cx.n];
        }
    }.f;
    const frac: usize = switch (s) {
        .noop1, .setback1, .insdel1, .delre1, .upd1, .mix1, .upd1par => n / 100,
        .upd01 => n / 1000,
        .upd10 => n / 10,
        .fixed1k => @min(1000, n),
        .upd50 => n / 2,
        .upd100, .del100 => n,
        .untouched => 0,
    };
    var ver: u64 = 1 << 40;
    for (0..frac) |i| {
        const id = take(c, offset, i);
        switch (s) {
            .untouched => {},
            .noop1 => {
                try setVer(c.engine, "exp", id, id);
                try track.put(c.gpa, id, id);
            },
            .setback1 => {
                try setVer(c.engine, "exp", id, ver);
                try setVer(c.engine, "exp", id, id);
                try track.put(c.gpa, id, id);
            },
            .insdel1 => {
                const fresh = n + id;
                try setVer(c.engine, "exp", fresh, 1);
                _ = try delId(c.engine, "exp", fresh);
                try track.put(c.gpa, fresh, null);
            },
            .delre1 => {
                _ = try delId(c.engine, "exp", id);
                try setVer(c.engine, "exp", id, id);
                try track.put(c.gpa, id, id);
            },
            .upd01, .upd1, .upd10, .fixed1k, .upd50, .upd100, .upd1par => {
                try setVer(c.engine, "exp", id, ver);
                try track.put(c.gpa, id, ver);
            },
            .mix1 => switch (i % 3) {
                0 => {
                    try setVer(c.engine, "exp", id, ver);
                    try track.put(c.gpa, id, ver);
                },
                1 => {
                    _ = try delId(c.engine, "exp", id);
                    try track.put(c.gpa, id, null);
                },
                else => {
                    try setVer(c.engine, "exp", n + id, ver);
                    try track.put(c.gpa, n + id, ver);
                },
            },
            .del100 => {
                _ = try delId(c.engine, "exp", id);
                try track.put(c.gpa, id, null);
            },
        }
        ver += 1;
    }
    if (s == .upd1par) {
        // the parent writes as many other keys after the fork
        for (0..frac) |i| try setVer(c.engine, "p", take(c, offset + n / 2, i), ver + i);
    }
}

fn expectedCounts(c: *DiffCtx, track: *const Track) [3]u64 {
    var r = [3]u64{ 0, 0, 0 };
    var it = track.iterator();
    while (it.next()) |e| {
        const id = e.key_ptr.*;
        const orig: ?u64 = if (id < c.n) id else null;
        const cur = e.value_ptr.*;
        if (orig == null and cur != null) r[0] += 1 else if (orig != null and cur == null) r[2] += 1 else if (orig != null and cur != null and orig.? != cur.?) r[1] += 1;
    }
    return r;
}

/// Exact verification against the track (untimed). `full`: compare the change set, else counts.
fn verifyVariant(c: *DiffCtx, r: Engine.DiffRoots, v: Variant, track: *const Track, exp: [3]u64) !void {
    var sink: Sink = .{};
    var counts: Index.DiffCounts = .{};
    runVariant(c.engine.index, r.origin, r.current, v, false, &counts, &sink, Sink.emit) catch unreachable;
    if (sink.added != exp[0] or sink.updated != exp[1] or sink.removed != exp[2]) {
        std.debug.print("{s}: variant {s} a/u/r {d}/{d}/{d} expected {d}/{d}/{d}\n", .{ c.label, @tagName(v), sink.added, sink.updated, sink.removed, exp[0], exp[1], exp[2] });
        return error.DiffCountMismatch;
    }
    if (track.count() > 2_000_000) return;
    const Check = struct {
        t: *const Track,
        n: usize,
        bad: bool = false,
        fn emit(k: *@This(), kind: Index.DiffKind, key: []const u8) Index.DiffStop!void {
            const id = keyId(key);
            const cur = k.t.get(id) orelse {
                k.bad = true;
                return;
            };
            const orig: ?u64 = if (id < k.n) id else null;
            const want: Index.DiffKind = if (orig == null) .added else if (cur == null) .removed else .updated;
            if (want != kind) k.bad = true;
        }
    };
    var ck: Check = .{ .t = track, .n = c.n };
    runVariant(c.engine.index, r.origin, r.current, v, false, &counts, &ck, Check.emit) catch unreachable;
    if (ck.bad) return error.DiffSetMismatch;
}

fn timeOne(c: *DiffCtx, r: Engine.DiffRoots, v: Variant, cold: bool) !struct { ns: u64, total: u64 } {
    var sink: Sink = .{};
    var counts: Index.DiffCounts = .{};
    if (cold) {
        c.evict.run();
        const t0 = now(c.io);
        runVariant(c.engine.index, r.origin, r.current, v, false, &counts, &sink, Sink.emit) catch unreachable;
        const t1 = now(c.io);
        std.mem.doNotOptimizeAway(sink.chk);
        return .{ .ns = nsBetween(t0, t1), .total = sink.total() };
    }
    // warm: repeat until >= 5 ms, report the mean per call
    runVariant(c.engine.index, r.origin, r.current, v, false, &counts, &sink, Sink.emit) catch unreachable;
    var iters: u64 = 0;
    const t0 = now(c.io);
    var t1 = t0;
    while (true) {
        sink = .{};
        runVariant(c.engine.index, r.origin, r.current, v, false, &counts, &sink, Sink.emit) catch unreachable;
        iters += 1;
        t1 = now(c.io);
        if (nsBetween(t0, t1) >= 5_000_000) break;
    }
    std.mem.doNotOptimizeAway(sink.chk);
    return .{ .ns = nsBetween(t0, t1) / iters, .total = sink.total() };
}

fn runDiffScen(c: *DiffCtx, s: Scen, offset: usize) !void {
    try c.engine.createBranch("p", main_branch);
    try c.engine.createBranch("exp", "p");
    var track: Track = .empty;
    defer track.deinit(c.gpa);
    const ta = now(c.io);
    try applyScen(c, s, &track, offset);
    const tb = now(c.io);
    const exp = expectedCounts(c, &track);
    const r = try c.engine.diffRoots("exp");

    for (c.variants) |v| try verifyVariant(c, r, v, &track, exp);

    // work counts (b0 and b2) and allocations during a DIFF
    for ([_]Variant{ .b0, .b2 }) |v| {
        var sink: Sink = .{};
        var counts: Index.DiffCounts = .{};
        const a0 = c.counting.allocs;
        const s0 = c.engine.index.stats.allocs;
        runVariant(c.engine.index, r.origin, r.current, v, true, &counts, &sink, Sink.emit) catch unreachable;
        try c.out.print("R diffwork {s} scen={s} n={d} variant={s} table_pairs={d} slots={d} entry_pairs={d} key_bytes={d} value_bytes={d} one_sided_tables={d} evt_a={d} evt_b={d} bucket_pairs={d} bucket_key_cmps={d} emitted={d} allocs={d} index_allocs={d}\n", .{
            c.label,             @tagName(s),            c.n,                @tagName(v),             counts.table_pairs,               counts.slots,
            counts.entry_pairs,  counts.key_bytes,       counts.value_bytes, counts.one_sided_tables, counts.entry_vs_table_a,          counts.entry_vs_table_b,
            counts.bucket_pairs, counts.bucket_key_cmps, counts.emitted,     c.counting.allocs - a0,  c.engine.index.stats.allocs - s0,
        });
    }

    for ([_]bool{ true, false }) |cold| {
        const ns = try c.gpa.alloc(u64, c.reps);
        defer c.gpa.free(ns);
        for (c.variants, 0..) |_, vi0| {
            _ = vi0;
        }
        var per = try c.gpa.alloc([]u64, c.variants.len);
        defer c.gpa.free(per);
        for (per) |*p| p.* = try c.gpa.alloc(u64, c.reps);
        defer for (per) |p| c.gpa.free(p);
        var total: u64 = 0;
        for (0..c.reps) |rep| {
            for (0..c.variants.len) |j| {
                const vi = (j + rep) % c.variants.len;
                const res = try timeOne(c, r, c.variants[vi], cold);
                per[vi][rep] = res.ns;
                total = res.total;
            }
        }
        for (c.variants, 0..) |v, vi| {
            const sorted = per[vi];
            std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
            try c.out.print("R difftime {s} scen={s} n={d} variant={s} cold={d} reps={d} changes={d} ns_med={d} ns_min={d} ns_max={d} apply_ms={d}\n", .{
                c.label, @tagName(s), c.n, @tagName(v), @intFromBool(cold), c.reps, total, sorted[sorted.len / 2], sorted[0], sorted[sorted.len - 1], nsBetween(ta, tb) / 1_000_000,
            });
        }
    }

    // LIMIT with early termination (engine entry point, b0)
    if (s == .upd10 or s == .upd100 or s == .del100) {
        for ([_]usize{ 100, 10_000 }) |lim| {
            const ns = try c.gpa.alloc(u64, c.reps);
            defer c.gpa.free(ns);
            var got: usize = 0;
            var more = false;
            for (0..c.reps) |rep| {
                const Cnt = struct {
                    k: usize = 0,
                    fn emit(x: *@This(), kind: Index.DiffKind, key: []const u8) void {
                        _ = kind;
                        x.k += key.len;
                    }
                };
                var cnt: Cnt = .{};
                c.evict.run();
                const t0 = now(c.io);
                more = try c.engine.diff("exp", lim, &cnt, Cnt.emit);
                const t1 = now(c.io);
                ns[rep] = nsBetween(t0, t1);
                got = cnt.k / key_len;
            }
            try c.out.print("R difflimit {s} scen={s} n={d} limit={d} reported={d} more={d} cold=1 ns_med={d}\n", .{ c.label, @tagName(s), c.n, lim, got, @intFromBool(more), median(ns) });
        }
    }

    try c.engine.deleteBranch("exp");
    try c.engine.deleteBranch("p");
}

fn diffMode(io: Io, gpa: Allocator, out: Out, args: []const [:0]const u8) !void {
    if (!has_origin) return error.NeedsOriginEngine;
    const sizes = try parseList(gpa, flag(args, "--n") orelse "100k,1m");
    const reps = try flagNum(args, "--reps", 7);
    const scen_s = flag(args, "--scen") orelse "all";
    const var_s = flag(args, "--variants") orelse "b0,b1,b2,b3";
    var variants: std.ArrayList(Variant) = .empty;
    for ([_]Variant{ .b0, .b1, .b2, .b3 }) |v| if (has(var_s, @tagName(v))) try variants.append(gpa, v);
    var evict: Evictor = .{ .buf = try gpa.alloc(u8, 256 << 20) };
    @memset(evict.buf, 1);
    for (sizes) |n| {
        var counting: Counting = .{ .backing = gpa };
        var engine = try Engine.init(counting.allocator());
        defer engine.deinit();
        const t0 = now(io);
        try populate(&engine, n);
        const t1 = now(io);
        const perm = try permutation(gpa, n, 0xD1FF + n);
        defer gpa.free(perm);
        try out.print("R diffsetup n={d} populate_ms={d} live_idx={d}\n", .{ n, nsBetween(t0, t1) / 1_000_000, engine.index.stats.liveBytes() });
        var c: DiffCtx = .{ .gpa = gpa, .io = io, .out = out, .engine = &engine, .counting = &counting, .evict = &evict, .n = n, .perm = perm, .reps = reps, .variants = variants.items, .label = "main" };
        var offset: usize = 0;
        for (std.enums.values(Scen)) |s| {
            if (!std.mem.eql(u8, scen_s, "all") and !has(scen_s, @tagName(s))) continue;
            try runDiffScen(&c, s, offset);
            offset += n / 7;
        }
    }
}

fn diffColMode(io: Io, gpa: Allocator, out: Out, args: []const [:0]const u8) !void {
    if (!has_origin) return error.NeedsOriginEngine;
    const reps = try flagNum(args, "--reps", 5);
    var evict: Evictor = .{ .buf = try gpa.alloc(u8, 256 << 20) };
    @memset(evict.buf, 1);
    const cases = [_]struct { hash: usize, n: usize, label: []const u8 }{
        .{ .hash = 1, .n = 100_000, .label = "col12" },
        .{ .hash = 3, .n = 10_000, .label = "col3" },
        .{ .hash = 4, .n = 2_000, .label = "colall" },
    };
    const variants = [_]Variant{ .b0, .b2, .b3 };
    for (cases) |cs| {
        var counting: Counting = .{ .backing = gpa };
        var engine = try Engine.initWithOptions(counting.allocator(), .{ .hash_fn = hash_cfgs[cs.hash].f });
        defer engine.deinit();
        try populate(&engine, cs.n);
        const perm = try permutation(gpa, cs.n, 0xC011 + cs.n);
        defer gpa.free(perm);
        var c: DiffCtx = .{ .gpa = gpa, .io = io, .out = out, .engine = &engine, .counting = &counting, .evict = &evict, .n = cs.n, .perm = perm, .reps = reps, .variants = &variants, .label = cs.label };
        for ([_]Scen{ .untouched, .fixed1k, .upd1, .noop1 }) |s| try runDiffScen(&c, s, 0);
    }
}

// --- memory retention -----------------------------------------------------------------------

const MemCtx = struct {
    gpa: Allocator,
    out: Out,
    engine: *Engine,
    scen: []const u8,
    rng: Rng,
    n: usize,
};

fn memRecord(m: *MemCtx, step: []const u8) !void {
    const st = m.engine.index.stats;
    const all = try m.engine.census(); // ctl: current roots; origin: current roots + origins
    var roots: std.ArrayList(Root) = .empty;
    defer roots.deinit(m.gpa);
    var it = m.engine.branches.valueIterator();
    while (it.next()) |b| try roots.append(m.gpa, b.root);
    const cur = try m.engine.index.census(roots.items);
    try m.out.print("R mem scen={s} step={s} branches={d} live={d} alloc_total={d} freed_total={d} reach_all={d} reach_cur={d} pinned_by_origins={d} live_matches_reach={d}\n", .{
        m.scen, step, m.engine.branchCount(), st.liveBytes(), st.alloc_bytes, st.freed_bytes, all.liveBytes(), cur.liveBytes(), all.liveBytes() - cur.liveBytes(), @intFromBool(all.liveBytes() == st.liveBytes()),
    });
}

fn memWrites(m: *MemCtx, branch: []const u8, w: usize) !void {
    var ver: u64 = 1 << 40;
    for (0..w) |_| {
        try setVer(m.engine, branch, m.rng.below(m.n), ver);
        ver += 1;
    }
}

fn memMode(gpa: Allocator, out: Out, args: []const [:0]const u8) !void {
    const n = try flagNum(args, "--n", 1_000_000);
    const ws = try parseList(gpa, flag(args, "--ws") orelse "10k,100k,1m");
    const which = flag(args, "--scen") orelse "all";
    const names = [_][]const u8{ "s1_idle", "s2_parent_writes", "s3_child_writes", "s4_both_write", "s5_parent_deleted", "s6_k_same_snapshot", "s7_staggered", "s8_9_cleanup" };
    for (names, 0..) |name, si| {
        if (!std.mem.eql(u8, which, "all") and !has(which, name)) continue;
        const wlist: []const usize = if (si <= 4) ws else &.{0};
        for (wlist) |w| {
            var engine = try Engine.init(gpa);
            defer engine.deinit();
            try populate(&engine, n);
            var label_buf: [64]u8 = undefined;
            const label = try std.fmt.bufPrint(&label_buf, "{s}_w{d}", .{ name, w });
            var m: MemCtx = .{ .gpa = gpa, .out = out, .engine = &engine, .scen = label, .rng = .{ .s = 0xA11CE + si * 31 + w }, .n = n };
            try memRecord(&m, "base");
            switch (si) {
                0 => {
                    try engine.createBranch("d", main_branch);
                    try memRecord(&m, "forked");
                },
                1 => {
                    try engine.createBranch("d", main_branch);
                    try memWrites(&m, main_branch, w);
                    try memRecord(&m, "parent_wrote");
                    try engine.deleteBranch("d");
                    try memRecord(&m, "child_deleted");
                },
                2 => {
                    try engine.createBranch("d", main_branch);
                    try memWrites(&m, "d", w);
                    try memRecord(&m, "child_wrote");
                    try engine.deleteBranch("d");
                    try memRecord(&m, "child_deleted");
                },
                3 => {
                    try engine.createBranch("d", main_branch);
                    try memWrites(&m, main_branch, w);
                    try memWrites(&m, "d", w);
                    try memRecord(&m, "both_wrote");
                    try engine.deleteBranch("d");
                    try memRecord(&m, "child_deleted");
                },
                4 => {
                    try engine.createBranch("p", main_branch);
                    try memWrites(&m, "p", w);
                    try engine.createBranch("d", "p");
                    try memWrites(&m, "d", w);
                    try memRecord(&m, "parent_and_child_wrote");
                    try engine.deleteBranch("p");
                    try memRecord(&m, "parent_deleted");
                    try engine.deleteBranch("d");
                    try memRecord(&m, "child_deleted");
                },
                5 => {
                    for ([_]usize{ 1, 10, 100 }) |k| {
                        var nb: [16]u8 = undefined;
                        for (0..k) |i| try engine.createBranch(try std.fmt.bufPrint(&nb, "d{d}", .{i}), main_branch);
                        for (0..k) |i| try memWrites(&m, try std.fmt.bufPrint(&nb, "d{d}", .{i}), 10_000);
                        var sb: [32]u8 = undefined;
                        try memRecord(&m, try std.fmt.bufPrint(&sb, "k{d}_children_wrote", .{k}));
                        try memWrites(&m, main_branch, 100_000);
                        try memRecord(&m, try std.fmt.bufPrint(&sb, "k{d}_parent_wrote", .{k}));
                        for (0..k) |i| try engine.deleteBranch(try std.fmt.bufPrint(&nb, "d{d}", .{i}));
                        try memRecord(&m, try std.fmt.bufPrint(&sb, "k{d}_children_deleted", .{k}));
                    }
                },
                6, 7 => {
                    var nb: [16]u8 = undefined;
                    var sb: [32]u8 = undefined;
                    for (0..10) |i| {
                        try engine.createBranch(try std.fmt.bufPrint(&nb, "d{d}", .{i}), main_branch);
                        try memWrites(&m, main_branch, 100_000);
                        try memRecord(&m, try std.fmt.bufPrint(&sb, "fork{d}_then_parent_100k", .{i}));
                    }
                    for (0..10) |i| try memWrites(&m, try std.fmt.bufPrint(&nb, "d{d}", .{i}), 10_000);
                    try memRecord(&m, "children_wrote_10k_each");
                    if (si == 7) {
                        for (0..10) |i| {
                            try engine.deleteBranch(try std.fmt.bufPrint(&nb, "d{d}", .{i}));
                            try memRecord(&m, try std.fmt.bufPrint(&sb, "deleted_d{d}", .{i}));
                        }
                        try engine.deleteBranch(main_branch);
                        try memRecord(&m, "all_deleted");
                    }
                },
                else => unreachable,
            }
        }
    }
}

// --- write path -----------------------------------------------------------------------------

const Arm = enum { base, fork, forkmain, drop, parentrw, snaps, childrw };
const WOp = enum { update, delete };

fn writeMode(io: Io, gpa: Allocator, out: Out, args: []const [:0]const u8) !void {
    const n = try flagNum(args, "--n", 1_000_000);
    const reps = try flagNum(args, "--reps", 1);
    const eng = flag(args, "--eng") orelse "?";
    const arms_s = flag(args, "--arms") orelse "base,fork,forkmain,drop,parentrw,snaps,childrw";
    const op: WOp = if (std.mem.eql(u8, flag(args, "--op") orelse "update", "delete")) .delete else .update;
    const total: usize = if (op == .update) try flagNum(args, "--writes", 1_000_000) else try flagNum(args, "--writes", 300_000);
    const ck = try parseList(gpa, flag(args, "--ckpts") orelse "1k,10k,30k,100k,300k,1m");
    const drop_at: usize = 10_000;
    const batch: usize = 1000;
    const del_perm = try permutation(gpa, n, 0xDE1);
    defer gpa.free(del_perm);
    const rw_perm = try permutation(gpa, n, 0x5EED);
    defer gpa.free(rw_perm);

    for (0..reps) |rep| {
        const all_arms = std.enums.values(Arm);
        for (0..all_arms.len) |j| {
            const arm = all_arms[(j + rep) % all_arms.len];
            if (!has(arms_s, @tagName(arm))) continue;
            var engine = try Engine.init(gpa);
            defer engine.deinit();
            try populate(&engine, n);
            var rng: Rng = .{ .s = 0xFEED };
            var ver: u64 = 1 << 40;
            for (0..50_000) |_| { // warm-up, as branch_profile
                try setVer(&engine, main_branch, rng.below(n), ver);
                ver += 1;
            }
            var target: []const u8 = main_branch;
            switch (arm) {
                .base, .snaps => {},
                .fork, .drop => {
                    try engine.createBranch("dev", main_branch);
                    target = "dev";
                },
                .forkmain => try engine.createBranch("dev", main_branch),
                .parentrw => {
                    try engine.createBranch("dev", main_branch);
                    for (rw_perm) |id| {
                        try setVer(&engine, main_branch, id, ver);
                        ver += 1;
                    }
                    target = "dev";
                },
                .childrw => {
                    // the derivative first rewrites every key (untimed), then the parent writes
                    try engine.createBranch("dev", main_branch);
                    for (rw_perm) |id| {
                        try setVer(&engine, "dev", id, ver);
                        ver += 1;
                    }
                },
            }
            var stream: Rng = .{ .s = 0xC0FFEE + @as(u64, @backingInt(op)) };
            var done: usize = 0;
            var ci: usize = 0;
            var win_ns: u64 = 0;
            var win_lo: usize = 0;
            var d_allocs: u64 = 0;
            var d_bytes: u64 = 0;
            var d_inplace: u64 = 0;
            var snaps: usize = 0;
            while (done < total and ci < ck.len) {
                // side operations between batches (untimed)
                if (arm == .drop and done == drop_at) try engine.deleteBranch(main_branch);
                if (arm == .snaps and done % 10_000 == 0 and snaps < 10) {
                    var nb: [16]u8 = undefined;
                    const name = try std.fmt.bufPrint(&nb, "s{d}", .{snaps});
                    try engine.createBranch(name, main_branch);
                    for (0..1000) |_| {
                        try setVer(&engine, name, rng.below(n), ver);
                        ver += 1;
                    }
                    snaps += 1;
                }
                const st0 = engine.index.stats;
                const t0 = now(io);
                for (0..batch) |b| {
                    const i = done + b;
                    if (op == .update) {
                        try setVer(&engine, target, stream.below(n), ver + i);
                    } else {
                        _ = try delId(&engine, target, del_perm[i]);
                    }
                }
                const t1 = now(io);
                const st1 = engine.index.stats;
                ver += batch;
                win_ns += nsBetween(t0, t1);
                d_allocs += st1.allocs - st0.allocs;
                d_bytes += st1.alloc_bytes - st0.alloc_bytes;
                d_inplace += if (op == .update) (st1.in_place_updates - st0.in_place_updates) else (st1.in_place_deletes - st0.in_place_deletes);
                done += batch;
                if (done >= ck[ci]) {
                    const ops = done - win_lo;
                    try out.print("R win eng={s} op={s} arm={s} rep={d} n={d} lo={d} hi={d} ns_op={d:.1} allocs_op={d:.3} bytes_op={d:.1} inplace_pct={d:.1} live={d}\n", .{
                        eng,                                                            @tagName(op),                                                     @tagName(arm),                                                   rep,                                                                       n,                              win_lo, done,
                        @as(f64, @floatFromInt(win_ns)) / @as(f64, @floatFromInt(ops)), @as(f64, @floatFromInt(d_allocs)) / @as(f64, @floatFromInt(ops)), @as(f64, @floatFromInt(d_bytes)) / @as(f64, @floatFromInt(ops)), 100.0 * @as(f64, @floatFromInt(d_inplace)) / @as(f64, @floatFromInt(ops)), engine.index.stats.liveBytes(),
                    });
                    win_ns = 0;
                    d_allocs = 0;
                    d_bytes = 0;
                    d_inplace = 0;
                    win_lo = done;
                    ci += 1;
                }
            }
        }
    }
}

fn forkCostMode(io: Io, gpa: Allocator, out: Out, args: []const [:0]const u8) !void {
    const n = try flagNum(args, "--n", 1_000_000);
    const pairs = try flagNum(args, "--pairs", 100_000);
    const reps = try flagNum(args, "--reps", 5);
    const eng = flag(args, "--eng") orelse "?";
    var engine = try Engine.init(gpa);
    defer engine.deinit();
    try populate(&engine, n);
    const ns = try gpa.alloc(u64, reps);
    defer gpa.free(ns);
    for (0..reps) |rep| {
        const t0 = now(io);
        for (0..pairs) |_| {
            try engine.createBranch("tmp", main_branch);
            try engine.deleteBranch("tmp");
        }
        ns[rep] = nsBetween(t0, now(io));
    }
    try out.print("R forkcost eng={s} n={d} pairs={d} ns_per_pair_med={d:.1}\n", .{ eng, n, pairs, @as(f64, @floatFromInt(median(ns))) / @as(f64, @floatFromInt(pairs)) });
}

const usage =
    \\netdiff_profile <mode> [options]
    \\  selftest  --seeds 200 --ops 3000 --check-every 50        (origin engine)
    \\  diff      --n 100k,1m --reps 7 --scen all|a,b --variants b0,b1,b2,b3   (origin engine)
    \\  diffcol   --reps 5                                        (origin engine)
    \\  mem       --n 1m --ws 10k,100k,1m --scen all|s1_idle,...
    \\  write     --eng NAME --op update|delete --n 1m --reps 1 --arms base,fork,forkmain,drop,parentrw,snaps
    \\  forkcost  --eng NAME --n 1m --pairs 100k --reps 5
    \\
;

pub fn main(init: std.process.Init) !void {
    var buf: [16384]u8 = undefined;
    // Streaming, not positional: several invocations append to one file (`>>`); positional writes
    // would each start at offset 0 and overwrite the previous output (the trap of L89i).
    var fw: Io.File.Writer = .initStreaming(.stdout(), init.io, &buf);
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
    try out.print("# netdiff_profile: optimize={s} libc={} origin_engine={} key={d}B value={d}B\n", .{ @tagName(builtin.mode), builtin.link_libc, has_origin, key_len, value_len });
    if (std.mem.eql(u8, mode, "selftest")) {
        if (!has_origin) return error.NeedsOriginEngine;
        try selftest(gpa, out, try flagNum(args, "--seeds", 200), try flagNum(args, "--ops", 3000), try flagNum(args, "--check-every", 50));
    } else if (std.mem.eql(u8, mode, "diff")) {
        try diffMode(io, gpa, out, args);
    } else if (std.mem.eql(u8, mode, "diffcol")) {
        try diffColMode(io, gpa, out, args);
    } else if (std.mem.eql(u8, mode, "mem")) {
        try memMode(gpa, out, args);
    } else if (std.mem.eql(u8, mode, "write")) {
        try writeMode(io, gpa, out, args);
    } else if (std.mem.eql(u8, mode, "forkcost")) {
        try forkCostMode(io, gpa, out, args);
    } else {
        try out.print("{s}", .{usage});
    }
}
