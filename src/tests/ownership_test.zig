//! Randomized ownership verification (Phase 6.1).
//!
//! The engine mutates a branch's trie in place whenever that branch exclusively owns
//! every table on the path, and copies the path otherwise. The only thing that makes
//! the in-place path sound is that `refs == 1` really means "nobody else can see this".
//! These tests attack exactly that: they drive the engine with random operations over
//! many branches, compare it with a trivially correct model, and look at the memory
//! itself, not only at what `get` returns.
//!
//! What is checked, per run (see `Fuzzer.verify`):
//!   * logical contents of every branch equal the model's (all keys, `dbsize`, `len`);
//!   * the branch table equals the model's (names, count) and the index holds exactly
//!     one root reference per branch;
//!   * reference counts equal the references found and every allocated byte is
//!     reachable (`checkIndex`: no leak, no premature free);
//!   * the trie obeys its own invariants (`checkStructure`: entries where their hash
//!     leads, canonical collapse, buckets, `len`);
//!   * the shape equals the shape of a tree built from scratch from the model
//!     (`shapeDigest`), so in-place edits produce exactly what the persistent code does;
//!   * *witnesses*: a branch that is frozen (never written again) must keep the very
//!     same physical state (`physicalDigest`) while other branches are written, forked
//!     from it, and deleted, even when `get` on it would still look right;
//!   * allocation failure at a random point of a SET, DEL or BRANCH changes nothing
//!     observable and leaks nothing.
//!
//! Reproducibility: a run is a pure function of its seed (it also picks the hash
//! function, the key pool size and the operation mix). A failure prints the seed and
//! the step; see `docs/TESTING.md` for the command to replay it. Tier, seed, operation
//! count and check interval come from `zig build` options (`-Dtier`, `-Dseed`, `-Dops`,
//! `-Dcheck-every`).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Engine = @import("../engine/engine.zig");
const index = @import("../engine/index.zig");
const digest = @import("verify_digest_test.zig");
const verify_options = @import("verify_options");

const Index = index.Index;
const Root = index.Root;

// --- tiers -------------------------------------------------------------------------------

const Tier = enum { quick, regular, stress };
const tier: Tier = std.meta.stringToEnum(Tier, @tagName(verify_options.tier)).?;

const Plan = struct {
    /// Seeds 0..seeds-1 (a seed also selects the hash configuration: seed % 5).
    seeds: u64,
    /// Operations per run and operations between full checks.
    ops: usize,
    check_every: usize,
    /// Allocation-failure sweep: seeds, and operations per script.
    sweep_seeds: u64,
    sweep_ops: usize,
};

const plan: Plan = switch (tier) {
    .quick => .{ .seeds = 5, .ops = 2_000, .check_every = 25, .sweep_seeds = 5, .sweep_ops = 50 },
    .regular => .{ .seeds = 50, .ops = 6_000, .check_every = 50, .sweep_seeds = 25, .sweep_ops = 150 },
    .stress => .{ .seeds = 400, .ops = 40_000, .check_every = 200, .sweep_seeds = 100, .sweep_ops = 300 },
};

const ops_per_run: usize = verify_options.ops orelse plan.ops;
const check_every: usize = @max(1, verify_options.@"check-every" orelse plan.check_every);
const log_runs: bool = verify_options.@"fuzz-log";

// --- hash configurations -------------------------------------------------------------------

const HashConfig = struct { name: []const u8, hash_fn: ?Index.HashFn };

/// A seed picks `seed % hash_configs.len`, so five consecutive seeds cover them all.
const hash_configs = [_]HashConfig{
    .{ .name = "wyhash64", .hash_fn = null },
    .{ .name = "weak12", .hash_fn = digest.weakHash },
    .{ .name = "pair10", .hash_fn = digest.pairHash },
    .{ .name = "tiny3", .hash_fn = digest.tinyHash },
    .{ .name = "collide-all", .hash_fn = digest.collideAll },
};

fn optionsFor(config: HashConfig, seed: u64) Index.Options {
    var options: Index.Options = .{ .seed = seed };
    if (config.hash_fn) |f| options.hash_fn = f;
    return options;
}

/// `Engine.init` with chosen index options (the engine itself always uses the defaults).
fn initEngine(gpa: Allocator, options: Index.Options) !Engine {
    var engine: Engine = .{
        .gpa = gpa,
        .index = try Index.createWithOptions(gpa, options),
        .branches = .empty,
    };
    errdefer engine.deinit();
    const name = try gpa.dupe(u8, Engine.default_branch);
    errdefer gpa.free(name);
    const root = engine.index.emptyRoot();
    errdefer engine.index.release(root);
    try engine.branches.putNoClobber(gpa, name, .{ .name = name, .root = root });
    return engine;
}

// --- the reference model -------------------------------------------------------------------

const max_slots = 12;
const max_pool = 400;
const max_key_len = 20;
const max_value_len = 255;

const slot_names: [max_slots][]const u8 = blk: {
    var names: [max_slots][]const u8 = undefined;
    names[0] = Engine.default_branch;
    for (1..max_slots) |i| names[i] = std.fmt.comptimePrint("b{d}", .{i});
    break :blk names;
};

/// What a frozen branch looked like when it was frozen.
const Witness = struct {
    root: Root,
    shape: u64,
    physical: u64,
};

/// Model of one branch: which pool key holds which value id. A branch that has a
/// witness is frozen: no operation writes to it any more, it can only be a source of
/// BRANCH, be read, or be deleted.
const Slot = struct {
    alive: bool = false,
    witness: ?Witness = null,
    vals: [max_pool]?u32 = @splat(null),

    fn count(s: *const Slot, pool_len: usize) usize {
        var n: usize = 0;
        for (s.vals[0..pool_len]) |v| n += @intFromBool(v != null);
        return n;
    }
};

