//! Memory and sharing measurements. Run with `zig build memreport`; the byte counts do
//! not depend on the optimization mode (use `zig build bench` for timings).
//!
//! All sizes are requested bytes, the same measure `Index.Stats` uses. Because the index
//! frees what nothing references any more, `liveBytes` (a counter) equals the bytes
//! reachable from the branches (a walk); every table below cross-checks the two.

const std = @import("std");
const Io = std.Io;
const Engine = @import("engine/engine.zig");

const main_branch = Engine.default_branch;
const payload = "0123456789abcdef"; // a 16-byte value

fn kib(bytes: usize) f64 {
    return @as(f64, @floatFromInt(bytes)) / 1024.0;
}

fn mib(bytes: usize) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
}

fn ratio(a: usize, b: usize) f64 {
    return @as(f64, @floatFromInt(a)) / @as(f64, @floatFromInt(b));
}

fn fill(engine: *Engine, branch: []const u8, n: usize) !usize {
    var kb: [32]u8 = undefined;
    var payload_bytes: usize = 0;
    for (0..n) |i| {
        const key = std.fmt.bufPrint(&kb, "key:{d}", .{i}) catch unreachable;
        try engine.set(branch, key, payload);
        payload_bytes += key.len + payload.len;
    }
    return payload_bytes;
}

/// The counter and the walk must agree; anything else is a bug (or a leak).
fn crossCheck(engine: *const Engine) !void {
    const walked = (try engine.census()).liveBytes();
    if (walked != engine.index.stats.liveBytes()) return error.CounterAndWalkDisagree;
    try engine.checkIndex();
}

