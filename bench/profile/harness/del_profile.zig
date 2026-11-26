//! DEL-cost investigation harness (investigation only; not part of the product).
//! Stable-size methodology: each timed DEL-hit rep deletes a fixed distinct 10% of keys,
//! then re-inserts only those keys so depth/fan-out stay comparable across reps.
//! Build, run, before/after: bench/profile/index_bench.sh (module `engine` only).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Engine = @import("engine");

const key_len = 16;
const value_len = 64;
const main_branch = Engine.default_branch;
const reps = 7;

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

const StatsSnap = struct {
    allocs: usize,
    frees: usize,
    bytes: usize,
    freed: usize,
};

fn snapEngine(engine: *const Engine) StatsSnap {
    const s = engine.index.stats;
    return .{ .allocs = s.allocs, .frees = s.frees, .bytes = s.alloc_bytes, .freed = s.freed_bytes };
}

/// In-place DEL counters (all zero on trees that predate `tryDeleteInPlace`).
const IpSnap = struct { hit: usize = 0, miss: usize = 0, fallback: usize = 0 };

fn snapIp(engine: *const Engine) IpSnap {
    const S = @TypeOf(engine.index.stats);
    if (!@hasField(S, "in_place_deletes")) return .{};
    const s = engine.index.stats;
    return .{ .hit = s.in_place_deletes, .miss = s.in_place_delete_misses, .fallback = s.in_place_delete_fallbacks };
}

fn ipText(buf: []u8, a: IpSnap, b: IpSnap) []const u8 {
    return std.fmt.bufPrint(buf, "  inplace hit {d} miss {d} fallback {d}", .{ b.hit - a.hit, b.miss - a.miss, b.fallback - a.fallback }) catch "";
}

fn snapIdx(idx: anytype) StatsSnap {
    const s = idx.stats;
    return .{ .allocs = s.allocs, .frees = s.frees, .bytes = s.alloc_bytes, .freed = s.freed_bytes };
}

fn printLine(out: *Io.Writer, label: []const u8, samples: []f64, ops: usize, before: StatsSnap, after: StatsSnap, extra: []const u8) !void {
    const lo = std.mem.min(f64, samples);
    const hi = std.mem.max(f64, samples);
    const med = median(samples);
    const total_ops = @as(f64, @floatFromInt(ops));
    const allocs = @as(f64, @floatFromInt(after.allocs - before.allocs)) / total_ops;
    const frees = @as(f64, @floatFromInt(after.frees - before.frees)) / total_ops;
    const bytes = @as(f64, @floatFromInt(after.bytes - before.bytes)) / total_ops;
    const freed = @as(f64, @floatFromInt(after.freed - before.freed)) / total_ops;
    try out.print("  {s:<52} {d:>7.1} ns/op (min {d:.1}, max {d:.1})  allocs {d:.3}  frees {d:.3}  bytes {d:.1}  freed {d:.1}{s}\n", .{
        label, med, lo, hi, allocs, frees, bytes, freed, extra,
    });
}

fn keySlice(keys: []const u8, i: usize) []const u8 {
    return keys[i * key_len ..][0..key_len];
}