const Counters = struct {
    sets: usize = 0,
    dels: usize = 0,
    gets: usize = 0,
    branches: usize = 0,
    delbranches: usize = 0,
    freezes: usize = 0,
    bad_ops: usize = 0,
    oom_armed: usize = 0,
    oom_hit: usize = 0,
    checks: usize = 0,
    witness_checks: usize = 0,
    oracle_builds: usize = 0,
};

/// Where a run is, for the failure report.
const Progress = struct {
    step: usize = 0,
    clean_until: usize = 0,
};

const Op = union(enum) {
    set: struct { slot: usize, key: usize, value: u32 },
    del: struct { slot: usize, key: usize },
    get: struct { slot: usize, key: usize },
    branch: struct { src: usize, dst: usize, freeze: bool },
    delbranch: usize,
    freeze: usize,
    bad: struct { kind: u8, slot: usize, key: usize },
};

/// Operation mixes: weights for set, del, get, branch, delbranch, freeze, bad. A run
/// switches mix every few hundred operations so that trees grow, shrink to nothing and
/// churn through forks and drops.
const Mix = [7]u8;
const mixes = [_]Mix{
    .{ 62, 6, 8, 10, 5, 4, 5 }, // fill
    .{ 12, 58, 8, 8, 6, 3, 5 }, // drain
    .{ 25, 15, 6, 24, 18, 7, 5 }, // branch churn
    .{ 38, 28, 10, 10, 6, 4, 4 }, // mixed
};

/// A value is a pure function of its id (length 0..255, mostly short), so the model
/// stores only ids.
fn valueBytes(buf: *[max_value_len]u8, id: u32) []const u8 {
    var prng = std.Random.DefaultPrng.init(0x7661_6c75_6500 +% @as(u64, id));
    const r = prng.random();
    const len: usize = switch (r.uintLessThan(u8, 20)) {
        0 => 0,
        1...15 => r.uintLessThan(usize, 25),
        16...18 => 25 + r.uintLessThan(usize, 40),
        else => 65 + r.uintLessThan(usize, 191),
    };
    r.bytes(buf[0..len]);
    return buf[0..len];
}

/// What the engine looked like before an operation that may fail: after a failure it
/// must look exactly the same.
const Snapshot = struct {
    physical: [max_slots]u64 = @splat(0),
    live_bytes: usize,
    live_allocs: usize,
    live_root_refs: usize,
    branch_count: usize,
};

