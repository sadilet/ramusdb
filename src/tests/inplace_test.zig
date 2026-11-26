//! Correctness of in-place replacement on uniquely owned HAMT paths.
//!
//! Covers: exclusive updates hit the fast path; shared paths fall back to COW;
//! branch isolation; regain of exclusivity after deleting a sharing branch;
//! Index.set remains a pure snapshot API; allocation failure leaves the tree
//! unchanged; shutdown with multiple roots; a randomized multi-branch model check.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Engine = @import("../engine/engine.zig");
const index = @import("../engine/index.zig");

const Index = index.Index;
const Root = index.Root;
const main = Engine.default_branch;

fn keyFor(buf: []u8, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, "key:{d}", .{i}) catch unreachable;
}

fn valueFor(buf: []u8, v: usize) []const u8 {
    return std.fmt.bufPrint(buf, "val:{d}", .{v}) catch unreachable;
}

fn expectValue(engine: *const Engine, branch: []const u8, key: []const u8, expected: []const u8) !void {
    const got = (try engine.get(branch, key)) orelse return error.KeyMissing;
    try testing.expectEqualStrings(expected, got);
}

fn rootOf(engine: *const Engine, name: []const u8) Root {
    return engine.branches.get(name).?.root;
}

fn sameVersion(engine: *const Engine, a: []const u8, b: []const u8) bool {
    return Index.sameVersion(rootOf(engine, a), rootOf(engine, b));
}

// --- unit behaviour ----------------------------------------------------------------

test "exclusive overwrite uses in-place and allocates only the new entry" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "k", "old");
    const before = engine.index.stats;
    try engine.set(main, "k", "new");

    try expectValue(&engine, main, "k", "new");
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_updates - before.in_place_updates);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_fallbacks - before.in_place_fallbacks);
    // One entry allocation, one entry free; no tables.
    try testing.expectEqual(@as(usize, 1), engine.index.stats.allocs - before.allocs);
    try testing.expectEqual(@as(usize, 1), engine.index.stats.frees - before.frees);
    try testing.expectEqual(before.liveBytes(), engine.index.stats.liveBytes());
}

test "shared root falls back to COW and isolates the sibling branch" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "shared", "original");
    try engine.set(main, "other", "o");
    try engine.createBranch("dev", main);
    try testing.expect(sameVersion(&engine, main, "dev"));

    const before = engine.index.stats;
    try engine.set("dev", "shared", "changed");

    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_updates - before.in_place_updates);
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_fallbacks - before.in_place_fallbacks);
    // Path copy allocates more than one object.
    try testing.expect(engine.index.stats.allocs - before.allocs > 1);

    try expectValue(&engine, main, "shared", "original");
    try expectValue(&engine, "dev", "shared", "changed");
    try expectValue(&engine, main, "other", "o");
    try expectValue(&engine, "dev", "other", "o");
    try testing.expect(!sameVersion(&engine, main, "dev"));
}

test "after the sharing branch is deleted, exclusivity returns and in-place resumes" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "k", "v0");
    try engine.createBranch("snap", main);
    try engine.set(main, "k", "v1"); // COW (shared)
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_updates);

    try engine.deleteBranch("snap");
    // main now uniquely owns its path again.
    const before = engine.index.stats;
    try engine.set(main, "k", "v2");
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_updates - before.in_place_updates);
    try expectValue(&engine, main, "k", "v2");
}

test "insert of a new key on an exclusive path is in place; on a shared path it falls back" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "a", "1");
    var before = engine.index.stats;
    try engine.set(main, "b", "2");
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_updates - before.in_place_updates);
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_inserts - before.in_place_inserts);
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_fallbacks - before.in_place_fallbacks);
    try expectValue(&engine, main, "a", "1");
    try expectValue(&engine, main, "b", "2");

    // Shared root: the persistent path runs and counts as a fallback.
    try engine.createBranch("snap", main);
    before = engine.index.stats;
    try engine.set(main, "c", "3");
    try testing.expectEqual(@as(usize, 0), engine.index.stats.in_place_inserts - before.in_place_inserts);
    try testing.expectEqual(@as(usize, 1), engine.index.stats.in_place_fallbacks - before.in_place_fallbacks);
    try testing.expect(engine.index.get(rootOf(&engine, "snap"), "c") == null);
    try expectValue(&engine, main, "c", "3");
}

