//! Phase 4: branches must be independent logical copies that share structure.
//! Covers isolation of writes and deletes, many branches from one source, deletion
//! of branches without corrupting the rest, structural sharing, and a seeded
//! model-based test against a trivially correct reference.

const std = @import("std");
const testing = std.testing;
const Engine = @import("../engine/engine.zig");
const index = @import("../engine/index.zig");

const main = Engine.default_branch;

// --- helpers ---------------------------------------------------------------------

fn keyFor(buf: []u8, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, "key:{d}", .{i}) catch unreachable;
}

fn valueFor(buf: []u8, v: usize) []const u8 {
    return std.fmt.bufPrint(buf, "val:{d}", .{v}) catch unreachable;
}

fn rootOf(engine: *const Engine, name: []const u8) index.Root {
    return engine.branches.get(name).?.root;
}

fn sameVersion(engine: *const Engine, a: []const u8, b: []const u8) bool {
    return index.Index.sameVersion(rootOf(engine, a), rootOf(engine, b));
}

/// Fills `branch` with key:0..n-1 -> val:i.
fn fill(engine: *Engine, branch: []const u8, n: usize) !void {
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..n) |i| try engine.set(branch, keyFor(&kb, i), valueFor(&vb, i));
}

fn expectValue(engine: *const Engine, branch: []const u8, key: []const u8, expected: []const u8) !void {
    const got = (try engine.get(branch, key)) orelse return error.KeyMissing;
    try testing.expectEqualStrings(expected, got);
}

fn expectAbsent(engine: *const Engine, branch: []const u8, key: []const u8) !void {
    try testing.expect((try engine.get(branch, key)) == null);
}

/// Checks that `branch` holds exactly key:0..n-1 -> val:i.
fn expectFilled(engine: *const Engine, branch: []const u8, n: usize) !void {
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..n) |i| try expectValue(engine, branch, keyFor(&kb, i), valueFor(&vb, i));
    try testing.expectEqual(n, try engine.dbsize(branch));
}

// --- isolation of writes and deletes -----------------------------------------------

test "updating a key on a child does not affect the parent" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "shared", "original");
    try engine.set(main, "other", "o");
    try engine.createBranch("dev", main);

    try engine.set("dev", "shared", "changed"); // overwrite
    try engine.set("dev", "new", "n"); // new key

    try expectValue(&engine, main, "shared", "original");
    try expectAbsent(&engine, main, "new");
    try testing.expectEqual(@as(usize, 2), try engine.dbsize(main));

    try expectValue(&engine, "dev", "shared", "changed");
    try expectValue(&engine, "dev", "new", "n");
    try expectValue(&engine, "dev", "other", "o");
    try testing.expectEqual(@as(usize, 3), try engine.dbsize("dev"));
}

test "updating a key on the parent after branching does not affect the child" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "shared", "original");
    try engine.createBranch("dev", main);

    try engine.set(main, "shared", "parent-change");
    try engine.set(main, "parent-only", "p");

    try expectValue(&engine, "dev", "shared", "original");
    try expectAbsent(&engine, "dev", "parent-only");
    try testing.expectEqual(@as(usize, 1), try engine.dbsize("dev"));
    try expectValue(&engine, main, "shared", "parent-change");
    try testing.expectEqual(@as(usize, 2), try engine.dbsize(main));
}

test "deleting a key on one branch does not affect another" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try fill(&engine, main, 100);
    try engine.createBranch("dev", main);

    // Delete on the child.
    try testing.expect(try engine.del("dev", "key:10"));
    try expectAbsent(&engine, "dev", "key:10");
    try expectValue(&engine, main, "key:10", "val:10");
    try testing.expectEqual(@as(usize, 99), try engine.dbsize("dev"));
    try testing.expectEqual(@as(usize, 100), try engine.dbsize(main));

    // Delete on the parent.
    try testing.expect(try engine.del(main, "key:20"));
    try expectAbsent(&engine, main, "key:20");
    try expectValue(&engine, "dev", "key:20", "val:20");
    try testing.expectEqual(@as(usize, 99), try engine.dbsize(main));
    try testing.expectEqual(@as(usize, 99), try engine.dbsize("dev"));

    // Deleting a key that only exists elsewhere is a no-op on this branch.
    try testing.expect(!(try engine.del("dev", "key:10")));
    try testing.expectEqual(@as(usize, 99), try engine.dbsize("dev"));
}

