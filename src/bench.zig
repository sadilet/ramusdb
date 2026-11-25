//! Time and real-memory benchmark. Talks only to `Engine`, so it measures whichever
//! index implementation `index.zig` selects. Run with:
//!
//!     zig build bench -Doptimize=ReleaseFast
//!
//! Debug builds are meaningless for timings. Memory numbers are what the *backing
//! allocator* handed out (including everything the index allocated), not requested
//! sizes. Timings are wall-clock on whatever machine runs this: compare runs from the
//! same machine only, and treat differences under ~10% as noise.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Engine = @import("engine/engine.zig");

const main_branch = Engine.default_branch;
const payload = "0123456789abcdef";

/// Wraps an allocator and tracks live and peak bytes.
const Counting = struct {
    backing: Allocator,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(self: *Counting) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.live += len;
        self.peak = @max(self.peak, self.live);
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.live = self.live - memory.len + new_len;
        self.peak = @max(self.peak, self.live);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.live = self.live - memory.len + new_len;
        self.peak = @max(self.peak, self.live);
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
        self.live -= memory.len;
    }
};

fn mib(bytes: usize) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
}

fn kib(bytes: usize) f64 {
    return @as(f64, @floatFromInt(bytes)) / 1024.0;
}

fn nsPerOp(start: Io.Timestamp, end: Io.Timestamp, ops: usize) f64 {
    const ns: f64 = @floatFromInt(start.durationTo(end).toNanoseconds());
    return ns / @as(f64, @floatFromInt(ops));
}

fn keyFor(buf: []u8, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, "key:{d}", .{i}) catch unreachable;
}

pub fn main(init: std.process.Init) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const out = &stdout_file_writer.interface;
    const io = init.io;

    var counting: Counting = .{ .backing = std.heap.smp_allocator };
    const gpa = counting.allocator();
    var kb: [32]u8 = undefined;
    var sink: usize = 0;

    const n: usize = 100_000;
    try out.print("RamusDB benchmark: {d} keys, 16-byte values, keys \"key:N\"\n", .{n});
    try out.print("{s:<44} {s:>12} {s:>14} {s:>14}\n", .{ "step", "ns/op", "live MiB", "peak MiB" });

    var engine = try Engine.init(gpa);
    defer engine.deinit();

    // 1. Build the dataset.
    var t0 = Io.Timestamp.now(io, .awake);
    for (0..n) |i| try engine.set(main_branch, keyFor(&kb, i), payload);
    var t1 = Io.Timestamp.now(io, .awake);
    try out.print("{s:<44} {d:>12.0} {d:>14.2} {d:>14.2}\n", .{ "insert new keys", nsPerOp(t0, t1, n), mib(counting.live), mib(counting.peak) });
    const live_after_fill = counting.live;

    // 2. Reads.
    t0 = Io.Timestamp.now(io, .awake);
    for (0..n) |i| sink +%= (try engine.get(main_branch, keyFor(&kb, i))).?.len;
    t1 = Io.Timestamp.now(io, .awake);
    try out.print("{s:<44} {d:>12.0} {d:>14.2} {d:>14.2}\n", .{ "get existing keys", nsPerOp(t0, t1, n), mib(counting.live), mib(counting.peak) });

    // 3. Overwrite every key, three rounds, on the same branch.
    t0 = Io.Timestamp.now(io, .awake);
    for (0..3) |_| {
        for (0..n) |i| try engine.set(main_branch, keyFor(&kb, i), payload);
    }
    t1 = Io.Timestamp.now(io, .awake);
    try out.print("{s:<44} {d:>12.0} {d:>14.2} {d:>14.2}\n", .{ "overwrite all keys, 3 rounds", nsPerOp(t0, t1, 3 * n), mib(counting.live), mib(counting.peak) });
    try out.print("  memory growth caused by 300,000 overwrites: {d:.2} MiB\n", .{mib(counting.live - live_after_fill)});

    // 4. Fork a branch and write to it: the first writes copy paths.
    const before_fork = counting.live;
    t0 = Io.Timestamp.now(io, .awake);
    try engine.createBranch("dev", main_branch);
    t1 = Io.Timestamp.now(io, .awake);
    try out.print("{s:<44} {d:>12.0} {d:>14.2} {d:>14.2}\n", .{ "create branch", nsPerOp(t0, t1, 1), mib(counting.live), mib(counting.peak) });

    const fork_writes: usize = 10_000;
    t0 = Io.Timestamp.now(io, .awake);
    for (0..fork_writes) |i| try engine.set("dev", keyFor(&kb, (i * 7) % n), "diverged-payload");
    t1 = Io.Timestamp.now(io, .awake);
    try out.print("{s:<44} {d:>12.0} {d:>14.2} {d:>14.2}\n", .{ "write 10,000 keys on the new branch", nsPerOp(t0, t1, fork_writes), mib(counting.live), mib(counting.peak) });
    try out.print("  memory held by the diverged branch: {d:.2} MiB\n", .{mib(counting.live - before_fork)});

    // 5. Delete the branch: does memory come back, and how long does it take?
    const before_delete = counting.live;
    t0 = Io.Timestamp.now(io, .awake);
    try engine.deleteBranch("dev");
    t1 = Io.Timestamp.now(io, .awake);
    try out.print("{s:<44} {d:>12.0} {d:>14.2} {d:>14.2}\n", .{ "delete the diverged branch (ns total)", nsPerOp(t0, t1, 1), mib(counting.live), mib(counting.peak) });
    try out.print("  memory returned by deleting it: {d:.2} MiB ({d:.1} KiB)\n", .{ mib(before_delete - counting.live), kib(before_delete - counting.live) });

    // 6. Many small branches, each with a few writes, then delete all of them.
    const many: usize = 1000;
    var name_buf: [16]u8 = undefined;
    t0 = Io.Timestamp.now(io, .awake);
    for (0..many) |b| {
        const name = std.fmt.bufPrint(&name_buf, "b{d}", .{b}) catch unreachable;
        try engine.createBranch(name, main_branch);
        for (0..10) |w| try engine.set(name, keyFor(&kb, (b * 31 + w) % n), "x");
    }
    t1 = Io.Timestamp.now(io, .awake);
    try out.print("{s:<44} {d:>12.0} {d:>14.2} {d:>14.2}\n", .{ "1,000 branches x 10 writes (ns/write)", nsPerOp(t0, t1, many * 10), mib(counting.live), mib(counting.peak) });
    t0 = Io.Timestamp.now(io, .awake);
    for (0..many) |b| {
        const name = std.fmt.bufPrint(&name_buf, "b{d}", .{b}) catch unreachable;
        try engine.deleteBranch(name);
    }
    t1 = Io.Timestamp.now(io, .awake);
    try out.print("{s:<44} {d:>12.0} {d:>14.2} {d:>14.2}\n", .{ "delete those 1,000 branches (ns each)", nsPerOp(t0, t1, many), mib(counting.live), mib(counting.peak) });

    try out.print("\n(checksum {d})\n", .{sink});
    try out.flush();
}