test "Index.set remains a pure snapshot API even when the root is uniquely owned" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    var r1 = idx.emptyRoot();
    defer idx.release(r1);
    const r1b = try idx.set(r1, "k", "old");
    idx.release(r1);
    r1 = r1b;

    const r2 = try idx.set(r1, "k", "new");
    defer idx.release(r2);
    try testing.expectEqualStrings("new", idx.get(r2, "k").?);
    // Borrowed input root is still the old snapshot (Index.set always path-copies).
    try testing.expectEqualStrings("old", idx.get(r1, "k").?);
    try testing.expectEqual(@as(usize, 0), idx.stats.in_place_updates);
}

test "tryUpdateInPlace on a uniquely owned root mutates that handle" {
    const idx = try Index.create(testing.allocator);
    defer idx.deinit();

    var root = idx.emptyRoot();
    defer idx.release(root);
    const next = try idx.set(root, "k", "old");
    idx.release(root);
    root = next;

    try testing.expectEqual(Index.InPlaceResult.done, try idx.tryUpdateInPlace(root, "k", "new"));
    try testing.expectEqualStrings("new", idx.get(root, "k").?);
    try testing.expectEqual(@as(usize, 1), idx.stats.in_place_updates);
}

test "parent write after fork does not affect the child; child write does not affect parent" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..200) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    try engine.createBranch("child", main);

    try engine.set(main, "key:7", "parent-new");
    try engine.set("child", "key:8", "child-new");
    try engine.set(main, "key:8", "parent-8");
    try engine.set("child", "key:7", "child-7");

    try expectValue(&engine, main, "key:7", "parent-new");
    try expectValue(&engine, main, "key:8", "parent-8");
    try expectValue(&engine, "child", "key:7", "child-7");
    try expectValue(&engine, "child", "key:8", "child-new");
    // Untouched keys still match.
    try expectValue(&engine, main, "key:9", "val:9");
    try expectValue(&engine, "child", "key:9", "val:9");
}

test "repeated updates on the same exclusive key stay in-place" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();

    try engine.set(main, "k", "0");
    const before = engine.index.stats;
    for (1..50) |i| {
        var vb: [16]u8 = undefined;
        try engine.set(main, "k", valueFor(&vb, i));
    }
    try testing.expectEqual(@as(usize, 49), engine.index.stats.in_place_updates - before.in_place_updates);
    try testing.expectEqual(@as(usize, 49), engine.index.stats.allocs - before.allocs);
    try expectValue(&engine, main, "k", "val:49");
}

test "in-place allocation failure leaves the tree unchanged" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var engine = try Engine.init(failing.allocator());
    defer engine.deinit();

    try engine.set(main, "k", "old");
    try engine.set(main, "other", "o");
    const live = engine.index.stats.liveBytes();
    const updates = engine.index.stats.in_place_updates;

    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, engine.set(main, "k", "new"));

    try testing.expectEqual(live, engine.index.stats.liveBytes());
    try testing.expectEqual(updates, engine.index.stats.in_place_updates);
    try expectValue(&engine, main, "k", "old");
    try expectValue(&engine, main, "other", "o");
}

test "shutdown with multiple roots frees everything" {
    var engine = try Engine.init(testing.allocator);
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    for (0..100) |i| try engine.set(main, keyFor(&kb, i), valueFor(&vb, i));
    try engine.createBranch("a", main);
    try engine.createBranch("b", main);
    try engine.set("a", "key:1", "a-new");
    try engine.set("b", "key:2", "b-new");
    try engine.set(main, "key:3", "main-new");
    try engine.checkIndex();
    // deinit must release every root without leak asserts firing.
    engine.deinit();
}