const Fuzzer = struct {
    failing: testing.FailingAllocator,
    engine: Engine,
    options: Index.Options,
    config: HashConfig,
    seed: u64,
    prng: std.Random.DefaultPrng,
    /// Choices made while verifying (shuffles, sampled branches). Separate from `prng`
    /// so that the operation stream does not depend on how often checks run.
    vprng: std.Random.DefaultPrng,
    pool_len: usize,
    key_buf: [max_pool][max_key_len]u8,
    key_len: [max_pool]u8,
    slots: [max_slots]Slot,
    counter: u32,
    mix: Mix,
    mix_left: usize,
    /// Percent of SET/DEL/BRANCH operations run with a failing allocator.
    oom_percent: u8,
    /// Allocations made by operations so far, and (sweep mode) the one to fail.
    op_allocs: usize,
    sweep_at: ?usize,
    sweep_hit: bool,
    last_del_existed: bool,
    c: Counters,

    /// `small` bounds the key pool (a small pool means many overwrites and deep sharing;
    /// a large one, many splits). `oom_percent` is the share of SET/DEL/BRANCH operations
    /// run with a failing allocator; `sweep_at` fails exactly one allocation (sweep mode).
    fn init(f: *Fuzzer, seed: u64, oom_percent: u8, sweep_at: ?usize, small: bool) !void {
        const config = hash_configs[seed % hash_configs.len];
        f.failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = sweep_at orelse std.math.maxInt(usize) });
        f.options = optionsFor(config, seed);
        f.config = config;
        f.seed = seed;
        f.prng = std.Random.DefaultPrng.init(seed);
        f.vprng = std.Random.DefaultPrng.init(seed ^ 0x7665_7269_6679);
        f.slots = @splat(.{});
        f.counter = 0;
        f.oom_percent = oom_percent;
        f.sweep_at = sweep_at;
        f.sweep_hit = false;
        f.last_del_existed = false;
        f.c = .{};
        // Start by filling (a run on an empty tree would mostly miss).
        f.mix = mixes[0];
        f.mix_left = 40;

        const r = f.prng.random();
        const pool_sizes = if (small) [_]usize{ 12, 24, 40, 40 } else [_]usize{ 16, 48, 160, max_pool };
        f.pool_len = pool_sizes[r.uintLessThan(usize, pool_sizes.len)];
        for (0..f.pool_len) |k| {
            // Distinct, binary-safe keys of different lengths: random bytes followed by
            // the pool index (two bytes), so no two keys are equal. Key 0 is the empty key.
            if (k == 0) {
                f.key_len[0] = 0;
                continue;
            }
            const body = r.uintLessThan(usize, max_key_len - 1);
            r.bytes(f.key_buf[k][0..body]);
            f.key_buf[k][body] = @truncate(k);
            f.key_buf[k][body + 1] = @truncate(k >> 8);
            f.key_len[k] = @intCast(body + 2);
        }
        f.engine = try initEngine(f.failing.allocator(), f.options);
        f.slots[0].alive = true;
        f.op_allocs = f.failing.alloc_index;
    }

    fn deinit(f: *Fuzzer) void {
        f.failing.fail_index = std.math.maxInt(usize);
        f.engine.deinit();
    }

    fn key(f: *const Fuzzer, k: usize) []const u8 {
        return f.key_buf[k][0..f.key_len[k]];
    }

    fn disarm(f: *Fuzzer) void {
        f.failing.fail_index = std.math.maxInt(usize);
    }

    // --- choosing operations ------------------------------------------------------------

    fn collect(f: *const Fuzzer, buf: *[max_slots]usize, comptime which: enum { alive, writable, dead }) []usize {
        var n: usize = 0;
        for (&f.slots, 0..) |*s, i| {
            const take = switch (which) {
                .alive => s.alive,
                .writable => s.alive and s.witness == null,
                .dead => !s.alive,
            };
            if (take) {
                buf[n] = i;
                n += 1;
            }
        }
        return buf[0..n];
    }

    fn pickKey(f: *Fuzzer) usize {
        const r = f.prng.random();
        // A third of the accesses go to a few hot keys: repeated overwrites and deletes
        // on the same paths, before and after they are shared.
        if (r.uintLessThan(u8, 3) == 0) return r.uintLessThan(usize, @min(f.pool_len, 6));
        return r.uintLessThan(usize, f.pool_len);
    }

    /// A key that is present in `slot` if there is one (starting at a random place).
    fn pickPresentKey(f: *Fuzzer, slot: usize) ?usize {
        const start = f.prng.random().uintLessThan(usize, f.pool_len);
        for (0..f.pool_len) |i| {
            const k = (start + i) % f.pool_len;
            if (f.slots[slot].vals[k] != null) return k;
        }
        return null;
    }

    fn nextOp(f: *Fuzzer) Op {
        const r = f.prng.random();
        if (f.mix_left == 0) {
            f.mix = mixes[r.uintLessThan(usize, mixes.len)];
            f.mix_left = 100 + r.uintLessThan(usize, 400);
        }
        f.mix_left -= 1;

        var alive_buf: [max_slots]usize = undefined;
        var writable_buf: [max_slots]usize = undefined;
        var dead_buf: [max_slots]usize = undefined;
        const alive = f.collect(&alive_buf, .alive);
        const writable = f.collect(&writable_buf, .writable);
        const dead = f.collect(&dead_buf, .dead);

        const kind = r.weightedIndex(u8, &f.mix);
        switch (kind) {
            0, 1 => {
                // Writes need a branch nobody has frozen. If every live branch is frozen,
                // fork one of them instead (the new branch is writable).
                if (writable.len == 0) return f.forkOrDrop(alive, dead);
                const slot = writable[r.uintLessThan(usize, writable.len)];
                if (kind == 0) {
                    const k = f.pickKey();
                    // Now and then write the value the key already has (an idempotent
                    // overwrite) instead of a fresh one.
                    const value = if (r.uintLessThan(u8, 20) == 0)
                        (f.slots[slot].vals[k] orelse f.nextValue())
                    else
                        f.nextValue();
                    return .{ .set = .{ .slot = slot, .key = k, .value = value } };
                }
                const k = if (r.boolean()) (f.pickPresentKey(slot) orelse f.pickKey()) else f.pickKey();
                return .{ .del = .{ .slot = slot, .key = k } };
            },
            2 => return .{ .get = .{ .slot = alive[r.uintLessThan(usize, alive.len)], .key = f.pickKey() } },
            3 => return f.forkOrDrop(alive, dead),
            4 => {
                if (alive.len < 2) return .{ .get = .{ .slot = alive[0], .key = f.pickKey() } };
                return .{ .delbranch = alive[r.uintLessThan(usize, alive.len)] };
            },
            5 => {
                if (writable.len < 2) return .{ .get = .{ .slot = alive[0], .key = f.pickKey() } };
                return .{ .freeze = writable[r.uintLessThan(usize, writable.len)] };
            },
            else => return .{ .bad = .{
                .kind = r.uintLessThan(u8, 5),
                .slot = alive[r.uintLessThan(usize, alive.len)],
                .key = f.pickKey(),
            } },
        }
    }

    fn nextValue(f: *Fuzzer) u32 {
        f.counter += 1;
        return f.counter;
    }

    /// BRANCH from a random live branch into a free slot; if every slot is taken, drop
    /// a random branch instead (keeping at least one).
    fn forkOrDrop(f: *Fuzzer, alive: []const usize, dead: []const usize) Op {
        const r = f.prng.random();
        if (dead.len > 0) return .{
            .branch = .{
                .src = alive[r.uintLessThan(usize, alive.len)],
                .dst = dead[r.uintLessThan(usize, dead.len)],
                // A quarter of the new branches are snapshots: frozen at once.
                .freeze = r.uintLessThan(u8, 4) == 0,
            },
        };
        if (alive.len < 2) return .{ .get = .{ .slot = alive[0], .key = f.pickKey() } };
        return .{ .delbranch = alive[r.uintLessThan(usize, alive.len)] };
    }

    // --- running operations -------------------------------------------------------------

    fn snapshot(f: *const Fuzzer) Snapshot {
        var s: Snapshot = .{
            .live_bytes = f.engine.index.stats.liveBytes(),
            .live_allocs = f.engine.index.stats.liveAllocs(),
            .live_root_refs = f.engine.index.stats.liveRootRefs(),
            .branch_count = f.engine.branchCount(),
        };
        for (&f.slots, 0..) |*slot, i| {
            if (slot.alive) s.physical[i] = Index.physicalDigest(f.rootOf(i));
        }
        return s;
    }

    fn rootOf(f: *const Fuzzer, slot: usize) Root {
        return f.engine.branches.get(slot_names[slot]).?.root;
    }

    /// Runs `op` against the engine (and the model, if it succeeded). `arm` is the number
    /// of allocations the operation may make before every further allocation fails.
    fn apply(f: *Fuzzer, op: Op, progress: *Progress, arm: ?usize) !void {
        const allocates = switch (op) {
            .set, .del, .branch => true,
            else => false,
        };
        var before: ?Snapshot = null;
        var armed = false;
        if (allocates) {
            if (f.sweep_at) |at| {
                if (!f.sweep_hit) {
                    before = f.snapshot();
                    f.failing.fail_index = f.failing.alloc_index + (at - f.op_allocs);
                    armed = true;
                }
            } else if (arm) |offset| {
                before = f.snapshot();
                f.failing.fail_index = f.failing.alloc_index + offset;
                armed = true;
                f.c.oom_armed += 1;
            }
        }
        const allocs_before = f.failing.alloc_index;
        const outcome = f.run(op);
        f.disarm();
        f.op_allocs += f.failing.alloc_index - allocs_before;
        const induced = f.failing.has_induced_failure;
        f.failing.has_induced_failure = false;

        if (outcome) |_| {
            if (induced) return f.fail(progress, "an allocation failure was induced but the operation reported success", .{}, error.OomSwallowed);
            try f.commit(op, progress);
        } else |err| {
            if (err != error.OutOfMemory) return err;
            if (!armed or !induced) return f.fail(progress, "OutOfMemory without an induced failure", .{}, error.UnexpectedOom);
            f.c.oom_hit += 1;
            f.sweep_hit = f.sweep_hit or f.sweep_at != null;
            try f.expectUnchanged(before.?, op, progress);
        }
    }

    /// The engine call of an operation. Errors other than OutOfMemory must be exactly the
    /// ones the model predicts.
    fn run(f: *Fuzzer, op: Op) !void {
        var vb: [max_value_len]u8 = undefined;
        switch (op) {
            .set => |o| try f.engine.set(slot_names[o.slot], f.key(o.key), valueBytes(&vb, o.value)),
            .del => |o| f.last_del_existed = try f.engine.del(slot_names[o.slot], f.key(o.key)),
            .branch => |o| try f.engine.createBranch(slot_names[o.dst], slot_names[o.src]),
            .delbranch => |slot| try f.engine.deleteBranch(slot_names[slot]),
            .get, .freeze => {},
            .bad => |o| switch (o.kind) {
                0 => try testing.expectError(error.BranchNotFound, f.engine.set("nope", f.key(o.key), "x")),
                1 => try testing.expectError(error.BranchNotFound, f.engine.del("nope", f.key(o.key))),
                2 => try testing.expectError(error.BranchNotFound, f.engine.createBranch("fresh", "nope")),
                3 => try testing.expectError(error.BranchNotFound, f.engine.deleteBranch("nope")),
                else => try testing.expectError(error.BranchAlreadyExists, f.engine.createBranch(slot_names[o.slot], slot_names[o.slot])),
            },
        }
    }

    /// Applies a successful operation to the model and checks what it returned.
    fn commit(f: *Fuzzer, op: Op, progress: *Progress) !void {
        var vb: [max_value_len]u8 = undefined;
        switch (op) {
            .set => |o| {
                f.slots[o.slot].vals[o.key] = o.value;
                f.c.sets += 1;
            },
            .del => |o| {
                const expected = f.slots[o.slot].vals[o.key] != null;
                if (expected != f.last_del_existed) return f.fail(progress, "DEL of key {d} on {s} returned {}, model says {}", .{ o.key, slot_names[o.slot], f.last_del_existed, expected }, error.ModelMismatch);
                f.slots[o.slot].vals[o.key] = null;
                f.c.dels += 1;
            },
            .get => |o| {
                f.c.gets += 1;
                const got = f.engine.get(slot_names[o.slot], f.key(o.key)) catch |err| return err;
                try f.expectValue(progress, o.slot, o.key, got, &vb);
            },
            .branch => |o| {
                f.slots[o.dst] = f.slots[o.src];
                f.slots[o.dst].alive = true;
                f.slots[o.dst].witness = null;
                f.c.branches += 1;
                if (o.freeze) f.freezeSlot(o.dst);
            },
            .delbranch => |slot| {
                f.slots[slot] = .{};
                f.c.delbranches += 1;
            },
            .freeze => |slot| f.freezeSlot(slot),
            .bad => f.c.bad_ops += 1,
        }
    }

    fn freezeSlot(f: *Fuzzer, slot: usize) void {
        const root = f.rootOf(slot);
        f.slots[slot].witness = .{
            .root = root,
            .shape = Index.shapeDigest(root),
            .physical = Index.physicalDigest(root),
        };
        f.c.freezes += 1;
    }

    /// After a failed (out of memory) operation nothing may have changed: not a branch's
    /// physical state, not the number of live allocations, bytes or root references.
    fn expectUnchanged(f: *Fuzzer, before: Snapshot, op: Op, progress: *Progress) !void {
        const after = f.snapshot();
        if (after.live_bytes != before.live_bytes or after.live_allocs != before.live_allocs)
            return f.fail(progress, "failed {s} leaked or freed memory: live bytes {d} -> {d}, live allocs {d} -> {d}", .{ @tagName(op), before.live_bytes, after.live_bytes, before.live_allocs, after.live_allocs }, error.OomChangedMemory);
        if (after.live_root_refs != before.live_root_refs or after.branch_count != before.branch_count)
            return f.fail(progress, "failed {s} changed the branch table: roots {d} -> {d}, branches {d} -> {d}", .{ @tagName(op), before.live_root_refs, after.live_root_refs, before.branch_count, after.branch_count }, error.OomChangedBranches);
        for (before.physical, after.physical, 0..) |b, a, i| {
            if (b != a) return f.fail(progress, "failed {s} changed the physical state of branch {s}", .{ @tagName(op), slot_names[i] }, error.OomChangedBranch);
        }
        // The full structural check, with allocation back on.
        try f.verify(progress, .none);
    }

    // --- verification -------------------------------------------------------------------

    const Oracle = enum { none, sample, all };

    fn fail(f: *const Fuzzer, progress: *const Progress, comptime fmt: []const u8, args: anytype, err: anyerror) anyerror {
        _ = f;
        _ = progress;
        std.debug.print("ownership verification: " ++ fmt ++ "\n", args);
        return err;
    }

    fn expectValue(f: *Fuzzer, progress: *const Progress, slot: usize, k: usize, got: ?[]const u8, vb: *[max_value_len]u8) !void {
        if (f.slots[slot].vals[k]) |id| {
            const expected = valueBytes(vb, id);
            const g = got orelse return f.fail(progress, "branch {s}: key {d} is missing, model has value id {d}", .{ slot_names[slot], k, id }, error.ModelMismatch);
            if (!std.mem.eql(u8, expected, g)) return f.fail(progress, "branch {s}: key {d} has the wrong value (model id {d})", .{ slot_names[slot], k, id }, error.ModelMismatch);
        } else if (got != null) {
            return f.fail(progress, "branch {s}: key {d} exists but the model says it was deleted", .{ slot_names[slot], k }, error.ModelMismatch);
        }
    }

    /// Every invariant listed at the top of this file, over every branch.
    fn verify(f: *Fuzzer, progress: *Progress, oracle: Oracle) !void {
        f.c.checks += 1;
        var vb: [max_value_len]u8 = undefined;
        var alive: usize = 0;
        for (&f.slots, 0..) |*s, i| {
            if (s.alive != f.engine.hasBranch(slot_names[i]))
                return f.fail(progress, "branch {s}: alive={}, engine has it: {}", .{ slot_names[i], s.alive, f.engine.hasBranch(slot_names[i]) }, error.RegistryMismatch);
            if (!s.alive) continue;
            alive += 1;
            const root = f.rootOf(i);
            for (0..f.pool_len) |k| {
                const got = try f.engine.get(slot_names[i], f.key(k));
                try f.expectValue(progress, i, k, got, &vb);
            }
            const n = s.count(f.pool_len);
            if (n != try f.engine.dbsize(slot_names[i]) or n != root.len)
                return f.fail(progress, "branch {s}: model has {d} keys, dbsize {d}, root.len {d}", .{ slot_names[i], n, try f.engine.dbsize(slot_names[i]), root.len }, error.ModelMismatch);
            f.engine.index.checkStructure(root) catch |err|
                return f.fail(progress, "branch {s}: structure check failed: {s}", .{ slot_names[i], @errorName(err) }, err);
            if (s.witness) |w| {
                f.c.witness_checks += 1;
                if (root.node != w.root.node or root.len != w.root.len)
                    return f.fail(progress, "frozen branch {s}: its root changed", .{slot_names[i]}, error.WitnessRootChanged);
                if (Index.physicalDigest(root) != w.physical)
                    return f.fail(progress, "frozen branch {s}: physical state changed (a write reached memory it does not own)", .{slot_names[i]}, error.WitnessPhysicalChanged);
                if (Index.shapeDigest(root) != w.shape)
                    return f.fail(progress, "frozen branch {s}: shape changed", .{slot_names[i]}, error.WitnessShapeChanged);
            }
        }
        if (alive != f.engine.branchCount())
            return f.fail(progress, "model has {d} branches, engine {d}", .{ alive, f.engine.branchCount() }, error.RegistryMismatch);
        if (alive != f.engine.index.stats.liveRootRefs())
            return f.fail(progress, "{d} branches but {d} live root references", .{ alive, f.engine.index.stats.liveRootRefs() }, error.RootRefMismatch);
        f.engine.checkIndex() catch |err|
            return f.fail(progress, "reference counts / live bytes: {s}", .{@errorName(err)}, err);

        switch (oracle) {
            .none => {},
            .all => for (&f.slots, 0..) |*s, i| {
                if (s.alive) try f.checkAgainstFresh(progress, i);
            },
            .sample => {
                // Two random live branches per check; every branch gets its turn.
                var buf: [max_slots]usize = undefined;
                const live = f.collect(&buf, .alive);
                const r = f.vprng.random();
                for (0..@min(2, live.len)) |_| try f.checkAgainstFresh(progress, live[r.uintLessThan(usize, live.len)]);
            },
        }
        progress.clean_until = progress.step;
    }

    /// Builds the model's contents for `slot` from scratch (persistent sets, random
    /// order, own index) and compares shapes: the trie is canonical, so any in-place
    /// edit must have produced exactly this.
    fn checkAgainstFresh(f: *Fuzzer, progress: *const Progress, slot: usize) !void {
        f.c.oracle_builds += 1;
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const idx = try Index.createWithOptions(arena.allocator(), f.options);
        defer idx.deinit();
        var root = idx.emptyRoot();
        defer idx.release(root);

        var order: [max_pool]usize = undefined;
        var n: usize = 0;
        for (0..f.pool_len) |k| {
            if (f.slots[slot].vals[k] != null) {
                order[n] = k;
                n += 1;
            }
        }
        const r = f.vprng.random();
        var i = n;
        while (i > 1) { // Fisher-Yates
            i -= 1;
            std.mem.swap(usize, &order[i], &order[r.uintLessThan(usize, i + 1)]);
        }
        var vb: [max_value_len]u8 = undefined;
        for (order[0..n]) |k| {
            const next = try idx.set(root, f.key(k), valueBytes(&vb, f.slots[slot].vals[k].?));
            idx.release(root);
            root = next;
        }
        const actual = f.rootOf(slot);
        if (Index.shapeDigest(root) != Index.shapeDigest(actual)) {
            const a = try f.engine.index.census(&.{actual});
            const b = try idx.census(&.{root});
            return f.fail(progress, "branch {s}: shape differs from a tree built from scratch (tables {d} vs {d}, rows {d} vs {d}, entries {d} vs {d})", .{ slot_names[slot], a.tables, b.tables, a.rows, b.rows, a.entries, b.entries }, error.ShapeMismatch);
        }
    }

    fn assertCoverage(f: *const Fuzzer) !void {
        const s = f.engine.index.stats;
        const c = f.c;
        // A run that never reached the paths under test would pass vacuously.
        try testing.expect(s.in_place_updates > 0);
        try testing.expect(s.in_place_inserts > 0);
        try testing.expect(s.in_place_deletes > 0);
        try testing.expect(s.in_place_fallbacks > 0);
        // The shared-suffix path of `Engine.set`. With one hash for every key the tree is a single
        // chain: a write that is not in place copies all of it, so an exclusive table never sits
        // above a shared one and this path cannot occur.
        if (!std.mem.eql(u8, f.config.name, "collide-all")) try testing.expect(s.suffix_writes > 0);
        try testing.expect(s.in_place_delete_fallbacks > 0);
        // The shared-suffix path of `Engine.del`; the same reason excludes collide-all.
        if (!std.mem.eql(u8, f.config.name, "collide-all")) try testing.expect(s.suffix_deletes > 0);
        try testing.expect(c.branches > 0 and c.delbranches > 0 and c.freezes > 0);
        try testing.expect(c.witness_checks > 0 and c.oracle_builds > 0);
        if (f.oom_percent > 0) try testing.expect(c.oom_hit > 0);
    }
};

