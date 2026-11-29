//! Phase 7 architecture study harness: origin root (A) vs net-change ledger (B). EXPERIMENT ONLY.
//!
//! Links one engine tree: `src/engine/engine.zig` (prod), or bench/build/profile/netdiff/{ctl,origin,
//! ledger}/engine.zig (make_experiment_ledger.py). Derived from netdiff_profile.zig (Phase 7a, kept
//! unchanged); the DIFF scenarios, write arms and memory accounting use the same method for all
//! engines so that results are comparable.
//!
//!   selftest  model-based fuzz (5 hash configs, nested forks, deletions, reverts) with RANDOM
//!             ALLOCATION FAILURES, plus directed cases. Every engine call is checked: on
//!             OutOfMemory the physical state, live bytes, root refs, branch count and ledger
//!             records must be unchanged; the model is updated only after success.
//!   sweep     allocation-failure sweep: a fixed script replayed with the i-th allocation failing
//!             (once, or sticky for the rest of that call), for every i.
//!   diff      DIFF latency (origin: b0 / b2; ledger: lg = stored kinds, lgg = classify by lookup).
//!   mem       exact retained memory per lifecycle scenario.
//!   write     SET / DEL cost per window and arm (batch timing; `--lat 1`: per-op percentiles).
//!   life      fork / delete / nested / many-branch costs.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Engine = @import("engine");
const Index = @typeInfo(@FieldType(Engine, "index")).pointer.child;
const Root = Index.Root;
const BranchT = @FieldType(@FieldType(Engine, "branches").KV, "value");

const has_origin = @hasDecl(Engine, "diffRoots");
const has_ledger = @hasDecl(Engine, "ledgerStats");
const has_diff = has_origin or has_ledger;
const eng_kind = if (has_origin) "origin" else if (has_ledger) "ledger" else "plain";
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

fn pct(sorted: []const u64, p: f64) u64 {
    const i: usize = @intFromFloat(@floor(p * @as(f64, @floatFromInt(sorted.len - 1))));
    return sorted[i];
}