test "a deleted key can be set again on its branch only" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "k", "v1");
    try engine.createBranch("dev", main);
    _ = try engine.del("dev", "k");
    try engine.set("dev", "k", "v2");

    try expectValue(&engine, main, "k", "v1");
    try expectValue(&engine, "dev", "k", "v2");
}

test "an untouched branch keeps its root while a sibling diverges" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try fill(&engine, main, 50);
    try engine.createBranch("a", main);
    try engine.createBranch("b", main);
    try testing.expect(sameVersion(&engine, "a", "b"));
    try testing.expect(sameVersion(&engine, main, "a"));

    try engine.set("a", "key:1", "changed");
    try testing.expect(!sameVersion(&engine, "a", "b"));
    try testing.expect(sameVersion(&engine, "b", main));
    try engine.checkIndex();
}

// --- many branches from one source ---------------------------------------------------

test "many branches from the same source diverge independently" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    const keys = 1000;
    const branch_count = 5;
    const names = [branch_count][]const u8{ "b0", "b1", "b2", "b3", "b4" };

    try fill(&engine, main, keys);
    for (names) |name| try engine.createBranch(name, main);

    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (names, 0..) |name, i| {
        try engine.set(name, keyFor(&kb, i), "overwritten");
        try engine.set(name, valueFor(&vb, i), "only-here"); // key "val:i" exists nowhere else
        try testing.expect(try engine.del(name, keyFor(&kb, 100 + i)));
    }

    // Each branch sees exactly its own changes.
    for (names, 0..) |name, i| {
        for (0..branch_count) |j| {
            const overwritten = keyFor(&kb, j);
            if (i == j) {
                try expectValue(&engine, name, overwritten, "overwritten");
            } else {
                try expectValue(&engine, name, overwritten, valueFor(&vb, j));
            }
            const extra = valueFor(&vb, j);
            if (i == j) {
                try expectValue(&engine, name, extra, "only-here");
            } else {
                try expectAbsent(&engine, name, extra);
            }
            const deleted = keyFor(&kb, 100 + j);
            if (i == j) {
                try expectAbsent(&engine, name, deleted);
            } else {
                try expectValue(&engine, name, deleted, valueFor(&vb, 100 + j));
            }
        }
        try testing.expectEqual(@as(usize, keys + 1 - 1), try engine.dbsize(name));
    }
    // The source is untouched by all five.
    try expectFilled(&engine, main, keys);
}

// --- deleting branches ---------------------------------------------------------------

test "deleting branches in any order does not corrupt the others" {
    const orders = [_][4]usize{
        .{ 0, 1, 2, 3 },
        .{ 3, 2, 1, 0 },
        .{ 1, 3, 0, 2 },
        .{ 2, 0, 3, 1 },
    };
    const names = [4][]const u8{ main, "x", "y", "z" };
    const n = 300;

    for (orders) |order| {
        var engine = try Engine.init(testing.allocator);
        defer engine.deinit();

        try fill(&engine, main, n);
        try engine.createBranch("x", main);
        try engine.createBranch("y", "x"); // a chain: z <- y <- x <- main
        try engine.createBranch("z", "y");
        // Give each branch one private key so they all differ.
        var kb: [32]u8 = undefined;
        for (names) |name| {
            const private = std.fmt.bufPrint(&kb, "private:{s}", .{name}) catch unreachable;
            try engine.set(name, private, "mine");
        }

        var alive = [_]bool{ true, true, true, true };
        for (order) |victim| {
            try engine.deleteBranch(names[victim]);
            alive[victim] = false;

            // Every survivor still has the full shared data and its own private key,
            // and no other branch's private key.
            for (names, 0..) |name, i| {
                if (!alive[i]) {
                    try testing.expect(!engine.hasBranch(name));
                    continue;
                }
                for (0..n) |k| {
                    var vb: [32]u8 = undefined;
                    try expectValue(&engine, name, keyFor(&kb, k), valueFor(&vb, k));
                }
                for (names, 0..) |other, j| {
                    var pb: [48]u8 = undefined;
                    const private = std.fmt.bufPrint(&pb, "private:{s}", .{other}) catch unreachable;
                    if (i == j) {
                        try expectValue(&engine, name, private, "mine");
                    } else {
                        try expectAbsent(&engine, name, private);
                    }
                }
                try testing.expectEqual(@as(usize, n + 1), try engine.dbsize(name));
            }

            // Survivors stay writable after each deletion.
            for (names, 0..) |name, i| {
                if (!alive[i]) continue;
                try engine.set(name, "after-delete", name);
                try expectValue(&engine, name, "after-delete", name);
                _ = try engine.del(name, "after-delete");
            }
            // Reference counts and allocated bytes are exact after every deletion.
            try engine.checkIndex();
        }
        try testing.expectEqual(@as(usize, 0), engine.branchCount());
        try testing.expectEqual(@as(usize, 0), engine.index.stats.liveRootRefs());
        // With every branch gone nothing may be left allocated by the index.
        try testing.expectEqual(@as(usize, 0), engine.index.stats.liveBytes());
    }
}