// --- runs ------------------------------------------------------------------------------------

/// One randomized run: `ops` operations, a full check every `every`, then an exhaustive
/// check and a clean shutdown (`Engine.deinit` asserts that nothing is left allocated).
fn runSeed(seed: u64, ops: usize, every: usize, progress: *Progress) !Counters {
    const f = try testing.allocator.create(Fuzzer);
    defer testing.allocator.destroy(f);
    try f.init(seed, 8, null, false);
    defer f.deinit();

    for (0..ops) |step| {
        progress.step = step;
        const op = f.nextOp();
        const arm: ?usize = if (f.oom_percent > 0 and f.prng.random().uintLessThan(u8, 100) < f.oom_percent)
            f.prng.random().uintLessThan(usize, 6)
        else
            null;
        try f.apply(op, progress, arm);
        if ((step + 1) % every == 0) try f.verify(progress, .sample);
    }
    progress.step = ops;
    try f.verify(progress, .all);
    // Short runs (a replay of a failing prefix) may legitimately not reach everything.
    if (ops >= 1_500) try f.assertCoverage();

    if (log_runs) {
        const s = f.engine.index.stats;
        std.debug.print(
            "  seed {d:>4} {s:<11} pool {d:>3} ops {d}: set {d} del {d} get {d} branch {d} delbranch {d} freeze {d} bad {d} | oom {d}/{d} | checks {d} witness {d} oracle {d} | in-place upd {d} ins {d} del {d}, fallbacks set {d} del {d}\n",
            .{ seed, f.config.name, f.pool_len, ops, f.c.sets, f.c.dels, f.c.gets, f.c.branches, f.c.delbranches, f.c.freezes, f.c.bad_ops, f.c.oom_hit, f.c.oom_armed, f.c.checks, f.c.witness_checks, f.c.oracle_builds, s.in_place_updates, s.in_place_inserts, s.in_place_deletes, s.in_place_fallbacks, s.in_place_delete_fallbacks },
        );
    }
    return f.c;
}