// --- randomized multi-branch model -------------------------------------------------

const n_branches = 4;
const branch_names = [n_branches][]const u8{ "main", "b1", "b2", "b3" };

const Model = struct {
    maps: [n_branches]std.StringHashMapUnmanaged([]u8) = @splat(.{}),
    alive: [n_branches]bool = .{ true, false, false, false },
    gpa: Allocator,

    fn deinit(self: *Model) void {
        for (&self.maps, self.alive) |*m, a| {
            if (!a) continue;
            var it = m.iterator();
            while (it.next()) |e| {
                self.gpa.free(e.key_ptr.*);
                self.gpa.free(e.value_ptr.*);
            }
            m.deinit(self.gpa);
        }
    }

    fn idxOf(name: []const u8) usize {
        for (branch_names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
        unreachable;
    }

    fn set(self: *Model, branch: []const u8, key: []const u8, value: []const u8) !void {
        const i = idxOf(branch);
        const gop = try self.maps[i].getOrPut(self.gpa, key);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.gpa.dupe(u8, key);
            gop.value_ptr.* = try self.gpa.dupe(u8, value);
        } else {
            self.gpa.free(gop.value_ptr.*);
            gop.value_ptr.* = try self.gpa.dupe(u8, value);
        }
    }

    fn del(self: *Model, branch: []const u8, key: []const u8) bool {
        const i = idxOf(branch);
        const removed = self.maps[i].fetchRemove(key) orelse return false;
        self.gpa.free(removed.key);
        self.gpa.free(removed.value);
        return true;
    }

    fn fork(self: *Model, name: []const u8, from: []const u8) !void {
        const di = idxOf(name);
        const si = idxOf(from);
        std.debug.assert(!self.alive[di]);
        std.debug.assert(self.alive[si]);
        var it = self.maps[si].iterator();
        while (it.next()) |e| {
            const k = try self.gpa.dupe(u8, e.key_ptr.*);
            errdefer self.gpa.free(k);
            const v = try self.gpa.dupe(u8, e.value_ptr.*);
            try self.maps[di].put(self.gpa, k, v);
        }
        self.alive[di] = true;
    }

    fn drop(self: *Model, name: []const u8) void {
        const i = idxOf(name);
        std.debug.assert(self.alive[i]);
        std.debug.assert(i != 0); // never drop main in this model
        var it = self.maps[i].iterator();
        while (it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            self.gpa.free(e.value_ptr.*);
        }
        self.maps[i].deinit(self.gpa);
        self.maps[i] = .{};
        self.alive[i] = false;
    }

    fn check(self: *const Model, engine: *const Engine) !void {
        var roots: [n_branches]Root = undefined;
        var n_roots: usize = 0;
        for (branch_names, self.alive, &self.maps) |name, a, *m| {
            if (!a) {
                try testing.expect(!engine.hasBranch(name));
                continue;
            }
            try testing.expect(engine.hasBranch(name));
            roots[n_roots] = rootOf(engine, name);
            n_roots += 1;
            try testing.expectEqual(m.count(), try engine.dbsize(name));
            var it = m.iterator();
            while (it.next()) |e| {
                const got = (try engine.get(name, e.key_ptr.*)) orelse return error.ModelKeyMissing;
                try testing.expectEqualStrings(e.value_ptr.*, got);
            }
        }
        try engine.index.checkRefcounts(roots[0..n_roots]);
    }
};

fn liveBranches(model: *const Model, buf: *[n_branches]usize) []usize {
    var n: usize = 0;
    for (model.alive, 0..) |a, i| {
        if (a) {
            buf[n] = i;
            n += 1;
        }
    }
    return buf[0..n];
}