// --- structural sharing ----------------------------------------------------------------

test "branches share structure: divergence costs paths, not datasets" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    const keys = 10_000;
    try fill(&engine, main, keys);
    // What a private copy of the whole dataset costs, counted exactly. Since freed
    // memory is returned, `liveBytes` is the real size of what the branches hold.
    const one_copy = (try engine.census()).liveBytes();
    try testing.expectEqual(one_copy, engine.index.stats.liveBytes());

    // 20 branches from one source: no index allocation at all.
    const branches = 20;
    var name_buf: [branches][8]u8 = undefined;
    var names: [branches][]const u8 = undefined;
    const before_branching = engine.index.stats;
    for (0..branches) |i| {
        names[i] = std.fmt.bufPrint(&name_buf[i], "b{d}", .{i}) catch unreachable;
        try engine.createBranch(names[i], main);
    }
    try testing.expectEqual(before_branching.allocs, engine.index.stats.allocs);
    try testing.expectEqual(before_branching.alloc_bytes, engine.index.stats.alloc_bytes);

    // One write on every branch costs 20 paths (measured: about 4 allocations and
    // 1 KB each), under 5% of what 20 full copies would cost.
    const before_writes = engine.index.stats;
    for (names) |name| try engine.set(name, "key:4242", name);
    const write_allocs = engine.index.stats.allocs - before_writes.allocs;
    const held_growth = engine.index.stats.liveBytes() - before_writes.liveBytes();
    try testing.expect(write_allocs <= branches * 16);
    try testing.expect(held_growth * 20 < branches * one_copy);

    // The writes diverged the branches without touching the source or each other.
    try expectValue(&engine, main, "key:4242", "val:4242");
    for (names) |name| try expectValue(&engine, name, "key:4242", name);
    try testing.expectEqual(@as(usize, keys), try engine.dbsize(main));
    try engine.checkIndex();
}

test "divergence costs a path per write, not a dataset per write" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    const keys = 10_000;
    try fill(&engine, main, keys);
    try engine.createBranch("dev", main);

    const writes = 100;
    const before = engine.index.stats;
    var kb: [32]u8 = undefined;
    for (0..writes) |i| try engine.set("dev", keyFor(&kb, i * 97), "x");
    const allocated = engine.index.stats.alloc_bytes - before.alloc_bytes;
    const held_growth = engine.index.stats.liveBytes() - before.liveBytes();

    // Each write allocates the shared suffix of one path (the tables from the first one
    // that `main` also holds, down) and an entry: about 180 B here, 1 KB before the
    // exclusive prefix stopped being copied. The bound is per write, so it does not
    // depend on the dataset size. Nothing is superseded and freed any more (everything
    // the writes replaced is still held by `main`, and the exclusive tables above are
    // changed in place), so what stays held equals what was allocated; `checkIndex`
    // below proves the live bytes are exactly what is reachable.
    try testing.expect(allocated <= writes * 1024);
    try testing.expect(held_growth <= allocated);
    try expectFilled(&engine, main, keys);
    try engine.checkIndex();
}