fn reportFailure(seed: u64, ops: usize, every: usize, progress: Progress) void {
    const config = hash_configs[seed % hash_configs.len];
    std.debug.print(
        \\
        \\OWNERSHIP VERIFICATION FAILED
        \\  seed {d} (hash {s}), tier {s}, operation {d} of {d}, last clean full check at operation {d}
        \\  replay:  zig build test-ownership -Dseed={d} -Dops={d} -Dcheck-every=1
        \\  (the failing operation is the last one when -Dcheck-every=1; the printed
        \\   operation may be up to {d} later than the first corrupting one otherwise)
        \\
    , .{ seed, config.name, @tagName(tier), progress.step, ops, progress.clean_until, seed, progress.step + 1, every });
}

fn seedRange() struct { first: u64, end: u64 } {
    if (verify_options.seed) |s| return .{ .first = s, .end = s + 1 };
    return .{ .first = 0, .end = plan.seeds };
}

test "ownership fuzz: random SET/DEL/BRANCH/DELBRANCH over many branches, with witnesses and allocation failures" {
    const range = seedRange();
    var seed = range.first;
    while (seed < range.end) : (seed += 1) {
        var progress: Progress = .{};
        _ = runSeed(seed, ops_per_run, check_every, &progress) catch |err| {
            reportFailure(seed, ops_per_run, check_every, progress);
            return err;
        };
    }
}

