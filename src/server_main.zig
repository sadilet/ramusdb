//! `ramusdb-server`: serves a fresh in-memory RamusDB engine over TCP, speaking RESP2
//! (so `redis-cli` and Redis client libraries can talk to it). See `docs/SERVER.md`.
//!
//!     ramusdb-server [--addr ADDRESS] [--port PORT] [--max-connections N]

const std = @import("std");
const Io = std.Io;
const Engine = @import("engine/engine.zig");
const Server = @import("server/server.zig");

const usage =
    \\Usage: ramusdb-server [options]
    \\
    \\Serves an in-memory RamusDB over TCP using RESP2 (redis-cli compatible).
    \\
    \\Options:
    \\  --addr ADDRESS         IPv4 or IPv6 address to listen on (default 127.0.0.1)
    \\  --port PORT            TCP port, 0 for any free port (default 6380)
    \\  --max-connections N    Most simultaneous clients (default 1024)
    \\  --reuse-address        Set SO_REUSEADDR and SO_REUSEPORT (see docs/SERVER.md; off by default)
    \\  -h, --help             Show this help
    \\
    \\Commands: GET key | SET key value | DEL key | BRANCH name | USE name | BRANCHES |
    \\          DELBRANCH name | PING [msg] | ECHO msg | HELLO [2] | QUIT
    \\
;

const CliError = error{ MissingValue, InvalidValue, UnknownOption };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var stderr_buffer: [512]u8 = undefined;
    var stderr_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const err_out = &stderr_writer.interface;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const config = parseArgs(args[1..]) catch |err| {
        try err_out.print("ramusdb-server: {s}\n\n{s}", .{ describe(err), usage });
        try err_out.flush();
        std.process.exit(2);
    } orelse {
        var stdout_buffer: [1024]u8 = undefined;
        var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
        try stdout_writer.interface.writeAll(usage);
        try stdout_writer.interface.flush();
        return;
    };

    var engine = try Engine.init(gpa);
    defer engine.deinit();

    var server = Server.init(gpa, io, &engine, config) catch |err| {
        try err_out.print("ramusdb-server: cannot listen on {s}:{d}: {s}\n", .{ config.address, config.port, @errorName(err) });
        try err_out.flush();
        std.process.exit(1);
    };
    defer server.deinit();

    try err_out.print("RamusDB listening on {s}:{d} (RESP2, branch \"{s}\" selected on connect)\n", .{ config.address, server.port(), Engine.default_branch });
    try err_out.flush();

    // Runs until the process is killed (Ctrl-C).
    try server.run();
}

/// Returns null if help was requested.
fn parseArgs(args: []const [:0]const u8) CliError!?Server.Config {
    var config: Server.Config = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) return null;
        if (std.mem.eql(u8, arg, "--addr") or std.mem.eql(u8, arg, "--address")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            config.address = args[i];
        } else if (std.mem.eql(u8, arg, "--port")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            config.port = std.fmt.parseInt(u16, args[i], 10) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, arg, "--max-connections")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            config.max_connections = std.fmt.parseInt(usize, args[i], 10) catch return error.InvalidValue;
            if (config.max_connections == 0) return error.InvalidValue;
        } else if (std.mem.eql(u8, arg, "--reuse-address")) {
            config.reuse_address = true;
        } else {
            return error.UnknownOption;
        }
    }
    return config;
}

fn describe(err: CliError) []const u8 {
    return switch (err) {
        error.MissingValue => "an option is missing its value",
        error.InvalidValue => "an option has an invalid value",
        error.UnknownOption => "unknown option",
    };
}