pub fn main(init: std.process.Init) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const out = &stdout_file_writer.interface;
    const gpa = init.gpa;

    try out.print("RamusDB memory report (16-byte values, keys \"key:N\")\n\n", .{});

    // 1. Cost of one dataset ----------------------------------------------------
    try out.print("1. One branch, N keys written once\n", .{});
    try out.print("{s:>9} {s:>10} {s:>9} {s:>9} {s:>9} {s:>12} {s:>14} {s:>13}\n", .{
        "N", "live KiB", "live B/k", "data B/k", "overhead", "live allocs", "allocated KiB", "freed KiB",
    });
    for ([_]usize{ 1_000, 10_000, 100_000 }) |n| {
        var engine = try Engine.init(gpa);
        defer engine.deinit();
        const data_bytes = try fill(&engine, main_branch, n);
        try crossCheck(&engine);
        const stats = engine.index.stats;
        try out.print("{d:>9} {d:>10.1} {d:>9.1} {d:>9.1} {d:>8.2}x {d:>12} {d:>14.1} {d:>13.1}\n", .{
            n,
            kib(stats.liveBytes()),
            ratio(stats.liveBytes(), n),
            ratio(data_bytes, n),
            ratio(stats.liveBytes(), data_bytes),
            stats.liveAllocs(),
            kib(stats.alloc_bytes),
            kib(stats.freed_bytes),
        });
    }
    try out.print("   (allocated/freed are cumulative: what building the dataset cost along the way)\n", .{});

    // 2. Overwrites ---------------------------------------------------------------
    try out.print("\n2. Overwrites: N = 10,000 keys, each round overwrites every key\n", .{});
    try out.print("{s:>7} {s:>10} {s:>14} {s:>13} {s:>14}\n", .{
        "round", "live KiB", "allocated KiB", "freed KiB", "alloc B/write",
    });
    {
        var engine = try Engine.init(gpa);
        defer engine.deinit();
        const n = 10_000;
        var kb: [32]u8 = undefined;
        _ = try fill(&engine, main_branch, n);
        for (0..5) |round| {
            if (round > 0) {
                for (0..n) |i| {
                    const key = std.fmt.bufPrint(&kb, "key:{d}", .{i}) catch unreachable;
                    try engine.set(main_branch, key, payload);
                }
            }
            try crossCheck(&engine);
            const stats = engine.index.stats;
            try out.print("{d:>7} {d:>10.1} {d:>14.1} {d:>13.1} {d:>14.0}\n", .{
                round,
                kib(stats.liveBytes()),
                kib(stats.alloc_bytes),
                kib(stats.freed_bytes),
                ratio(stats.alloc_bytes, n * (round + 1)),
            });
        }
    }

    // 3. Branching ---------------------------------------------------------------
    try out.print("\n3. Branching: N = 10,000 keys on main, B branches, 100 writes on each branch\n", .{});
    try out.print("{s:>5} {s:>12} {s:>13} {s:>13} {s:>13} {s:>9}\n", .{
        "B", "rows shared", "rows unshared", "live KiB", "B copies KiB", "saved",
    });
    for ([_]usize{ 1, 10, 100 }) |branches| {
        var engine = try Engine.init(gpa);
        defer engine.deinit();
        const n = 10_000;
        _ = try fill(&engine, main_branch, n);
        const one_copy = (try engine.census()).liveBytes();

        var name_buf: [16]u8 = undefined;
        var kb: [32]u8 = undefined;
        for (0..branches) |b| {
            const name = std.fmt.bufPrint(&name_buf, "b{d}", .{b}) catch unreachable;
            try engine.createBranch(name, main_branch);
            for (0..100) |w| {
                const key = std.fmt.bufPrint(&kb, "key:{d}", .{(w * 97 + b) % n}) catch unreachable;
                try engine.set(name, key, "diverged-payload");
            }
        }
        try crossCheck(&engine);
        const c = try engine.census();
        const naive = one_copy * (branches + 1);
        try out.print("{d:>5} {d:>12} {d:>13} {d:>13.1} {d:>13.1} {d:>8.1}%\n", .{
            branches,
            c.sharedRows(),
            c.unshared_rows,
            kib(c.liveBytes()),
            kib(naive),
            100.0 * (1.0 - ratio(c.liveBytes(), naive)),
        });
    }
    try out.print("   (B copies = what B+1 independent full copies, main included, would occupy)\n", .{});

    // 4. Deleting branches --------------------------------------------------------
    try out.print("\n4. Deleting branches: N = 10,000 keys, 10 branches with 1,000 writes each, then all 10 deleted\n", .{});
    {
        var engine = try Engine.init(gpa);
        defer engine.deinit();
        const n = 10_000;
        _ = try fill(&engine, main_branch, n);
        const only_main = engine.index.stats.liveBytes();
        var name_buf: [16]u8 = undefined;
        var kb: [32]u8 = undefined;
        for (0..10) |b| {
            const name = std.fmt.bufPrint(&name_buf, "b{d}", .{b}) catch unreachable;
            try engine.createBranch(name, main_branch);
            for (0..1000) |w| {
                const key = std.fmt.bufPrint(&kb, "key:{d}", .{(w * 7 + b) % n}) catch unreachable;
                try engine.set(name, key, "diverged-payload");
            }
        }
        try crossCheck(&engine);
        const live_before = engine.index.stats.liveBytes();
        for (0..10) |b| {
            const name = std.fmt.bufPrint(&name_buf, "b{d}", .{b}) catch unreachable;
            try engine.deleteBranch(name);
        }
        try crossCheck(&engine);
        const live_after = engine.index.stats.liveBytes();
        try out.print("  main alone: {d:.1} KiB   with 10 branches: {d:.1} KiB   after deleting them: {d:.1} KiB\n", .{
            kib(only_main), kib(live_before), kib(live_after),
        });
        try out.print("  returned by deleting the branches: {d:.1} KiB ({d:.1}% of what they added); main is {s}\n", .{
            kib(live_before - live_after),
            100.0 * ratio(live_before - live_after, live_before - only_main),
            if (live_after == only_main) "back to its original size" else "NOT back to its original size",
        });
        try out.print("  cumulative allocated {d:.2} MiB, freed {d:.2} MiB, still held {d:.2} MiB\n", .{
            mib(engine.index.stats.alloc_bytes), mib(engine.index.stats.freed_bytes), mib(live_after),
        });
    }
    try out.flush();
}