// --- systematic allocation-failure sweep ---------------------------------------------------------

/// Runs a short script with exactly one induced allocation failure: the `at`-th
/// allocation made by the engine (counting from the first one of `Engine.init`). Returns
/// whether the failure was induced, i.e. whether `at` was within the script.
fn sweepOnce(seed: u64, ops: usize, at: usize, progress: *Progress) !bool {
    const f = try testing.allocator.create(Fuzzer);
    defer testing.allocator.destroy(f);
    f.init(seed, 0, at, true) catch |err| {
        // Failing inside Engine.init is a legitimate outcome of the sweep.
        if (err != error.OutOfMemory) return err;
        return true;
    };
    defer f.deinit();

    for (0..ops) |step| {
        progress.step = step;
        try f.apply(f.nextOp(), progress, null);
    }
    progress.step = ops;
    f.disarm();
    try f.verify(progress, .all);
    return f.sweep_hit;
}

test "allocation failure at every allocation of random scripts leaves every branch intact" {
    var seed: u64 = if (verify_options.seed) |s| s else 0;
    const end: u64 = if (verify_options.seed) |s| s + 1 else plan.sweep_seeds;
    while (seed < end) : (seed += 1) {
        const ops = verify_options.ops orelse plan.sweep_ops;
        var at: usize = 0;
        while (true) : (at += 1) {
            var progress: Progress = .{};
            const hit = sweepOnce(seed, ops, at, &progress) catch |err| {
                std.debug.print("\nALLOCATION-FAILURE SWEEP FAILED: seed {d}, failing allocation #{d}, operation {d}\n  replay: zig build test-ownership -Dseed={d} -Dops={d}\n", .{ seed, at, progress.step, seed, ops });
                return err;
            };
            if (!hit) break;
        }
        // A sweep that ended at once would test nothing. A script on a small key pool mostly
        // updates in place and allocates little (seed 57 of the stress tier: 145 points for
        // 300 operations), so the bound is deliberately loose.
        if (log_runs) std.debug.print("  sweep seed {d:>4} {s:<11} ops {d}: {d} allocation points, one failure each\n", .{ seed, hash_configs[seed % hash_configs.len].name, ops, at });
        if (at <= ops / 4) {
            std.debug.print("\nSWEEP TOO SHORT to be meaningful: seed {d}, {d} allocation points for {d} operations\n", .{ seed, at, ops });
            return error.SweepTooShort;
        }
    }
}