fn deadBranches(model: *const Model, buf: *[n_branches]usize) []usize {
    var n: usize = 0;
    for (model.alive, 0..) |a, i| {
        if (!a) {
            buf[n] = i;
            n += 1;
        }
    }
    return buf[0..n];
}

fn runModel(seed: u64, ops: usize) !void {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var model: Model = .{ .gpa = testing.allocator };
    defer model.deinit();

    var rng = std.Random.DefaultPrng.init(seed);
    const random = rng.random();
    var kb: [32]u8 = undefined;
    var vb: [32]u8 = undefined;
    var live_buf: [n_branches]usize = undefined;
    var dead_buf: [n_branches]usize = undefined;

    // Seed main with a few keys so updates have something to hit.
    for (0..32) |i| {
        const k = keyFor(&kb, i);
        const v = valueFor(&vb, i);
        try engine.set(main, k, v);
        try model.set(main, k, v);
    }

    for (0..ops) |_| {
        const live = liveBranches(&model, &live_buf);
        const dead = deadBranches(&model, &dead_buf);
        const roll = random.intRangeLessThan(u8, 0, 100);

        if (roll < 55) {
            // SET on a random live branch (mix of new and existing keys).
            const bi = live[random.intRangeLessThan(usize, 0, live.len)];
            const key_id = random.intRangeLessThan(usize, 0, 64);
            const val_id = random.int(u32);
            const k = keyFor(&kb, key_id);
            const v = valueFor(&vb, val_id);
            try engine.set(branch_names[bi], k, v);
            try model.set(branch_names[bi], k, v);
        } else if (roll < 70) {
            const bi = live[random.intRangeLessThan(usize, 0, live.len)];
            const key_id = random.intRangeLessThan(usize, 0, 64);
            const k = keyFor(&kb, key_id);
            const eng = try engine.del(branch_names[bi], k);
            const mod = model.del(branch_names[bi], k);
            try testing.expectEqual(mod, eng);
        } else if (roll < 85 and dead.len > 0) {
            const di = dead[random.intRangeLessThan(usize, 0, dead.len)];
            const si = live[random.intRangeLessThan(usize, 0, live.len)];
            try engine.createBranch(branch_names[di], branch_names[si]);
            try model.fork(branch_names[di], branch_names[si]);
        } else if (roll < 95 and live.len > 1) {
            // Delete a non-main live branch.
            var candidates: [n_branches]usize = undefined;
            var nc: usize = 0;
            for (live) |i| {
                if (i != 0) {
                    candidates[nc] = i;
                    nc += 1;
                }
            }
            if (nc > 0) {
                const di = candidates[random.intRangeLessThan(usize, 0, nc)];
                try engine.deleteBranch(branch_names[di]);
                model.drop(branch_names[di]);
            }
        } else {
            // No-op compare / EXISTS-style probe.
            const bi = live[random.intRangeLessThan(usize, 0, live.len)];
            const key_id = random.intRangeLessThan(usize, 0, 64);
            const k = keyFor(&kb, key_id);
            const eng = try engine.get(branch_names[bi], k);
            const mod = model.maps[bi].get(k);
            if (mod) |mv| {
                try testing.expectEqualStrings(mv, eng.?);
            } else {
                try testing.expect(eng == null);
            }
        }

        if (random.intRangeLessThan(u8, 0, 20) == 0) try model.check(&engine);
    }
    try model.check(&engine);
    // Both paths must have been exercised in a long run.
    try testing.expect(engine.index.stats.in_place_updates > 0);
    try testing.expect(engine.index.stats.in_place_fallbacks > 0);
}

test "randomized multi-branch model (seed 1)" {
    try runModel(1, 4_000);
}

test "randomized multi-branch model (seed 2)" {
    try runModel(2, 4_000);
}

test "randomized multi-branch model (seed 3)" {
    try runModel(0xC0FFEE, 4_000);
}

test "randomized multi-branch model (seed 4, longer)" {
    try runModel(42, 12_000);
}