// --- seeded model-based test ---------------------------------------------------------

const model_slots = 6;
const key_space = 200;

const Model = struct {
    active: [model_slots]bool = @splat(false),
    data: [model_slots][key_space]?u32 = @splat(@splat(null)),
};

/// Slot 0 is the engine's default branch.
fn slotName(slot: usize) []const u8 {
    const names = [model_slots][]const u8{ main, "s1", "s2", "s3", "s4", "s5" };
    return names[slot];
}

fn verifyBranch(engine: *const Engine, slot: usize, model: *const Model) !void {
    const name = slotName(slot);
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    var present: usize = 0;
    for (model.data[slot], 0..) |expected, k| {
        const got = try engine.get(name, keyFor(&kb, k));
        if (expected) |v| {
            present += 1;
            try testing.expectEqualStrings(valueFor(&vb, v), got orelse return error.KeyMissing);
        } else {
            try testing.expect(got == null);
        }
    }
    try testing.expectEqual(present, try engine.dbsize(name));
}

fn verifyAll(engine: *const Engine, model: *const Model) !void {
    var active: usize = 0;
    for (0..model_slots) |slot| {
        try testing.expectEqual(model.active[slot], engine.hasBranch(slotName(slot)));
        if (model.active[slot]) {
            active += 1;
            try verifyBranch(engine, slot, model);
        }
    }
    try testing.expectEqual(active, engine.branchCount());
    try testing.expectEqual(active, engine.index.stats.liveRootRefs());
    // Reference counts match the references found, and nothing unreachable is allocated.
    try engine.checkIndex();
}

fn randomActiveSlot(rng: std.Random, model: *const Model) usize {
    while (true) {
        const slot = rng.uintLessThan(usize, model_slots);
        if (model.active[slot]) return slot;
    }
}

fn activeCount(model: *const Model) usize {
    var n: usize = 0;
    for (model.active) |a| n += @intFromBool(a);
    return n;
}

fn runModelTest(seed: u64, steps: usize) !void {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var model: Model = .{};
    model.active[0] = true;
    var counter: u32 = 0;
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;

    for (0..steps) |step| {
        const slot = randomActiveSlot(rng, &model);
        switch (rng.uintLessThan(u8, 100)) {
            0...54 => { // SET
                const k = rng.uintLessThan(usize, key_space);
                counter += 1;
                try engine.set(slotName(slot), keyFor(&kb, k), valueFor(&vb, counter));
                model.data[slot][k] = counter;
            },
            55...79 => { // DEL
                const k = rng.uintLessThan(usize, key_space);
                const existed = try engine.del(slotName(slot), keyFor(&kb, k));
                try testing.expectEqual(model.data[slot][k] != null, existed);
                model.data[slot][k] = null;
            },
            80...89 => { // CREATE BRANCH from `slot` into a random slot
                const target = rng.uintLessThan(usize, model_slots);
                if (model.active[target]) {
                    try testing.expectError(error.BranchAlreadyExists, engine.createBranch(slotName(target), slotName(slot)));
                } else {
                    try engine.createBranch(slotName(target), slotName(slot));
                    model.active[target] = true;
                    model.data[target] = model.data[slot]; // a plain copy: the reference semantics
                }
            },
            90...94 => { // DELETE BRANCH (keep at least one alive)
                if (activeCount(&model) > 1) {
                    try engine.deleteBranch(slotName(slot));
                    model.active[slot] = false;
                    model.data[slot] = @splat(null);
                }
            },
            else => try verifyBranch(&engine, slot, &model),
        }
        if (step % 500 == 499) try verifyAll(&engine, &model);
    }
    try verifyAll(&engine, &model);
}

test "model-based: random operations over several branches match a plain-copy model" {
    // Fixed seeds keep the test deterministic and reproducible.
    for ([_]u64{ 1, 2, 3, 0xC0FFEE, 0xDEADBEEF }) |seed| {
        runModelTest(seed, 8_000) catch |err| {
            std.debug.print("model-based test failed with seed {d}\n", .{seed});
            return err;
        };
    }
}