// --- explicit witnesses: sharing at several levels and its loss through copy-on-write ------

/// Reference contents of a branch for the scripted scenario below.
const Ref = struct {
    map: std.StringHashMapUnmanaged([]const u8) = .empty,
    arena: *std.heap.ArenaAllocator,

    fn set(r: *Ref, key: []const u8, value: []const u8) !void {
        const a = r.arena.allocator();
        try r.map.put(a, try a.dupe(u8, key), try a.dupe(u8, value));
    }

    fn del(r: *Ref, key: []const u8) bool {
        return r.map.remove(key);
    }

    fn clone(r: *const Ref, arena: *std.heap.ArenaAllocator) !Ref {
        var out: Ref = .{ .arena = arena };
        var it = r.map.iterator();
        while (it.next()) |e| try out.set(e.key_ptr.*, e.value_ptr.*);
        return out;
    }
};

/// A frozen branch: its reference contents and its recorded digests.
const Frozen = struct {
    name: []const u8,
    ref: Ref,
    root: Root,
    shape: u64,
    physical: u64,
};

const Scenario = struct {
    engine: Engine,
    arena: std.heap.ArenaAllocator,
    refs: std.StringHashMapUnmanaged(*Ref) = .empty,
    frozen: std.ArrayList(Frozen) = .empty,
    prng: std.Random.DefaultPrng,
    n_keys: usize,
    counter: u32 = 0,

    fn ref(s: *Scenario, name: []const u8) *Ref {
        return s.refs.get(name).?;
    }

    fn create(s: *Scenario, name: []const u8, from: []const u8) !void {
        const a = s.arena.allocator();
        try s.engine.createBranch(name, from);
        const r = try a.create(Ref);
        r.* = try s.ref(from).clone(&s.arena);
        try s.refs.put(a, try a.dupe(u8, name), r);
    }

    /// Records the branch's contents and digests; from now on nothing may write to it.
    fn freeze(s: *Scenario, name: []const u8) !void {
        const a = s.arena.allocator();
        const root = s.engine.branches.get(name).?.root;
        try s.frozen.append(a, .{
            .name = try a.dupe(u8, name),
            .ref = try s.ref(name).clone(&s.arena),
            .root = root,
            .shape = Index.shapeDigest(root),
            .physical = Index.physicalDigest(root),
        });
    }

    fn drop(s: *Scenario, name: []const u8) !void {
        try s.engine.deleteBranch(name);
        _ = s.refs.remove(name);
        var i: usize = 0;
        while (i < s.frozen.items.len) {
            if (std.mem.eql(u8, s.frozen.items[i].name, name)) _ = s.frozen.orderedRemove(i) else i += 1;
        }
    }

    fn keyName(s: *Scenario, buf: []u8, k: usize) []const u8 {
        _ = s;
        return std.fmt.bufPrint(buf, "key:{d}", .{k}) catch unreachable;
    }

    /// `n` random writes (a third deletes) on a writable branch.
    fn write(s: *Scenario, name: []const u8, n: usize) !void {
        const r = s.prng.random();
        var kb: [32]u8 = undefined;
        var vb: [48]u8 = undefined;
        const model = s.ref(name);
        for (0..n) |_| {
            // A bit beyond the initial key range: inserts as well as overwrites.
            const key = s.keyName(&kb, r.uintLessThan(usize, s.n_keys + s.n_keys / 4));
            if (r.uintLessThan(u8, 3) == 0) {
                const existed = try s.engine.del(name, key);
                try testing.expectEqual(model.del(key), existed);
            } else {
                s.counter += 1;
                const value = std.fmt.bufPrint(&vb, "v{d}-{s}", .{ s.counter, name }) catch unreachable;
                try s.engine.set(name, key, value);
                try model.set(key, value);
            }
        }
    }

    /// Deletes `percent` percent of the keys the branch holds (collapses tables).
    fn thin(s: *Scenario, name: []const u8, percent: u8) !void {
        const r = s.prng.random();
        var kb: [32]u8 = undefined;
        const model = s.ref(name);
        for (0..s.n_keys + s.n_keys / 4) |k| {
            if (r.uintLessThan(u8, 100) >= percent) continue;
            const key = s.keyName(&kb, k);
            try testing.expectEqual(model.del(key), try s.engine.del(name, key));
        }
    }

    /// Every frozen branch is physically and logically what it was when it was frozen,
    /// and every branch (frozen or not) matches its reference and the structure checks.
    fn verify(s: *Scenario, label: []const u8) !void {
        errdefer std.debug.print("scenario step failed: {s}\n", .{label});
        for (s.frozen.items) |w| {
            const root = s.engine.branches.get(w.name).?.root;
            try testing.expect(root.node == w.root.node and root.len == w.root.len);
            try testing.expectEqual(w.physical, Index.physicalDigest(root));
            try testing.expectEqual(w.shape, Index.shapeDigest(root));
        }
        var it = s.refs.iterator();
        while (it.next()) |e| {
            const name = e.key_ptr.*;
            const model = e.value_ptr.*;
            try testing.expectEqual(model.map.count(), try s.engine.dbsize(name));
            var mit = model.map.iterator();
            while (mit.next()) |kv| {
                const got = (try s.engine.get(name, kv.key_ptr.*)) orelse return error.KeyMissing;
                try testing.expectEqualStrings(kv.value_ptr.*, got);
            }
            try s.engine.index.checkStructure(s.engine.branches.get(name).?.root);
        }
        for (s.frozen.items) |w| {
            // Frozen contents equal the snapshot taken at freezing time.
            try testing.expectEqual(w.ref.map.count(), try s.engine.dbsize(w.name));
            var mit = w.ref.map.iterator();
            while (mit.next()) |kv| {
                const got = (try s.engine.get(w.name, kv.key_ptr.*)) orelse return error.KeyMissing;
                try testing.expectEqualStrings(kv.value_ptr.*, got);
            }
        }
        try s.engine.checkIndex();
    }
};