pub fn main(init: std.process.Init) !void {
    var buf: [8192]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), init.io, &buf);
    const out = &fw.interface;
    defer out.flush() catch {};

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const n: usize = if (args.len > 1) try std.fmt.parseInt(usize, args[1], 10) else 100_000;
    // Distinct keys deleted per DEL-hit rep: 10% of n (matches prior instrumented harness).
    const d: usize = @max(n / 10, 1);
    const probe: usize = @min(n, 100_000); // GET/UPDATE/miss probe size

    try out.print("# del_profile n={d} del_batch={d} probe={d} optimize={s} reps={d}\n", .{ n, d, probe, @tagName(builtin.mode), reps });
    try out.print("# methodology: DEL-hit reps delete {d} distinct keys (every 10th), then re-SET only those keys\n", .{d});
    try out.print("# keys={d}B values={d}B; median of {d}; alloc counters cover measured ops only (no warm in counters)\n\n", .{ key_len, value_len, reps });

    const keys = try std.heap.page_allocator.alloc(u8, n * key_len);
    defer std.heap.page_allocator.free(keys);
    for (0..n) |i| makeKey(keys[i * key_len ..][0..key_len], i);

    // Distinct delete targets: key ids 0,10,20,...
    const del_ids = try std.heap.page_allocator.alloc(usize, d);
    defer std.heap.page_allocator.free(del_ids);
    for (del_ids, 0..) |*id, i| id.* = i * 10;

    const probe_order = try std.heap.page_allocator.alloc(u32, probe);
    defer std.heap.page_allocator.free(probe_order);
    var rng: Rng = .{ .s = 0xD1B54A32D192ED03 };
    for (probe_order) |*o| o.* = @intCast(rng.below(n));

    const value: [value_len]u8 = @splat('v');
    var kb: [key_len]u8 = undefined;

    var engine = try Engine.init(init.gpa);
    defer engine.deinit();
    for (0..n) |i| try engine.set(main_branch, keySlice(keys, i), &value);

    // --- context: exclusive UPDATE / GET / DEL miss ---------------------------------
    {
        var samples: [reps]f64 = undefined;
        for (probe_order) |i| try engine.set(main_branch, keySlice(keys, i), &value);
        const before = snapEngine(&engine);
        for (&samples) |*s| {
            const t0 = Io.Timestamp.now(init.io, .awake);
            for (probe_order) |i| try engine.set(main_branch, keySlice(keys, i), &value);
            const t1 = Io.Timestamp.now(init.io, .awake);
            s.* = nsBetween(t0, t1) / @as(f64, @floatFromInt(probe));
        }
        try printLine(out, "UPDATE existing (Engine.set, exclusive)", &samples, (reps) * probe, before, snapEngine(&engine), "");
    }
    {
        var samples: [reps]f64 = undefined;
        var sink: usize = 0;
        for (probe_order) |i| sink +%= (try engine.get(main_branch, keySlice(keys, i))).?.len;
        const before = snapEngine(&engine);
        for (&samples) |*s| {
            const t0 = Io.Timestamp.now(init.io, .awake);
            for (probe_order) |i| sink +%= (try engine.get(main_branch, keySlice(keys, i))).?.len;
            const t1 = Io.Timestamp.now(init.io, .awake);
            s.* = nsBetween(t0, t1) / @as(f64, @floatFromInt(probe));
        }
        std.mem.doNotOptimizeAway(sink);
        try printLine(out, "GET existing (Engine.get)", &samples, reps * probe, before, snapEngine(&engine), "");
    }
    {
        var samples: [reps]f64 = undefined;
        var sink: usize = 0;
        for (probe_order) |i| {
            makeKey(&kb, n + i);
            sink +%= @intFromBool(try engine.del(main_branch, &kb));
        }
        const before = snapEngine(&engine);
        const ip0 = snapIp(&engine);
        for (&samples) |*s| {
            const t0 = Io.Timestamp.now(init.io, .awake);
            for (probe_order) |i| {
                makeKey(&kb, n + i);
                sink +%= @intFromBool(try engine.del(main_branch, &kb));
            }
            const t1 = Io.Timestamp.now(init.io, .awake);
            s.* = nsBetween(t0, t1) / @as(f64, @floatFromInt(probe));
        }
        std.mem.doNotOptimizeAway(sink);
        var tb: [96]u8 = undefined;
        try printLine(out, "DEL miss (Engine.del)", &samples, reps * probe, before, snapEngine(&engine), ipText(&tb, ip0, snapIp(&engine)));
    }

    // --- DEL hit exclusive: stable size ---------------------------------------------
    {
        // warm
        for (del_ids) |id| _ = try engine.del(main_branch, keySlice(keys, id));
        for (del_ids) |id| try engine.set(main_branch, keySlice(keys, id), &value);

        var samples: [reps]f64 = undefined;
        for (&samples) |*s| {
            const t0 = Io.Timestamp.now(init.io, .awake);
            for (del_ids) |id| _ = try engine.del(main_branch, keySlice(keys, id));
            const t1 = Io.Timestamp.now(init.io, .awake);
            s.* = nsBetween(t0, t1) / @as(f64, @floatFromInt(d));
            // restore only deleted keys (not timed)
            for (del_ids) |id| try engine.set(main_branch, keySlice(keys, id), &value);
        }
        const lo = std.mem.min(f64, &samples);
        const hi = std.mem.max(f64, &samples);
        try out.print("  {s:<52} {d:>7.1} ns/op (min {d:.1}, max {d:.1})  [timing only; see alloc window]\n", .{
            "DEL hit exclusive (Engine.del, 10% batch)", median(&samples), lo, hi,
        });
    }
    {
        for (del_ids) |id| try engine.set(main_branch, keySlice(keys, id), &value);
        const before = snapEngine(&engine);
        const ip0 = snapIp(&engine);
        const t0 = Io.Timestamp.now(init.io, .awake);
        for (del_ids) |id| _ = try engine.del(main_branch, keySlice(keys, id));
        const t1 = Io.Timestamp.now(init.io, .awake);
        const after = snapEngine(&engine);
        var tb: [96]u8 = undefined;
        try out.print("  {s:<52} {d:>7.1} ns/op (single batch)          allocs {d:.3}  frees {d:.3}  bytes {d:.1}  freed {d:.1}{s}\n", .{
            "DEL hit exclusive alloc window",
            nsBetween(t0, t1) / @as(f64, @floatFromInt(d)),
            @as(f64, @floatFromInt(after.allocs - before.allocs)) / @as(f64, @floatFromInt(d)),
            @as(f64, @floatFromInt(after.frees - before.frees)) / @as(f64, @floatFromInt(d)),
            @as(f64, @floatFromInt(after.bytes - before.bytes)) / @as(f64, @floatFromInt(d)),
            @as(f64, @floatFromInt(after.freed - before.freed)) / @as(f64, @floatFromInt(d)),
            ipText(&tb, ip0, snapIp(&engine)),
        });
        for (del_ids) |id| try engine.set(main_branch, keySlice(keys, id), &value);
    }

    // --- Index.delete + release (exclusive) ----------------------------------------
    {
        const idx = engine.index;
        var root = idx.emptyRoot();
        defer idx.release(root);
        for (0..n) |i| {
            const nr = try idx.set(root, keySlice(keys, i), &value);
            idx.release(root);
            root = nr;
        }
        for (del_ids) |id| {
            const nr = try idx.delete(root, keySlice(keys, id));
            idx.release(root);
            root = nr;
        }
        for (del_ids) |id| {
            const nr = try idx.set(root, keySlice(keys, id), &value);
            idx.release(root);
            root = nr;
        }

        var samples: [reps]f64 = undefined;
        for (&samples) |*s| {
            const t0 = Io.Timestamp.now(init.io, .awake);
            for (del_ids) |id| {
                const nr = try idx.delete(root, keySlice(keys, id));
                idx.release(root);
                root = nr;
            }
            const t1 = Io.Timestamp.now(init.io, .awake);
            s.* = nsBetween(t0, t1) / @as(f64, @floatFromInt(d));
            for (del_ids) |id| {
                const nr = try idx.set(root, keySlice(keys, id), &value);
                idx.release(root);
                root = nr;
            }
        }
        const lo = std.mem.min(f64, &samples);
        const hi = std.mem.max(f64, &samples);
        try out.print("  {s:<52} {d:>7.1} ns/op (min {d:.1}, max {d:.1})\n", .{
            "DEL hit exclusive (Index.delete+release)", median(&samples), lo, hi,
        });

        // alloc window
        const before = snapIdx(idx);
        for (del_ids) |id| {
            const nr = try idx.delete(root, keySlice(keys, id));
            idx.release(root);
            root = nr;
        }
        const after = snapIdx(idx);
        try out.print("  {s:<52} allocs {d:.3}  frees {d:.3}  bytes {d:.1}  freed {d:.1}\n", .{
            "DEL hit Index alloc window",
            @as(f64, @floatFromInt(after.allocs - before.allocs)) / @as(f64, @floatFromInt(d)),
            @as(f64, @floatFromInt(after.frees - before.frees)) / @as(f64, @floatFromInt(d)),
            @as(f64, @floatFromInt(after.bytes - before.bytes)) / @as(f64, @floatFromInt(d)),
            @as(f64, @floatFromInt(after.freed - before.freed)) / @as(f64, @floatFromInt(d)),
        });
        for (del_ids) |id| {
            const nr = try idx.set(root, keySlice(keys, id), &value);
            idx.release(root);
            root = nr;
        }
    }

    // --- lower bound for an ownership-aware exclusive DEL ---------------------------
    // What a fast path would still pay at minimum: the lookup, ONE new small table
    // (the leaf-holding table minus a slot, ~5 slots = 48 B) with a short memcpy, and
    // freeing the old table and the removed entry. Modelled with the same allocator as
    // 4 allocator calls per op (2 allocs + 2 frees of the previous ones): about one
    // alloc more than the real fast path would do, i.e. slightly pessimistic.
    {
        var samples: [reps]f64 = undefined;
        var prev_t: ?[]align(8) u8 = null;
        var prev_e: ?[]align(8) u8 = null;
        var sink: usize = 0;
        for (0..reps + 1) |rep| {
            const t0 = Io.Timestamp.now(init.io, .awake);
            for (del_ids) |id| {
                const v = (try engine.get(main_branch, keySlice(keys, id))).?;
                sink +%= v.len;
                const t = try init.gpa.alignedAlloc(u8, .@"8", 48);
                @memcpy(t[0..40], v[0..40]);
                const e = try init.gpa.alignedAlloc(u8, .@"8", 12 + key_len + value_len);
                e[0] = v[0];
                if (prev_t) |p| init.gpa.free(p);
                if (prev_e) |p| init.gpa.free(p);
                prev_t = t;
                prev_e = e;
            }
            const t1 = Io.Timestamp.now(init.io, .awake);
            if (rep > 0) samples[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(d));
        }
        if (prev_t) |p| init.gpa.free(p);
        if (prev_e) |p| init.gpa.free(p);
        std.mem.doNotOptimizeAway(sink);
        try out.print("  {s:<52} {d:>7.1} ns/op (min {d:.1}, max {d:.1})\n", .{ "LOWER BOUND exclusive DEL (get + 1 table + entry alloc/free)", median(&samples), std.mem.min(f64, &samples), std.mem.max(f64, &samples) });
    }

    // --- cost split: build new path vs release old path ---------------------------
    // Phase 1 runs Index.delete for the whole batch WITHOUT releasing the old roots (old
    // paths stay alive, so nothing is freed and the allocator cannot reuse blocks).
    // Phase 2 then releases the old roots in order (the same frees the inline loop does).
    // Approximate: cache/allocator behaviour differs from the inline loop; compare the SUM
    // against the inline number, not each part in isolation.
    {
        const idx = engine.index;
        var base = idx.emptyRoot();
        for (0..n) |i| {
            const nr = try idx.set(base, keySlice(keys, i), &value);
            idx.release(base);
            base = nr;
        }
        const roots = try init.gpa.alloc(@TypeOf(base), d + 1);
        defer init.gpa.free(roots);

        var build_s: [reps]f64 = undefined;
        var rel_s: [reps]f64 = undefined;
        for (0..reps + 1) |rep| { // rep 0 = warm-up
            roots[0] = base;
            const t0 = Io.Timestamp.now(init.io, .awake);
            for (del_ids, 0..) |id, i| roots[i + 1] = try idx.delete(roots[i], keySlice(keys, id));
            const t1 = Io.Timestamp.now(init.io, .awake);
            for (0..d) |i| idx.release(roots[i]); // roots[0] == base's reference
            const t2 = Io.Timestamp.now(init.io, .awake);
            if (rep > 0) {
                build_s[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(d));
                rel_s[rep - 1] = nsBetween(t1, t2) / @as(f64, @floatFromInt(d));
            }
            // roots[d] is the tree without the batch; put the batch back for the next rep.
            var cur = roots[d];
            for (del_ids) |id| {
                const nr = try idx.set(cur, keySlice(keys, id), &value);
                idx.release(cur);
                cur = nr;
            }
            base = cur;
        }
        idx.release(base);
        try out.print("  {s:<52} {d:>7.1} ns/op (min {d:.1}, max {d:.1})\n", .{ "SPLIT: Index.delete only (old roots kept alive)", median(&build_s), std.mem.min(f64, &build_s), std.mem.max(f64, &build_s) });
        try out.print("  {s:<52} {d:>7.1} ns/op (min {d:.1}, max {d:.1})\n", .{ "SPLIT: release of the superseded roots (frees)", median(&rel_s), std.mem.min(f64, &rel_s), std.mem.max(f64, &rel_s) });
    }

    // --- shared root, first DEL on each of B fresh forks, timed as a batch ----------
    // B branches are created from main (all share main's root), then ONE DEL is issued on
    // each, timing only the DEL loop. Every DEL therefore sees a fully shared path (root
    // refs == B+1). Branch creation / deletion are outside the timed region.
    {
        for (del_ids) |id| try engine.set(main_branch, keySlice(keys, id), &value);
        // Same number of distinct keys as the exclusive batch, so cache footprint is comparable.
        const nb: usize = d;
        const names = try init.gpa.alloc([16]u8, nb);
        defer init.gpa.free(names);
        const name_slices = try init.gpa.alloc([]const u8, nb);
        defer init.gpa.free(name_slices);
        for (names, 0..) |*nm, i| {
            const s = std.fmt.bufPrint(nm, "f{d}", .{i}) catch unreachable;
            name_slices[i] = s;
        }

        var del_s: [reps]f64 = undefined;
        var drop_s: [reps]f64 = undefined;
        var a: StatsSnap = undefined;
        var b: StatsSnap = undefined;
        var ia: IpSnap = undefined;
        var ib: IpSnap = undefined;
        for (0..reps + 1) |rep| {
            for (name_slices) |nm| try engine.createBranch(nm, main_branch);
            a = snapEngine(&engine);
            ia = snapIp(&engine);
            const t0 = Io.Timestamp.now(init.io, .awake);
            for (name_slices, 0..) |nm, i| _ = try engine.del(nm, keySlice(keys, del_ids[i]));
            const t1 = Io.Timestamp.now(init.io, .awake);
            b = snapEngine(&engine);
            ib = snapIp(&engine);
            for (name_slices) |nm| try engine.deleteBranch(nm);
            const t2 = Io.Timestamp.now(init.io, .awake);
            if (rep > 0) {
                del_s[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(nb));
                drop_s[rep - 1] = nsBetween(t1, t2) / @as(f64, @floatFromInt(nb));
            }
        }
        const nbf: f64 = @floatFromInt(nb);
        var tb: [96]u8 = undefined;
        try out.print("  {s:<52} {d:>7.1} ns/op (min {d:.1}, max {d:.1})  allocs {d:.3}  frees {d:.3}  bytes {d:.1}  freed {d:.1}  [B={d} forks, 1 DEL each]{s}\n", .{
            "DEL hit, fully shared root (first DEL per fork)",
            median(&del_s),
            std.mem.min(f64, &del_s),
            std.mem.max(f64, &del_s),
            @as(f64, @floatFromInt(b.allocs - a.allocs)) / nbf,
            @as(f64, @floatFromInt(b.frees - a.frees)) / nbf,
            @as(f64, @floatFromInt(b.bytes - a.bytes)) / nbf,
            @as(f64, @floatFromInt(b.freed - a.freed)) / nbf,
            nb,
            ipText(&tb, ia, ib),
        });
        try out.print("  {s:<52} {d:>7.1} ns/op (min {d:.1}, max {d:.1})  [deleteBranch of a fork with 1 private path]\n", .{ "    (for reference) deleteBranch per fork", median(&drop_s), std.mem.min(f64, &drop_s), std.mem.max(f64, &drop_s) });
    }

    // --- shared, sustained: one fork receives the whole 10% batch -------------------
    // Top tables become private to the fork after a few DELs; lower tables stay shared
    // with main. Frees only cover what the fork exclusively owned. Models "a branch that
    // diverges from main by deleting many keys".
    {
        for (del_ids) |id| try engine.set(main_branch, keySlice(keys, id), &value);
        var s: [reps]f64 = undefined;
        var a: StatsSnap = undefined;
        var b: StatsSnap = undefined;
        var ia: IpSnap = undefined;
        var ib: IpSnap = undefined;
        for (0..reps + 1) |rep| {
            try engine.createBranch("fork", main_branch);
            a = snapEngine(&engine);
            ia = snapIp(&engine);
            const t0 = Io.Timestamp.now(init.io, .awake);
            for (del_ids) |id| _ = try engine.del("fork", keySlice(keys, id));
            const t1 = Io.Timestamp.now(init.io, .awake);
            b = snapEngine(&engine);
            ib = snapIp(&engine);
            try engine.deleteBranch("fork");
            if (rep > 0) s[rep - 1] = nsBetween(t0, t1) / @as(f64, @floatFromInt(d));
        }
        const df: f64 = @floatFromInt(d);
        var tb: [96]u8 = undefined;
        try out.print("  {s:<52} {d:>7.1} ns/op (min {d:.1}, max {d:.1})  allocs {d:.3}  frees {d:.3}  bytes {d:.1}  freed {d:.1}{s}\n", .{
            "DEL hit, sustained on a fork (10% batch)",
            median(&s),
            std.mem.min(f64, &s),
            std.mem.max(f64, &s),
            @as(f64, @floatFromInt(b.allocs - a.allocs)) / df,
            @as(f64, @floatFromInt(b.frees - a.frees)) / df,
            @as(f64, @floatFromInt(b.bytes - a.bytes)) / df,
            @as(f64, @floatFromInt(b.freed - a.freed)) / df,
            ipText(&tb, ia, ib),
        });
    }

    // --- repeated delete of the same key (delete + reinsert loop) ------------------
    {
        const k0 = keySlice(keys, 0);
        try engine.set(main_branch, k0, &value);
        const loops = probe;
        var samples: [reps]f64 = undefined;
        for (0..loops) |_| {
            _ = try engine.del(main_branch, k0);
            try engine.set(main_branch, k0, &value);
        }
        const before = snapEngine(&engine);
        for (&samples) |*s| {
            const t0 = Io.Timestamp.now(init.io, .awake);
            for (0..loops) |_| {
                _ = try engine.del(main_branch, k0);
                try engine.set(main_branch, k0, &value);
            }
            const t1 = Io.Timestamp.now(init.io, .awake);
            s.* = nsBetween(t0, t1) / @as(f64, @floatFromInt(loops));
        }
        // This mixes DEL+SET; report timing of the pair, and a DEL-only note.
        try printLine(out, "DEL+reSET same key pair (exclusive)", &samples, reps * loops, before, snapEngine(&engine), "  [pair cost]");
    }

    // --- drain: every key once, scrambled order, fresh engine ----------------------
    // The shape of the server DEL workload (rbench --workload del): a single exclusive
    // branch, every key deleted once in scrambled order, so the tree shrinks to empty.
    // One timed pass per process (the tree cannot be drained twice).
    {
        var e2 = try Engine.init(init.gpa);
        defer e2.deinit();
        for (0..n) |i| try e2.set(main_branch, keySlice(keys, i), &value);
        const order = try std.heap.page_allocator.alloc(u32, n);
        defer std.heap.page_allocator.free(order);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        var r2: Rng = .{ .s = 0x9E3779B97F4A7C15 };
        var i: usize = n;
        while (i > 1) : (i -= 1) std.mem.swap(u32, &order[i - 1], &order[r2.below(i)]);

        const before = snapEngine(&e2);
        const ip0 = snapIp(&e2);
        const t0 = Io.Timestamp.now(init.io, .awake);
        var removed: usize = 0;
        for (order) |id| removed += @intFromBool(try e2.del(main_branch, keySlice(keys, id)));
        const t1 = Io.Timestamp.now(init.io, .awake);
        var samples = [1]f64{nsBetween(t0, t1) / @as(f64, @floatFromInt(n))};
        var tb: [96]u8 = undefined;
        try printLine(out, "DEL drain (all keys, shrinking tree)", &samples, n, before, snapEngine(&e2), ipText(&tb, ip0, snapIp(&e2)));
        try out.print("  drain removed {d} of {d}, dbsize after {d}, liveBytes after {d}\n", .{ removed, n, try e2.dbsize(main_branch), e2.index.stats.liveBytes() });
    }

    try out.print("\n# done liveBytes={d} dbsize={d}\n", .{ engine.index.stats.liveBytes(), try engine.dbsize(main_branch) });
}