/// Counts allocator calls.
const Counting = struct {
    backing: Allocator,
    allocs: u64 = 0,

    fn allocator(self: *Counting) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.allocs += 1;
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

/// Fails the allocation with absolute index `fail_at` (and, if `sticky`, every later one) until
/// disarmed. Counts how many failures it produced.
const FailAlloc = struct {
    backing: Allocator,
    count: u64 = 0,
    fail_at: ?u64 = null,
    sticky: bool = false,
    failures: u64 = 0,

    fn allocator(self: *FailAlloc) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn shouldFail(self: *FailAlloc) bool {
        const i = self.count;
        self.count += 1;
        const f = self.fail_at orelse return false;
        if (i == f or (self.sticky and i > f)) {
            self.failures += 1;
            return true;
        }
        return false;
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *FailAlloc = @ptrCast(@alignCast(ctx));
        if (self.shouldFail()) return null;
        return self.backing.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *FailAlloc = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(m, a, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *FailAlloc = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(m, a, n, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *FailAlloc = @ptrCast(@alignCast(ctx));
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

/// Bytes pinned by the DIFF mechanism (not reachable from any current root), exactly: for origin
/// the census difference, for the ledger the baseline entries no current root reaches (and the
/// assertion that nothing else is pinned). Plus the ledger's own structure bytes.
const Retention = struct { live: usize, reach_cur: usize, pinned: usize, ledger_records: usize, ledger_bytes: usize, exact: bool };

fn retention(gpa: Allocator, engine: *const Engine) !Retention {
    var roots: std.ArrayList(Root) = .empty;
    defer roots.deinit(gpa);
    var it = engine.branches.valueIterator();
    while (it.next()) |b| try roots.append(gpa, b.root);
    const cur = try engine.index.census(roots.items);
    const live = engine.index.stats.liveBytes();
    var r: Retention = .{ .live = live, .reach_cur = cur.liveBytes(), .pinned = live - cur.liveBytes(), .ledger_records = 0, .ledger_bytes = 0, .exact = true };
    if (comptime has_ledger) {
        const st = engine.ledgerStats();
        r.ledger_records = st.records;
        r.ledger_bytes = st.bytes;
        const extras = try engine.ledgerExtras();
        defer gpa.free(extras);
        const p = try engine.index.pinnedEntriesExp(roots.items, extras);
        r.exact = p.bytes == r.pinned; // the ledger pins entries and nothing else
    } else if (comptime has_origin) {
        const all = try engine.census();
        r.exact = all.liveBytes() == live;
    } else {
        r.exact = cur.liveBytes() == live;
    }
    return r;
}

// --- correctness: model-based, with allocation failures --------------------------------------

const Map = std.AutoHashMapUnmanaged(u32, u32);
const KindMap = std.AutoHashMapUnmanaged(u32, Index.DiffKind);
const n_slots = 12;
const slot_names = [n_slots][]const u8{ "main", "b1", "b2", "b3", "b4", "b5", "b6", "b7", "b8", "b9", "b10", "b11" };

fn tKey(buf: []u8, id: u32) []const u8 {
    return std.fmt.bufPrint(buf, "s{d}", .{id}) catch unreachable;
}
fn tVal(buf: []u8, ver: u32) []const u8 {
    if (ver == 0) return buf[0..0];
    return std.fmt.bufPrint(buf, "v{d}-{s}", .{ ver, "abcdefghij"[0 .. ver % 10] }) catch unreachable;
}
fn valuesEqual(a: u32, b: u32) bool {
    var ba: [32]u8 = undefined;
    var bb: [32]u8 = undefined;
    return std.mem.eql(u8, tVal(&ba, a), tVal(&bb, b));
}

const ModelSlot = struct {
    live: bool = false,
    cur: Map = .empty,
    /// fork-time map (derivatives only)
    origin: ?Map = null,
    origin_digest: u64 = 0,
};

const Coverage = struct {
    checks: u64 = 0,
    diffs_checked: u64 = 0,
    limit_checks: u64 = 0,
    changes_seen: [3]u64 = .{ 0, 0, 0 },
    empty_diffs: u64 = 0,
    engine_calls: u64 = 0,
    armed_calls: u64 = 0,
    injected_failures: u64 = 0,
    failure_checks: u64 = 0,
    max_records: u64 = 0,
};

/// State that must not change when an engine call fails.
const Snapshot = struct {
    live_bytes: usize,
    live_allocs: usize,
    root_refs: usize,
    branches: usize,
    records: usize,
    digest: u64,
};

const Fuzz = struct {
    gpa: Allocator,
    fa: *FailAlloc,
    engine: Engine,
    m: [n_slots]ModelSlot = @splat(.{}),
    pool: u32,
    rng: Rng,
    cov: *Coverage,
    /// probability (percent) that an engine call is armed with a failure 0-3 allocations ahead
    fail_pct: usize = 0,

    fn init(gpa: Allocator, fa: *FailAlloc, hash: Index.HashFn, pool: u32, seed: u64, cov: *Coverage) !Fuzz {
        var f: Fuzz = .{ .gpa = gpa, .fa = fa, .engine = try Engine.initWithOptions(fa.allocator(), .{ .hash_fn = hash }), .pool = pool, .rng = .{ .s = seed | 1 }, .cov = cov };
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

    fn snapshot(f: *Fuzz) Snapshot {
        var w = std.hash.Wyhash.init(1);
        var it = f.engine.branches.iterator();
        var acc: u64 = 0;
        while (it.next()) |e| {
            var h = std.hash.Wyhash.init(2);
            h.update(e.key_ptr.*);
            var d = Index.physicalDigest(e.value_ptr.root);
            if (comptime has_origin) {
                if (e.value_ptr.origin) |o| d ^= Index.physicalDigest(o) *% 31;
            }
            h.update(std.mem.asBytes(&d));
            acc +%= h.final(); // order-independent over branches
        }
        w.update(std.mem.asBytes(&acc));
        const st = f.engine.index.stats;
        return .{
            .live_bytes = st.liveBytes(),
            .live_allocs = st.liveAllocs(),
            .root_refs = st.liveRootRefs(),
            .branches = f.engine.branchCount(),
            .records = if (comptime has_ledger) f.engine.ledgerStats().records else 0,
            .digest = w.final(),
        };
    }

    /// Runs one engine call with an optional injected failure. Returns true on success (the caller
    /// then updates the model) and false if the injected failure surfaced (state verified unchanged).
    fn call(f: *Fuzz, comptime func: anytype, args: anytype) !bool {
        f.cov.engine_calls += 1;
        // armed by the caller (sweep) or here (random injection)
        const external = f.fa.fail_at != null;
        var armed = external;
        if (!external and f.fail_pct > 0 and f.rng.below(100) < f.fail_pct) {
            armed = true;
            f.fa.fail_at = f.fa.count + f.rng.below(4);
            f.fa.sticky = f.rng.below(2) == 0;
            f.cov.armed_calls += 1;
        }
        const before_failures = f.fa.failures;
        const snap = if (armed) f.snapshot() else undefined;
        const result = @call(.auto, func, args);
        if (!external) f.fa.fail_at = null;
        const injected = f.fa.failures != before_failures;
        if (result) |_| {
            if (injected) return error.FailureSwallowed;
            return true;
        } else |err| {
            if (err != error.OutOfMemory or !injected) return err;
            f.cov.injected_failures += 1;
            const after = f.snapshot();
            if (!std.meta.eql(snap, after)) {
                std.debug.print("state changed by a failed call: {any} -> {any}\n", .{ snap, after });
                return error.FailedCallChangedState;
            }
            const saved = f.fa.fail_at;
            f.fa.fail_at = null; // the verification itself allocates
            try f.check();
            f.fa.fail_at = saved;
            f.cov.failure_checks += 1;
            return false;
        }
    }

    fn set(f: *Fuzz, slot: usize, id: u32, ver: u32) !bool {
        var kb: [32]u8 = undefined;
        var vb: [32]u8 = undefined;
        if (!try f.call(Engine.set, .{ &f.engine, slot_names[slot], tKey(&kb, id), tVal(&vb, ver) })) return false;
        try f.m[slot].cur.put(f.gpa, id, ver);
        return true;
    }

    fn del(f: *Fuzz, slot: usize, id: u32) !bool {
        var kb: [32]u8 = undefined;
        const key = tKey(&kb, id);
        const expect_existed = f.m[slot].cur.contains(id);
        f.cov.engine_calls += 0;
        // call() wraps; capture the bool result separately
        const Del = struct {
            fn run(e: *Engine, name: []const u8, k: []const u8, out: *bool) Engine.Error!void {
                out.* = try e.del(name, k);
            }
        };
        var existed = false;
        if (!try f.call(Del.run, .{ &f.engine, slot_names[slot], key, &existed })) return false;
        if (existed != expect_existed) return error.DelResultMismatch;
        _ = f.m[slot].cur.remove(id);
        return true;
    }

    fn branch(f: *Fuzz, src: usize, dst: usize) !bool {
        if (!try f.call(Engine.createBranch, .{ &f.engine, slot_names[dst], slot_names[src] })) return false;
        f.m[dst] = .{ .live = true, .cur = try f.m[src].cur.clone(f.gpa), .origin = try f.m[src].cur.clone(f.gpa) };
        if (comptime has_origin) {
            const r = try f.engine.diffRoots(slot_names[dst]);
            f.m[dst].origin_digest = Index.physicalDigest(r.origin);
        }
        return true;
    }

    fn delBranch(f: *Fuzz, slot: usize) !void {
        try f.engine.deleteBranch(slot_names[slot]); // allocates nothing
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

    /// One random operation (all random choices are drawn before any engine call).
    fn step(f: *Fuzz) !void {
        const r = f.rng.below(100);
        const slot = f.randomLive(true) orelse return;
        const id: u32 = @intCast(f.rng.below(f.pool));
        const ver: u32 = @intCast(f.rng.below(5));
        const fresh: u32 = f.pool + @as(u32, @intCast(f.rng.below(f.pool)));
        const dst = f.randomDead();
        const victim = f.randomLive(false);
        if (r < 34) {
            _ = try f.set(slot, id, ver);
        } else if (r < 52) {
            _ = try f.del(slot, id);
        } else if (r < 60) {
            if (f.originVer(slot, id)) |v| _ = try f.set(slot, id, v) else _ = try f.del(slot, id);
        } else if (r < 65) {
            if (f.m[slot].cur.get(id)) |v| _ = try f.set(slot, id, v);
        } else if (r < 69) {
            if (try f.set(slot, fresh, 1)) _ = try f.del(slot, fresh);
        } else if (r < 73) {
            if (f.originVer(slot, id)) |v| {
                if (try f.del(slot, id)) _ = try f.set(slot, id, v);
            }
        } else if (r < 78) {
            // repeated SETs of one key, ending at a random version
            for (0..4) |i| {
                if (!try f.set(slot, id, @intCast((ver + i) % 5))) break;
            }
        } else if (r < 89) {
            if (dst) |d| _ = try f.branch(slot, d);
        } else {
            if (victim) |v| try f.delBranch(v);
        }
    }

    const Collect = struct {
        gpa: Allocator,
        got: KindMap = .empty,
        dup: bool = false,
        oom: bool = false,
        fn emit(c: *Collect, kind: Index.DiffKind, key: []const u8) void {
            const id: u32 = std.fmt.parseInt(u32, key[1..], 10) catch unreachable;
            const gop = c.got.getOrPut(c.gpa, id) catch {
                c.oom = true;
                return;
            };
            if (gop.found_existing) c.dup = true;
            gop.value_ptr.* = kind;
        }
        fn emitStop(c: *Collect, kind: Index.DiffKind, key: []const u8) Index.DiffStop!void {
            emit(c, kind, key);
        }
    };

    fn expected(f: *Fuzz, slot: usize, out: *KindMap) !void {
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

    fn sameSet(a: *const KindMap, b: *const KindMap) bool {
        if (a.count() != b.count()) return false;
        var it = a.iterator();
        while (it.next()) |e| {
            const k = b.get(e.key_ptr.*) orelse return false;
            if (k != e.value_ptr.*) return false;
        }
        return true;
    }

    /// Full verification of every live branch against the model (never armed).
    fn check(f: *Fuzz) !void {
        f.cov.checks += 1;
        try f.engine.checkIndex();
        if (comptime has_ledger) try f.engine.ledgerCheck();
        const ret = try retention(f.gpa, &f.engine);
        if (!ret.exact) return error.RetentionNotExact;
        var kb: [32]u8 = undefined;
        var vb: [32]u8 = undefined;
        var total_expected: usize = 0;
        for (&f.m, 0..) |*s, slot| {
            if (!s.live) continue;
            const name = slot_names[slot];
            for (0..2 * f.pool) |i| {
                const id: u32 = @intCast(i);
                const got = try f.engine.get(name, tKey(&kb, id));
                if (s.cur.get(id)) |v| {
                    if (got == null or !std.mem.eql(u8, got.?, tVal(&vb, v))) return error.GetMismatch;
                } else if (got != null) return error.GetMismatch;
            }
            try f.engine.index.checkStructure(f.engine.branches.get(name).?.root);
            var probe: Collect = .{ .gpa = f.gpa };
            defer probe.got.deinit(f.gpa);
            if (slot == 0) {
                if (f.engine.diff(name, 10, &probe, Collect.emit)) |_| return error.MainIsDerivative else |e| if (e != error.NotDerivative) return e;
                continue;
            }
            var exp: KindMap = .empty;
            defer exp.deinit(f.gpa);
            try f.expected(slot, &exp);
            total_expected += exp.count();
            if (exp.count() == 0) f.cov.empty_diffs += 1;
            var it = exp.valueIterator();
            while (it.next()) |k| f.cov.changes_seen[@backingInt(k.*)] += 1;
            // unlimited DIFF through the engine entry point
            {
                var col: Collect = .{ .gpa = f.gpa };
                defer col.got.deinit(f.gpa);
                const before = f.engine.index.stats.allocs;
                const more = try f.engine.diff(name, std.math.maxInt(usize), &col, Collect.emit);
                if (f.engine.index.stats.allocs != before) return error.DiffAllocated;
                if (more or col.oom) return error.DiffMore;
                if (col.dup) return error.DuplicateChange;
                if (!sameSet(&col.got, &exp)) {
                    std.debug.print("mismatch on {s}: expected {d} got {d}\n", .{ name, exp.count(), col.got.count() });
                    return error.DiffMismatch;
                }
                f.cov.diffs_checked += 1;
            }
            if (comptime has_origin) {
                const r = try f.engine.diffRoots(name);
                try f.engine.index.checkStructure(r.origin);
                if (Index.physicalDigest(r.origin) != s.origin_digest) return error.OriginChanged;
                var col: Collect = .{ .gpa = f.gpa };
                defer col.got.deinit(f.gpa);
                var counts: Index.DiffCounts = .{};
                f.engine.index.diffExp(r.origin, r.current, .b2, false, &counts, &col, Collect.emitStop) catch unreachable;
                if (!sameSet(&col.got, &exp)) return error.DiffMismatchB2;
            }
            if (comptime has_ledger) {
                var col: Collect = .{ .gpa = f.gpa };
                defer col.got.deinit(f.gpa);
                _ = try f.engine.diffByGet(name, std.math.maxInt(usize), &col, Collect.emit);
                if (!sameSet(&col.got, &exp)) return error.DiffByGetMismatch;
            }
            // LIMIT
            const total = exp.count();
            const lim = f.rng.below(total + 3);
            var col: Collect = .{ .gpa = f.gpa };
            defer col.got.deinit(f.gpa);
            const more = try f.engine.diff(name, lim, &col, Collect.emit);
            if (col.got.count() != @min(lim, total)) return error.LimitCount;
            if (more != (total > lim)) return error.LimitMore;
            var it3 = col.got.iterator();
            while (it3.next()) |e| {
                const k = exp.get(e.key_ptr.*) orelse return error.LimitWrongChange;
                if (k != e.value_ptr.*) return error.LimitWrongKind;
            }
            f.cov.limit_checks += 1;
        }
        if (comptime has_ledger) {
            // the ledgers hold exactly the net changes: one record per changed key per branch
            const recs = f.engine.ledgerStats().records;
            if (recs != total_expected) return error.LedgerRecordCount;
            f.cov.max_records = @max(f.cov.max_records, recs);
        }
    }

    fn expectCounts(f: *Fuzz, slot: usize, added: usize, updated: usize, removed: usize) !void {
        try f.check();
        var exp: KindMap = .empty;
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

    fn records(f: *Fuzz) usize {
        return if (comptime has_ledger) f.engine.ledgerStats().records else 0;
    }

    fn mustSet(f: *Fuzz, slot: usize, id: u32, ver: u32) !void {
        if (!try f.set(slot, id, ver)) return error.UnexpectedFailure;
    }
    fn mustDel(f: *Fuzz, slot: usize, id: u32) !void {
        if (!try f.del(slot, id)) return error.UnexpectedFailure;
    }
    fn mustBranch(f: *Fuzz, src: usize, dst: usize) !void {
        if (!try f.branch(src, dst)) return error.UnexpectedFailure;
    }
};

fn directed(gpa: Allocator, out: Out, cov: *Coverage) !void {
    for (hash_cfgs) |hc| {
        for ([_]u32{ 3, 64, 1000 }) |pool| {
            var fa: FailAlloc = .{ .backing = gpa };
            var f = try Fuzz.init(gpa, &fa, hc.f, pool, 7, cov);
            defer f.deinit();
            for (0..pool) |i| try f.mustSet(0, @intCast(i), @intCast(i % 4 + 1));
            const d = 1;
            try f.mustBranch(0, d);
            try f.expectCounts(d, 0, 0, 0);
            // ADDED, UPDATED, REMOVED
            try f.mustSet(d, pool + 1, 1);
            try f.expectCounts(d, 1, 0, 0);
            try f.mustSet(d, 0, 9);
            try f.expectCounts(d, 1, 1, 0);
            try f.mustDel(d, 1);
            try f.expectCounts(d, 1, 1, 1);
            // repeated SETs of one key keep one record
            for (0..10) |v| try f.mustSet(d, 0, @intCast(10 + v));
            try f.expectCounts(d, 1, 1, 1);
            if (has_ledger and f.records() != 3) return error.RepeatedSetRecords;
            // UPDATED key deleted -> REMOVED; REMOVED key set to a new value -> UPDATED
            try f.mustDel(d, 0);
            try f.expectCounts(d, 1, 0, 2);
            try f.mustSet(d, 1, 9);
            try f.expectCounts(d, 1, 1, 1);
            try f.delBranch(d);
            // SET back to original
            try f.mustBranch(0, d);
            try f.mustSet(d, 2, 8);
            try f.mustSet(d, 2, f.m[0].cur.get(2).?);
            try f.expectCounts(d, 0, 0, 0);
            // insert then delete
            try f.mustSet(d, pool + 5, 3);
            try f.mustDel(d, pool + 5);
            try f.expectCounts(d, 0, 0, 0);
            // delete then reinsert the original value
            try f.mustDel(d, 0);
            try f.mustSet(d, 0, f.m[0].cur.get(0).?);
            try f.expectCounts(d, 0, 0, 0);
            // same-value rewrite of every key
            for (0..pool) |i| try f.mustSet(d, @intCast(i), f.m[0].cur.get(@intCast(i)).?);
            try f.expectCounts(d, 0, 0, 0);
            if (has_ledger and f.records() != 0) return error.CancelledRecordsKept;
            try f.delBranch(d);
            // empty current
            try f.mustBranch(0, d);
            for (0..pool) |i| try f.mustDel(d, @intCast(i));
            try f.expectCounts(d, 0, 0, pool);
            try f.delBranch(d);
            // large divergence
            try f.mustBranch(0, d);
            for (0..pool) |i| try f.mustSet(d, @intCast(i), 7);
            for (0..pool / 2) |i| try f.mustDel(d, @intCast(2 * i));
            for (0..pool) |i| try f.mustSet(d, pool + @as(u32, @intCast(i)), 2);
            try f.check();
            try f.delBranch(d);
            // the parent's writes after the fork do not change the child's baseline
            try f.mustBranch(0, 2);
            try f.mustSet(2, 0, 5); // child changes key 0
            try f.mustSet(0, 0, 6); // parent changes key 0 too
            try f.mustSet(0, 1, 6);
            try f.mustSet(2, 0, f.m[2].origin.?.get(0).?); // child reverts to ITS baseline
            try f.expectCounts(2, 0, 0, 0);
            try f.mustBranch(0, 3);
            try f.mustSet(2, pool + 9, 1);
            try f.mustSet(3, 2, 5);
            try f.expectCounts(2, 1, 0, 0);
            // nested branches have independent baselines; deleting the parent keeps them
            try f.mustBranch(3, 4);
            try f.mustSet(4, 2, 6); // b3 had set key 2 to 5 before b4 forked
            try f.expectCounts(4, 0, 1, 0);
            try f.mustSet(4, 2, 5); // back to b4's own baseline (5), not main's
            try f.expectCounts(4, 0, 0, 0);
            try f.mustSet(4, 2, 6);
            try f.delBranch(3);
            try f.expectCounts(4, 0, 1, 0);
            try f.check();
        }
        {
            var fa: FailAlloc = .{ .backing = gpa };
            var f = try Fuzz.init(gpa, &fa, hc.f, 100, 9, cov);
            defer f.deinit();
            try f.mustBranch(0, 1); // empty origin
            for (0..100) |i| try f.mustSet(1, @intCast(i), 1);
            try f.expectCounts(1, 100, 0, 0);
            try f.mustBranch(0, 2);
            try f.expectCounts(2, 0, 0, 0);
        }
        try out.print("R selftest_directed eng={s} hash={s} ok=1\n", .{ eng_kind, hc.name });
    }
}

fn printCov(out: Out, part: []const u8, seeds: usize, ops: usize, c: *const Coverage) !void {
    try out.print("R selftest_cov eng={s} part={s} seeds={d} ops={d} checks={d} diffs_checked={d} limit_checks={d} added={d} updated={d} removed={d} empty_diffs={d} engine_calls={d} armed_calls={d} injected_failures={d} failure_checks={d} max_records={d}\n", .{
        eng_kind,          part,              seeds,         ops,            c.checks,      c.diffs_checked,     c.limit_checks,   c.changes_seen[0],
        c.changes_seen[1], c.changes_seen[2], c.empty_diffs, c.engine_calls, c.armed_calls, c.injected_failures, c.failure_checks, c.max_records,
    });
}

fn selftest(gpa: Allocator, out: Out, seeds: usize, ops: usize, check_every: usize, fail_pct: usize) !void {
    var cov: Coverage = .{};
    try directed(gpa, out, &cov);
    try printCov(out, "directed", 0, 0, &cov);
    var cov_f: Coverage = .{};
    for (0..seeds) |seed| {
        const hc = hash_cfgs[seed % hash_cfgs.len];
        const pools = [_]u32{ 8, 64, 512, 2000 };
        const pool = pools[(seed / hash_cfgs.len) % pools.len];
        var fa: FailAlloc = .{ .backing = gpa };
        var f = try Fuzz.init(gpa, &fa, hc.f, pool, 0x9E3779B97F4A7C15 *% (seed + 1), &cov_f);
        defer f.deinit();
        f.fail_pct = fail_pct;
        for (0..ops) |i| {
            f.step() catch |e| {
                std.debug.print("seed {d} step {d} (hash {s}, pool {d}): {s}\n", .{ seed, i, hc.name, pool, @errorName(e) });
                return e;
            };
            if ((i + 1) % check_every == 0) f.check() catch |e| {
                std.debug.print("seed {d} check after step {d} (hash {s}, pool {d}): {s}\n", .{ seed, i, hc.name, pool, @errorName(e) });
                return e;
            };
        }
        try f.check();
    }
    try printCov(out, "fuzz", seeds, ops, &cov_f);
}

/// Allocation-failure sweep: one fixed script per seed, replayed once per allocation index i with
/// the i-th allocation (from the start of the script) failing, once or sticky for that call.
fn sweep(gpa: Allocator, out: Out, seeds: usize, ops: usize) !void {
    var runs: u64 = 0;
    var injected: u64 = 0;
    var script_allocs: u64 = 0;
    var script_records: u64 = 0;
    var idx_allocs: u64 = 0;
    var led_allocs: u64 = 0;
    var cov: Coverage = .{};
    for (0..seeds) |seed| {
        const hc = hash_cfgs[seed % hash_cfgs.len];
        for ([_]bool{ false, true }) |sticky| {
            var i: u64 = 0;
            while (true) : (i += 1) {
                var fa: FailAlloc = .{ .backing = gpa };
                var f = try Fuzz.init(gpa, &fa, hc.f, 24, 0xABCDEF + seed, &cov);
                defer f.deinit();
                for (0..24) |k| try f.mustSet(0, @intCast(k), @intCast(k % 4 + 1));
                try f.mustBranch(0, 1);
                try f.mustBranch(1, 2);
                // arm at absolute index start + i; every call checks itself (`call`)
                const start = fa.count;
                const idx_start = f.engine.index.stats.allocs;
                const led_start: usize = if (comptime has_ledger) f.engine.ledgerStats().allocs else 0;
                fa.fail_at = start + i;
                fa.sticky = sticky;
                const failures0 = fa.failures;
                var hit = false;
                for (0..ops) |_| {
                    const before = fa.failures;
                    f.step() catch |e| {
                        std.debug.print("sweep seed {d} i {d} sticky {}: {s}\n", .{ seed, i, sticky, @errorName(e) });
                        return e;
                    };
                    if (fa.failures != before) {
                        hit = true;
                        fa.fail_at = null; // one failing call per run
                    }
                    // a still-armed allocator must not leak into checks
                    if (!hit) fa.fail_at = start + i;
                }
                fa.fail_at = null;
                const script_count = fa.count - start; // engine allocations of the script (no checks ran)
                if (!hit) {
                    const led_now: usize = if (comptime has_ledger) f.engine.ledgerStats().allocs else 0;
                    idx_allocs += f.engine.index.stats.allocs - idx_start;
                    led_allocs += led_now - led_start;
                }
                try f.check();
                runs += 1;
                if (fa.failures != failures0) injected += 1;
                if (!hit) {
                    // i is past the script's last allocation
                    script_allocs += script_count;
                    if (comptime has_ledger) script_records += f.engine.ledgerStats().records;
                    break;
                }
            }
        }
    }
    try out.print("R sweep eng={s} seeds={d} ops={d} runs={d} runs_with_failure={d} failure_checks={d} script_allocs_total={d} index_allocs={d} ledger_allocs={d} final_records_total={d}\n", .{ eng_kind, seeds, ops, runs, injected, cov.failure_checks, script_allocs, idx_allocs, led_allocs, script_records });
}

// --- DIFF timing ----------------------------------------------------------------------------

const Scen = enum { untouched, upd01, upd1, upd10, upd100, del100, mix1, upd1par, noop1, setback1, insdel1, delre1, churn1 };
const Track = std.AutoHashMapUnmanaged(u64, ?u64);
const Variant = enum { b0, b2, lg, lgg };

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
};

/// Applies the scenario to `exp` (and `p` for upd1par); returns the number of engine writes.
fn applyScen(c: *DiffCtx, s: Scen, track: *Track, offset: usize) !usize {
    const n = c.n;
    const frac: usize = switch (s) {
        .noop1, .setback1, .insdel1, .delre1, .upd1, .mix1, .upd1par, .churn1 => n / 100,
        .upd01 => n / 1000,
        .upd10 => n / 10,
        .upd100, .del100 => n,
        .untouched => 0,
    };
    var writes: usize = 0;
    var ver: u64 = 1 << 40;
    for (0..frac) |i| {
        const id: u64 = c.perm[(offset + i) % n];
        switch (s) {
            .untouched => {},
            .noop1 => {
                try setVer(c.engine, "exp", id, id);
                writes += 1;
                try track.put(c.gpa, id, id);
            },
            .setback1 => {
                try setVer(c.engine, "exp", id, ver);
                try setVer(c.engine, "exp", id, id);
                writes += 2;
                try track.put(c.gpa, id, id);
            },
            .churn1 => {
                for (0..5) |j| try setVer(c.engine, "exp", id, ver + j);
                try setVer(c.engine, "exp", id, id);
                writes += 6;
                try track.put(c.gpa, id, id);
            },
            .insdel1 => {
                try setVer(c.engine, "exp", n + id, 1);
                _ = try delId(c.engine, "exp", n + id);
                writes += 2;
                try track.put(c.gpa, n + id, null);
            },
            .delre1 => {
                _ = try delId(c.engine, "exp", id);
                try setVer(c.engine, "exp", id, id);
                writes += 2;
                try track.put(c.gpa, id, id);
            },
            .upd01, .upd1, .upd10, .upd100, .upd1par => {
                try setVer(c.engine, "exp", id, ver);
                writes += 1;
                try track.put(c.gpa, id, ver);
            },
            .mix1 => {
                switch (i % 3) {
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
                }
                writes += 1;
            },
            .del100 => {
                _ = try delId(c.engine, "exp", id);
                writes += 1;
                try track.put(c.gpa, id, null);
            },
        }
        ver += 8;
    }
    if (s == .upd1par) {
        for (0..frac) |i| try setVer(c.engine, "p", c.perm[(offset + n / 2 + i) % n], ver + i);
    }
    return writes;
}

fn expectedCounts(n: usize, track: *const Track) [3]u64 {
    var r = [3]u64{ 0, 0, 0 };
    var it = track.iterator();
    while (it.next()) |e| {
        const id = e.key_ptr.*;
        const orig: ?u64 = if (id < n) id else null;
        const cur = e.value_ptr.*;
        if (orig == null and cur != null) r[0] += 1 else if (orig != null and cur == null) r[2] += 1 else if (orig != null and cur != null and orig.? != cur.?) r[1] += 1;
    }
    return r;
}

const Sink = struct {
    k: [3]u64 = .{ 0, 0, 0 },
    chk: u64 = 0,
    fn emit(s: *Sink, kind: Index.DiffKind, key: []const u8) void {
        s.k[@backingInt(kind)] += 1;
        s.chk +%= key[key.len - 1];
    }
    fn emitStop(s: *Sink, kind: Index.DiffKind, key: []const u8) Index.DiffStop!void {
        emit(s, kind, key);
    }
};

/// One DIFF of `exp` with variant `v`; returns `more`.
fn runDiff(c: *DiffCtx, v: Variant, limit: usize, sink: *Sink) !bool {
    switch (v) {
        .b0, .b2 => {
            if (comptime has_origin) {
                if (limit != std.math.maxInt(usize)) {
                    const S = struct {
                        fn emit(s: *Sink, kind: Index.DiffKind, key: []const u8) void {
                            Sink.emit(s, kind, key);
                        }
                    };
                    return c.engine.diff("exp", limit, sink, S.emit);
                }
                const r = try c.engine.diffRoots("exp");
                var counts: Index.DiffCounts = .{};
                if (v == .b0) {
                    c.engine.index.diffExp(r.origin, r.current, .b0, false, &counts, sink, Sink.emitStop) catch unreachable;
                } else {
                    c.engine.index.diffExp(r.origin, r.current, .b2, false, &counts, sink, Sink.emitStop) catch unreachable;
                }
                return false;
            }
            unreachable;
        },
        .lg => {
            if (comptime has_ledger) return c.engine.diff("exp", limit, sink, Sink.emit);
            unreachable;
        },
        .lgg => {
            if (comptime has_ledger) return c.engine.diffByGet("exp", limit, sink, Sink.emit);
            unreachable;
        },
    }
}

fn timeDiff(c: *DiffCtx, v: Variant, limit: usize, cold: bool) !u64 {
    var sink: Sink = .{};
    if (cold) {
        c.evict.run();
        const t0 = now(c.io);
        _ = try runDiff(c, v, limit, &sink);
        const t1 = now(c.io);
        std.mem.doNotOptimizeAway(sink.chk);
        return nsBetween(t0, t1);
    }
    _ = try runDiff(c, v, limit, &sink);
    var iters: u64 = 0;
    const t0 = now(c.io);
    var t1 = t0;
    while (true) {
        sink = .{};
        _ = try runDiff(c, v, limit, &sink);
        iters += 1;
        t1 = now(c.io);
        if (nsBetween(t0, t1) >= 5_000_000) break;
    }
    std.mem.doNotOptimizeAway(sink.chk);
    return nsBetween(t0, t1) / iters;
}

fn runDiffScen(c: *DiffCtx, s: Scen, offset: usize, variants: []const Variant) !void {
    try c.engine.createBranch("p", main_branch);
    try c.engine.createBranch("exp", "p");
    var track: Track = .empty;
    defer track.deinit(c.gpa);
    const ta = now(c.io);
    const writes = try applyScen(c, s, &track, offset);
    const tb = now(c.io);
    const exp = expectedCounts(c.n, &track);

    // exact verification (untimed): counts for every variant, and the change set
    for (variants) |v| {
        var sink: Sink = .{};
        const a0 = c.counting.allocs;
        _ = try runDiff(c, v, std.math.maxInt(usize), &sink);
        if (c.counting.allocs != a0) return error.DiffAllocated;
        if (sink.k[0] != exp[0] or sink.k[1] != exp[1] or sink.k[2] != exp[2]) {
            std.debug.print("{s} {s}: got {d}/{d}/{d} expected {d}/{d}/{d}\n", .{ @tagName(s), @tagName(v), sink.k[0], sink.k[1], sink.k[2], exp[0], exp[1], exp[2] });
            return error.DiffCountMismatch;
        }
    }
    const rt = try retention(c.gpa, c.engine);
    var rec: usize = 0;
    if (comptime has_ledger) rec = c.engine.ledgerStats().records;

    for ([_]bool{ true, false }) |cold| {
        const per = try c.gpa.alloc([]u64, variants.len);
        defer c.gpa.free(per);
        for (per) |*p| p.* = try c.gpa.alloc(u64, c.reps);
        defer for (per) |p| c.gpa.free(p);
        for (0..c.reps) |rep| {
            for (0..variants.len) |j| {
                const vi = (j + rep) % variants.len;
                per[vi][rep] = try timeDiff(c, variants[vi], std.math.maxInt(usize), cold);
            }
        }
        for (variants, 0..) |v, vi| {
            const xs = per[vi];
            std.mem.sort(u64, xs, {}, std.sort.asc(u64));
            try c.out.print("R difftime eng={s} scen={s} n={d} variant={s} cold={d} reps={d} changes={d} records={d} ns_med={d} ns_min={d} ns_max={d} writes={d} apply_ns_per_write={d:.1} pinned={d} ledger_bytes={d}\n", .{
                eng_kind,                                                                              @tagName(s), c.n,             @tagName(v), @intFromBool(cold), c.reps, exp[0] + exp[1] + exp[2], rec, xs[xs.len / 2], xs[0], xs[xs.len - 1], writes,
                @as(f64, @floatFromInt(nsBetween(ta, tb))) / @as(f64, @floatFromInt(@max(writes, 1))), rt.pinned,   rt.ledger_bytes,
            });
        }
    }
    if (s == .upd10 or s == .upd100) {
        for ([_]usize{ 100, 10_000 }) |lim| {
            const ns = try c.gpa.alloc(u64, c.reps);
            defer c.gpa.free(ns);
            var sink: Sink = .{};
            const more = try runDiff(c, variants[0], lim, &sink);
            for (0..c.reps) |rep| ns[rep] = try timeDiff(c, variants[0], lim, true);
            try c.out.print("R difflimit eng={s} scen={s} n={d} limit={d} reported={d} more={d} ns_med={d}\n", .{ eng_kind, @tagName(s), c.n, lim, sink.k[0] + sink.k[1] + sink.k[2], @intFromBool(more), median(ns) });
        }
    }
    try c.engine.deleteBranch("exp");
    try c.engine.deleteBranch("p");
}

fn diffMode(io: Io, gpa: Allocator, out: Out, args: []const [:0]const u8) !void {
    if (!has_diff) return error.NeedsDiffEngine;
    const sizes = try parseList(gpa, flag(args, "--n") orelse "100k,1m");
    const reps = try flagNum(args, "--reps", 7);
    const scen_s = flag(args, "--scen") orelse "all";
    const variants: []const Variant = if (has_origin) &.{ .b0, .b2 } else &.{ .lg, .lgg };
    var evict: Evictor = .{ .buf = try gpa.alloc(u8, 256 << 20) };
    @memset(evict.buf, 1);
    for (sizes) |n| {
        var counting: Counting = .{ .backing = gpa };
        var engine = try Engine.init(counting.allocator());
        defer engine.deinit();
        try populate(&engine, n);
        const perm = try permutation(gpa, n, 0xD1FF + n);
        defer gpa.free(perm);
        var c: DiffCtx = .{ .gpa = gpa, .io = io, .out = out, .engine = &engine, .counting = &counting, .evict = &evict, .n = n, .perm = perm, .reps = reps };
        var offset: usize = 0;
        for (std.enums.values(Scen)) |s| {
            if (!std.mem.eql(u8, scen_s, "all") and !has(scen_s, @tagName(s))) continue;
            try runDiffScen(&c, s, offset, variants);
            offset += n / 7;
        }
    }
}

// --- memory -------------------------------------------------------------------------------

const MemCtx = struct {
    gpa: Allocator,
    io: Io,
    out: Out,
    engine: *Engine,
    scen: []const u8,
    n: usize,
    perm: []const u32,
};

fn memRecord(m: *MemCtx, step: []const u8, del_ns: u64) !void {
    const r = try retention(m.gpa, m.engine);
    const st = m.engine.index.stats;
    try m.out.print("R mem eng={s} scen={s} step={s} branches={d} live_idx={d} reach_cur={d} pinned={d} ledger_records={d} ledger_bytes={d} extra_total={d} alloc_total={d} freed_total={d} exact={d} del_ns={d}\n", .{
        eng_kind, m.scen, step, m.engine.branchCount(), r.live, r.reach_cur, r.pinned, r.ledger_records, r.ledger_bytes, r.pinned + r.ledger_bytes, st.alloc_bytes, st.freed_bytes, @intFromBool(r.exact), del_ns,
    });
}

/// `k` distinct keys from the permutation (window `lo..lo+k`), written with fresh values.
fn memWrite(m: *MemCtx, branch: []const u8, lo: usize, k: usize, ver0: u64) !void {
    for (0..k) |i| try setVer(m.engine, branch, m.perm[(lo + i) % m.n], ver0 + i);
}

fn timedDelete(m: *MemCtx, name: []const u8) !u64 {
    const t0 = now(m.io);
    try m.engine.deleteBranch(name);
    return nsBetween(t0, now(m.io));
}

fn memMode(io: Io, gpa: Allocator, out: Out, args: []const [:0]const u8) !void {
    const n = try flagNum(args, "--n", 1_000_000);
    const which = flag(args, "--scen") orelse "all";
    const perm = try permutation(gpa, n, 0x3E3);
    defer gpa.free(perm);
    const names = [_][]const u8{ "fork0", "child_k", "child_k_parent_same", "parent_only", "revert", "churn", "parent_deleted", "nested", "multi_same", "multi_staggered" };
    for (names) |name| {
        if (!std.mem.eql(u8, which, "all") and !has(which, name)) continue;
        const ks: []const usize = if (std.mem.eql(u8, name, "child_k") or std.mem.eql(u8, name, "child_k_parent_same")) &.{ 1_000, 10_000, 100_000, 1_000_000 } else &.{100_000};
        for (ks) |k| {
            if (k > n) continue;
            var engine = try Engine.init(gpa);
            defer engine.deinit();
            try populate(&engine, n);
            var lb: [64]u8 = undefined;
            var m: MemCtx = .{ .gpa = gpa, .io = io, .out = out, .engine = &engine, .scen = try std.fmt.bufPrint(&lb, "{s}_k{d}", .{ name, k }), .n = n, .perm = perm };
            try memRecord(&m, "base", 0);
            const V: u64 = 1 << 40;
            if (std.mem.eql(u8, name, "fork0")) {
                try engine.createBranch("d", main_branch);
                try memRecord(&m, "forked", 0);
                try memRecord(&m, "deleted", try timedDelete(&m, "d"));
            } else if (std.mem.eql(u8, name, "child_k")) {
                try engine.createBranch("d", main_branch);
                try memWrite(&m, "d", 0, k, V);
                try memRecord(&m, "child_wrote", 0);
                try memWrite(&m, "d", 0, k, 2 * V); // the same keys again: no new records
                try memRecord(&m, "child_rewrote_same", 0);
                try memRecord(&m, "child_deleted", try timedDelete(&m, "d"));
            } else if (std.mem.eql(u8, name, "child_k_parent_same")) {
                try engine.createBranch("d", main_branch);
                try memWrite(&m, "d", 0, k, V);
                try memWrite(&m, main_branch, 0, k, 3 * V); // the parent overwrites the same keys
                try memRecord(&m, "both_wrote_same_keys", 0);
                try memRecord(&m, "child_deleted", try timedDelete(&m, "d"));
            } else if (std.mem.eql(u8, name, "parent_only")) {
                try engine.createBranch("d", main_branch);
                try memWrite(&m, main_branch, 0, k, V);
                try memRecord(&m, "parent_wrote", 0);
                try memRecord(&m, "child_deleted", try timedDelete(&m, "d"));
            } else if (std.mem.eql(u8, name, "revert")) {
                try engine.createBranch("d", main_branch);
                try memWrite(&m, "d", 0, k, V);
                try memRecord(&m, "child_wrote", 0);
                for (0..k) |i| try setVer(&engine, "d", perm[i], perm[i]); // back to the baseline
                try memRecord(&m, "child_reverted", 0);
                try memWrite(&m, main_branch, 0, k, 3 * V);
                try memRecord(&m, "then_parent_wrote_same", 0);
                try memRecord(&m, "child_deleted", try timedDelete(&m, "d"));
            } else if (std.mem.eql(u8, name, "churn")) {
                try engine.createBranch("d", main_branch);
                for (0..k) |i| {
                    try setVer(&engine, "d", n + i, 1);
                    _ = try delId(&engine, "d", n + i);
                }
                try memRecord(&m, "insert_delete_churn", 0);
                try memRecord(&m, "child_deleted", try timedDelete(&m, "d"));
            } else if (std.mem.eql(u8, name, "parent_deleted")) {
                try engine.createBranch("p", main_branch);
                try memWrite(&m, "p", 0, k, V);
                try engine.createBranch("d", "p");
                try memWrite(&m, "d", k / 2, k, 2 * V); // half overlaps p's keys
                try memRecord(&m, "parent_and_child_wrote", 0);
                try memRecord(&m, "parent_deleted", try timedDelete(&m, "p"));
                try memRecord(&m, "child_deleted", try timedDelete(&m, "d"));
            } else if (std.mem.eql(u8, name, "nested")) {
                try engine.createBranch("a", main_branch);
                try memWrite(&m, "a", 0, 10_000, V);
                try engine.createBranch("b", "a");
                try memWrite(&m, "b", 5_000, 10_000, 2 * V);
                try engine.createBranch("c", "b");
                try memWrite(&m, "c", 10_000, 10_000, 3 * V);
                try memRecord(&m, "chain_a_b_c_wrote_10k_each", 0);
                try memRecord(&m, "deleted_b", try timedDelete(&m, "b"));
                try memRecord(&m, "deleted_a", try timedDelete(&m, "a"));
                try memRecord(&m, "deleted_c", try timedDelete(&m, "c"));
            } else if (std.mem.eql(u8, name, "multi_same")) {
                var nb: [16]u8 = undefined;
                for (0..10) |i| try engine.createBranch(try std.fmt.bufPrint(&nb, "d{d}", .{i}), main_branch);
                for (0..10) |i| try memWrite(&m, try std.fmt.bufPrint(&nb, "d{d}", .{i}), i * 10_000, 10_000, V);
                try memRecord(&m, "10_children_wrote_10k", 0);
                try memWrite(&m, main_branch, 0, 100_000, 3 * V);
                try memRecord(&m, "parent_wrote_100k", 0);
                var total_del: u64 = 0;
                for (0..10) |i| total_del += try timedDelete(&m, try std.fmt.bufPrint(&nb, "d{d}", .{i}));
                try memRecord(&m, "children_deleted", total_del);
            } else if (std.mem.eql(u8, name, "multi_staggered")) {
                var nb: [16]u8 = undefined;
                for (0..10) |i| {
                    try engine.createBranch(try std.fmt.bufPrint(&nb, "d{d}", .{i}), main_branch);
                    try memWrite(&m, main_branch, i * 100_000, 100_000, V + i * 1_000_000);
                }
                try memRecord(&m, "10_forks_parent_100k_between", 0);
                for (0..10) |i| try memWrite(&m, try std.fmt.bufPrint(&nb, "d{d}", .{i}), 0, 10_000, 5 * V);
                try memRecord(&m, "children_wrote_10k_same_keys", 0);
                var total_del: u64 = 0;
                for (0..10) |i| total_del += try timedDelete(&m, try std.fmt.bufPrint(&nb, "d{d}", .{i}));
                try memRecord(&m, "children_deleted", total_del);
                try memRecord(&m, "main_deleted", try timedDelete(&m, main_branch));
            }
        }
    }
}

// --- write path -----------------------------------------------------------------------------

const Arm = enum { base, fork, forkmain, drop, parentrw, childrw, snaps, fresh, repeat, revert, delre };
const WOp = enum { update, delete };

fn writeMode(io: Io, gpa: Allocator, out: Out, args: []const [:0]const u8) !void {
    const n = try flagNum(args, "--n", 1_000_000);
    const reps = try flagNum(args, "--reps", 1);
    const eng = flag(args, "--eng") orelse eng_kind;
    const lat = (try flagNum(args, "--lat", 0)) != 0;
    const op: WOp = if (std.mem.eql(u8, flag(args, "--op") orelse "update", "delete")) .delete else .update;
    const default_arms = if (op == .update) "base,fork,forkmain,drop,parentrw,childrw,snaps,fresh,repeat,revert" else "base,fork,forkmain,drop,parentrw,childrw,snaps,delre";
    const arms_s = flag(args, "--arms") orelse default_arms;
    const total: usize = if (op == .update) try flagNum(args, "--writes", 1_000_000) else try flagNum(args, "--writes", 300_000);
    const ck = try parseList(gpa, flag(args, "--ckpts") orelse "1k,10k,30k,100k,300k,1m");
    const batch: usize = 1000;
    const del_perm = try permutation(gpa, n, 0xDE1);
    defer gpa.free(del_perm);
    const rw_perm = try permutation(gpa, n, 0x5EED);
    defer gpa.free(rw_perm);
    const lat_buf = try gpa.alloc(u64, if (lat) total else 1);
    defer gpa.free(lat_buf);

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
            for (0..50_000) |_| {
                try setVer(&engine, main_branch, rng.below(n), ver);
                ver += 1;
            }
            var target: []const u8 = main_branch;
            switch (arm) {
                .base, .snaps => {},
                .fork, .drop, .fresh, .repeat, .revert, .delre => {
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
            var cur_key: u64 = 0;
            while (done < total and ci < ck.len) {
                if (arm == .drop and done == 10_000) try engine.deleteBranch(main_branch);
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
                    const tl = if (lat) now(io) else t0;
                    switch (arm) {
                        .fresh => try setVer(&engine, target, rw_perm[i % n], ver + i),
                        .repeat => try setVer(&engine, target, stream.below(1000), ver + i),
                        .revert => {
                            if (i % 2 == 0) {
                                cur_key = stream.below(n);
                                try setVer(&engine, target, cur_key, ver + i);
                            } else try setVer(&engine, target, cur_key, cur_key); // back to the baseline
                        },
                        .delre => {
                            const id = del_perm[i / 2];
                            if (i % 2 == 0) {
                                _ = try delId(&engine, target, id);
                            } else try setVer(&engine, target, id, id); // reinsert the original
                        },
                        else => if (op == .update) {
                            try setVer(&engine, target, stream.below(n), ver + i);
                        } else {
                            _ = try delId(&engine, target, del_perm[i]);
                        },
                    }
                    if (lat) lat_buf[i] = nsBetween(tl, now(io));
                }
                const t1 = now(io);
                const st1 = engine.index.stats;
                ver += batch;
                win_ns += nsBetween(t0, t1);
                d_allocs += st1.allocs - st0.allocs;
                d_bytes += st1.alloc_bytes - st0.alloc_bytes;
                d_inplace += (st1.in_place_updates - st0.in_place_updates) + (st1.in_place_inserts - st0.in_place_inserts) + (st1.in_place_deletes - st0.in_place_deletes);
                done += batch;
                if (done >= ck[ci]) {
                    const ops = done - win_lo;
                    var lat_s: [160]u8 = undefined;
                    var lat_txt: []const u8 = "";
                    if (lat) {
                        const w = lat_buf[win_lo..done];
                        std.mem.sort(u64, w, {}, std.sort.asc(u64));
                        lat_txt = try std.fmt.bufPrint(&lat_s, " p50={d} p90={d} p99={d} p999={d} max={d}", .{ pct(w, 0.5), pct(w, 0.9), pct(w, 0.99), pct(w, 0.999), w[w.len - 1] });
                    }
                    var lstat: usize = 0;
                    if (comptime has_ledger) lstat = engine.ledgerStats().bytes;
                    try out.print("R win eng={s} op={s} arm={s} rep={d} n={d} lo={d} hi={d} ns_op={d:.1} allocs_op={d:.3} bytes_op={d:.1} inplace_pct={d:.1} live={d} ledger_bytes={d}{s}\n", .{
                        eng,                                                            @tagName(op),                                                     @tagName(arm),                                                   rep,                                                                       n,                              win_lo, done,
                        @as(f64, @floatFromInt(win_ns)) / @as(f64, @floatFromInt(ops)), @as(f64, @floatFromInt(d_allocs)) / @as(f64, @floatFromInt(ops)), @as(f64, @floatFromInt(d_bytes)) / @as(f64, @floatFromInt(ops)), 100.0 * @as(f64, @floatFromInt(d_inplace)) / @as(f64, @floatFromInt(ops)), engine.index.stats.liveBytes(), lstat,  lat_txt,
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

// --- lifecycle ------------------------------------------------------------------------------

fn lifeMode(io: Io, gpa: Allocator, out: Out, args: []const [:0]const u8) !void {
    const n = try flagNum(args, "--n", 1_000_000);
    const reps = try flagNum(args, "--reps", 5);
    const eng = flag(args, "--eng") orelse eng_kind;
    try out.print("R life eng={s} what=branch_value_size bytes={d}\n", .{ eng, @sizeOf(BranchT) });
    var engine = try Engine.init(gpa);
    defer engine.deinit();
    try populate(&engine, n);
    const perm = try permutation(gpa, n, 0x11FE);
    defer gpa.free(perm);
    // fork + delete of an untouched branch
    {
        const ns = try gpa.alloc(u64, reps);
        defer gpa.free(ns);
        for (0..reps) |r| {
            const t0 = now(io);
            for (0..100_000) |_| {
                try engine.createBranch("tmp", main_branch);
                try engine.deleteBranch("tmp");
            }
            ns[r] = nsBetween(t0, now(io)) / 100_000;
        }
        try out.print("R life eng={s} what=fork_delete_pair ns={d}\n", .{ eng, median(ns) });
    }
    // deleting a branch that changed k keys (parent alive)
    for ([_]usize{ 1_000, 10_000, 100_000, 1_000_000 }) |k| {
        const ns = try gpa.alloc(u64, reps);
        defer gpa.free(ns);
        for (0..reps) |r| {
            try engine.createBranch("d", main_branch);
            for (0..k) |i| try setVer(&engine, "d", perm[i], (1 << 40) + i);
            const t0 = now(io);
            try engine.deleteBranch("d");
            ns[r] = nsBetween(t0, now(io));
        }
        try out.print("R life eng={s} what=delete_child_with_changes k={d} ns={d}\n", .{ eng, k, median(ns) });
    }
    // nested chain of 10, each level writes 1k keys; then delete from the top
    {
        var nb: [16]u8 = undefined;
        var pb: [16]u8 = undefined;
        const t0 = now(io);
        for (0..10) |i| {
            const name = try std.fmt.bufPrint(&nb, "c{d}", .{i});
            const parent = if (i == 0) main_branch else try std.fmt.bufPrint(&pb, "c{d}", .{i - 1});
            try engine.createBranch(name, parent);
            for (0..1000) |j| try setVer(&engine, name, perm[i * 1000 + j], (2 << 40) + j);
        }
        const t1 = now(io);
        for (0..10) |i| try engine.deleteBranch(try std.fmt.bufPrint(&nb, "c{d}", .{i}));
        const t2 = now(io);
        try out.print("R life eng={s} what=nested_chain_10x1k build_ns={d} delete_all_ns={d}\n", .{ eng, nsBetween(t0, t1), nsBetween(t1, t2) });
    }
    // 100 branches from one parent: fork all, delete all
    {
        var nb: [16]u8 = undefined;
        const t0 = now(io);
        for (0..100) |i| try engine.createBranch(try std.fmt.bufPrint(&nb, "m{d}", .{i}), main_branch);
        const t1 = now(io);
        for (0..100) |i| try engine.deleteBranch(try std.fmt.bufPrint(&nb, "m{d}", .{i}));
        const t2 = now(io);
        try out.print("R life eng={s} what=100_branches fork_ns={d} delete_ns={d}\n", .{ eng, nsBetween(t0, t1), nsBetween(t1, t2) });
    }
}

const usage =
    \\archstudy_profile <mode> [options]
    \\  selftest  --seeds 300 --ops 3000 --check-every 50 --fail-pct 10   (origin / ledger engine)
    \\  sweep     --seeds 10 --ops 60                                     (origin / ledger engine)
    \\  diff      --n 100k,1m --reps 7 --scen all|a,b                     (origin / ledger engine)
    \\  mem       --n 1m --scen all|fork0,child_k,...
    \\  write     --eng NAME --op update|delete --n 1m --reps 1 [--arms ...] [--lat 1]
    \\  life      --eng NAME --n 1m --reps 5
    \\
;

pub fn main(init: std.process.Init) !void {
    var buf: [16384]u8 = undefined;
    // Streaming: several invocations append to one file (L94).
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
    try out.print("# archstudy_profile: optimize={s} libc={} engine={s} key={d}B value={d}B\n", .{ @tagName(builtin.mode), builtin.link_libc, eng_kind, key_len, value_len });
    if (std.mem.eql(u8, mode, "selftest")) {
        if (!has_diff) return error.NeedsDiffEngine;
        try selftest(gpa, out, try flagNum(args, "--seeds", 300), try flagNum(args, "--ops", 3000), try flagNum(args, "--check-every", 50), try flagNum(args, "--fail-pct", 10));
    } else if (std.mem.eql(u8, mode, "sweep")) {
        if (!has_diff) return error.NeedsDiffEngine;
        try sweep(gpa, out, try flagNum(args, "--seeds", 10), try flagNum(args, "--ops", 60));
    } else if (std.mem.eql(u8, mode, "diff")) {
        try diffMode(io, gpa, out, args);
    } else if (std.mem.eql(u8, mode, "mem")) {
        try memMode(io, gpa, out, args);
    } else if (std.mem.eql(u8, mode, "write")) {
        try writeMode(io, gpa, out, args);
    } else if (std.mem.eql(u8, mode, "life")) {
        try lifeMode(io, gpa, out, args);
    } else {
        try out.print("{s}", .{usage});
    }
}