fn runScenario(config: HashConfig, n_keys: usize) !void {
    var s: Scenario = .{
        .engine = try initEngine(testing.allocator, optionsFor(config, 7)),
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
        .prng = std.Random.DefaultPrng.init(0x5ce7a710),
        .n_keys = n_keys,
    };
    defer s.arena.deinit(); // owns the references, the frozen list and the map
    defer s.engine.deinit();
    {
        const a = s.arena.allocator();
        const main_ref = try a.create(Ref);
        main_ref.* = .{ .arena = &s.arena };
        try s.refs.put(a, Engine.default_branch, main_ref);
    }

    var kb: [32]u8 = undefined;
    for (0..n_keys) |k| {
        s.counter += 1;
        var vb: [48]u8 = undefined;
        const value = std.fmt.bufPrint(&vb, "v{d}-base", .{s.counter}) catch unreachable;
        try s.engine.set("main", s.keyName(&kb, k), value);
        try s.ref("main").set(s.keyName(&kb, k), value);
    }
    try s.verify("base loaded");
    const stats0 = s.engine.index.stats;

    // Level 1: a snapshot that shares the whole tree. Writes on main must copy paths
    // from the root and leave the snapshot untouched.
    try s.create("w0", "main");
    try s.freeze("w0");
    try s.write("main", n_keys);
    try s.verify("main diverged from w0");

    // Level 2: a snapshot of a snapshot's sibling: two branches that share everything
    // with main's current state, one of them writable.
    try s.create("w1", "main");
    try s.freeze("w1");
    try s.create("w2", "w1");
    try s.verify("w1 frozen, w2 forked from it");

    // The writable fork loses sharing with its frozen parent through copy-on-write, while
    // main keeps writing too.
    try s.write("w2", n_keys);
    try s.write("main", n_keys / 2);
    try s.verify("w2 and main diverged from w1");

    // A snapshot of the diverged fork, then the fork itself is dropped: the frozen
    // child becomes the sole owner of what the fork shared with it.
    try s.create("w3", "w2");
    try s.freeze("w3");
    try s.write("w2", n_keys / 2);
    try s.verify("w3 forked from diverged w2");
    try s.drop("w2");
    try s.verify("w2 dropped");

    // Heavy deletion on main: tables shrink and collapse next to shared ones.
    try s.thin("main", 85);
    try s.verify("main thinned");

    // Exclusivity returns once the snapshots are gone, and in-place writes resume.
    try s.create("w4", "main");
    try s.freeze("w4");
    try s.write("main", n_keys);
    try s.verify("w4 frozen, main rewritten");
    try s.drop("w1");
    try s.verify("w1 dropped");
    try s.drop("w0");
    try s.verify("w0 dropped");
    try s.write("main", n_keys);
    try s.verify("main on its own again");

    // Emptying a branch entirely next to the frozen ones.
    try s.thin("main", 100);
    try s.verify("main emptied");
    try s.drop("main");
    try s.verify("main dropped");
    try s.drop("w3");
    try s.verify("w3 dropped");

    // Both kinds of write path were exercised, with and without sharing.
    const st = s.engine.index.stats;
    try testing.expect(st.in_place_updates > stats0.in_place_updates);
    try testing.expect(st.in_place_inserts > stats0.in_place_inserts);
    try testing.expect(st.in_place_deletes > stats0.in_place_deletes);
    try testing.expect(st.in_place_fallbacks > stats0.in_place_fallbacks);
    if (!std.mem.eql(u8, config.name, "collide-all")) try testing.expect(st.suffix_writes > stats0.suffix_writes); // see assertCoverage
    try testing.expect(st.in_place_delete_fallbacks > stats0.in_place_delete_fallbacks);
    if (!std.mem.eql(u8, config.name, "collide-all")) try testing.expect(st.suffix_deletes > stats0.suffix_deletes); // see assertCoverage
}

test "frozen branches stay physically unchanged through every kind of sharing and its loss" {
    for (hash_configs) |config| {
        runScenario(config, if (config.hash_fn == null) 1_500 else 150) catch |err| {
            std.debug.print("scenario failed with hash configuration {s}\n", .{config.name});
            return err;
        };
    }
}
