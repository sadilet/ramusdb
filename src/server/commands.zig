//! Command validation and dispatch: turns one parsed request into engine calls and a
//! RESP reply. Knows nothing about sockets or buffering; it is given the arguments, the
//! engine, the connection's session and a writer for the reply.
//!
//! Commands (names are case-insensitive, the number of arguments is checked exactly):
//!
//!   GET key              bulk string, or null if the key does not exist
//!   SET key value        +OK
//!   DEL key              :1 if the key existed, :0 if not
//!   BRANCH name          +OK; creates `name` from the session's selected branch
//!   USE name             +OK; selects `name` for this connection only
//!   BRANCHES             array of all branch names, sorted
//!   DELBRANCH name       +OK; deletes a branch (not `main`, not this connection's own)
//!   PING [message]       +PONG, or the message as a bulk string
//!   ECHO message         the message as a bulk string
//!   HELLO [2]            server information (RESP2 only; `HELLO 3` is refused)
//!   QUIT                 +OK, then the connection is closed
//!
//! GET/SET/DEL act on the session's selected branch, BRANCH is based on it, and only
//! USE changes it. All of the actual semantics belong to the engine. The two rules in
//! DELBRANCH are the server's policy, not the engine's: `main` is where every new
//! connection starts and what BRANCH is based on, so without it the server would be
//! unusable until restarted; and a connection that deletes the branch it is standing on
//! is almost certainly making a mistake. Another connection that had the deleted branch
//! selected gets "branch does not exist" errors until it runs USE.
//!
//! The engine is single-threaded: the caller must serialize calls to `execute`. The
//! value of a GET is copied into the reply before `execute` returns, so the engine's
//! rule that a `get` slice is short-lived is respected.

const std = @import("std");
const Io = std.Io;
const Engine = @import("../engine/engine.zig");
const resp = @import("resp.zig");
const Session = @import("session.zig");

/// What the connection should do after the reply has been written.
pub const Action = enum { keep_open, close };

const Handler = *const fn (engine: *Engine, session: *Session, args: []const []const u8, out: *Io.Writer) Io.Writer.Error!Action;

const Command = struct {
    name: []const u8,
    /// Bounds on `args.len`, which includes the command name itself.
    min_args: usize,
    max_args: usize,
    run: Handler,
};

const table = [_]Command{
    .{ .name = "get", .min_args = 2, .max_args = 2, .run = cmdGet },
    .{ .name = "set", .min_args = 3, .max_args = 3, .run = cmdSet },
    .{ .name = "del", .min_args = 2, .max_args = 2, .run = cmdDel },
    .{ .name = "branch", .min_args = 2, .max_args = 2, .run = cmdBranch },
    .{ .name = "use", .min_args = 2, .max_args = 2, .run = cmdUse },
    .{ .name = "branches", .min_args = 1, .max_args = 1, .run = cmdBranches },
    .{ .name = "delbranch", .min_args = 2, .max_args = 2, .run = cmdDelBranch },
    .{ .name = "echo", .min_args = 2, .max_args = 2, .run = cmdEcho },
    .{ .name = "hello", .min_args = 1, .max_args = 2, .run = cmdHello },
    .{ .name = "ping", .min_args = 1, .max_args = 2, .run = cmdPing },
    .{ .name = "quit", .min_args = 1, .max_args = 1, .run = cmdQuit },
};

/// Longest piece of client-supplied text echoed back inside an error message.
const max_echo_len = 64;

/// Executes one request (`args[0]` is the command name) and writes exactly one reply.
/// The only failures are those of `out`.
pub fn execute(
    engine: *Engine,
    session: *Session,
    args: []const []const u8,
    out: *Io.Writer,
) Io.Writer.Error!Action {
    std.debug.assert(args.len > 0);
    const command = for (&table) |*c| {
        if (std.ascii.eqlIgnoreCase(c.name, args[0])) break c;
    } else {
        try writeErrorFmt(out, "ERR unknown command '{s}'", .{echo(args[0])});
        return .keep_open;
    };
    if (args.len < command.min_args or args.len > command.max_args) {
        try writeErrorFmt(out, "ERR wrong number of arguments for '{s}' command", .{command.name});
        return .keep_open;
    }
    return command.run(engine, session, args, out);
}

fn cmdGet(engine: *Engine, session: *Session, args: []const []const u8, out: *Io.Writer) Io.Writer.Error!Action {
    const value = engine.get(session.current(), args[1]) catch |err| {
        try writeEngineError(out, session.current(), err);
        return .keep_open;
    };
    if (value) |v| try resp.writeBulk(out, v) else try resp.writeNull(out);
    return .keep_open;
}

fn cmdSet(engine: *Engine, session: *Session, args: []const []const u8, out: *Io.Writer) Io.Writer.Error!Action {
    engine.set(session.current(), args[1], args[2]) catch |err| {
        try writeEngineError(out, session.current(), err);
        return .keep_open;
    };
    try resp.writeSimple(out, "OK");
    return .keep_open;
}

fn cmdDel(engine: *Engine, session: *Session, args: []const []const u8, out: *Io.Writer) Io.Writer.Error!Action {
    const existed = engine.del(session.current(), args[1]) catch |err| {
        try writeEngineError(out, session.current(), err);
        return .keep_open;
    };
    try resp.writeInteger(out, @intFromBool(existed));
    return .keep_open;
}

fn cmdBranch(engine: *Engine, session: *Session, args: []const []const u8, out: *Io.Writer) Io.Writer.Error!Action {
    engine.createBranch(args[1], session.current()) catch |err| {
        // The failing branch may be the new one or the selected one.
        try writeEngineError(out, if (err == error.BranchNotFound) session.current() else args[1], err);
        return .keep_open;
    };
    try resp.writeSimple(out, "OK");
    return .keep_open;
}

fn cmdUse(engine: *Engine, session: *Session, args: []const []const u8, out: *Io.Writer) Io.Writer.Error!Action {
    const name = args[1];
    if (!engine.hasBranch(name)) {
        try writeEngineError(out, name, error.BranchNotFound);
        return .keep_open;
    }
    session.select(name) catch |err| {
        try writeEngineError(out, name, err);
        return .keep_open;
    };
    try resp.writeSimple(out, "OK");
    return .keep_open;
}

fn cmdBranches(engine: *Engine, session: *Session, args: []const []const u8, out: *Io.Writer) Io.Writer.Error!Action {
    _ = session;
    _ = args;
    const names = engine.gpa.alloc([]const u8, engine.branchCount()) catch {
        try writeEngineError(out, "", error.OutOfMemory);
        return .keep_open;
    };
    defer engine.gpa.free(names);
    var it = engine.branches.keyIterator();
    var n: usize = 0;
    while (it.next()) |name| : (n += 1) names[n] = name.*;
    std.mem.sort([]const u8, names, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    try resp.writeArrayHeader(out, names.len);
    for (names) |name| try resp.writeBulk(out, name);
    return .keep_open;
}

fn cmdDelBranch(engine: *Engine, session: *Session, args: []const []const u8, out: *Io.Writer) Io.Writer.Error!Action {
    const name = args[1];
    if (!engine.hasBranch(name)) {
        try writeEngineError(out, name, error.BranchNotFound);
    } else if (std.mem.eql(u8, name, Engine.default_branch)) {
        try writeErrorFmt(out, "ERR cannot delete the default branch '{s}'", .{Engine.default_branch});
    } else if (std.mem.eql(u8, name, session.current())) {
        try resp.writeError(out, "ERR cannot delete the branch selected by this connection; USE another branch first");
    } else if (engine.deleteBranch(name)) {
        try resp.writeSimple(out, "OK");
    } else |err| {
        try writeEngineError(out, name, err);
    }
    return .keep_open;
}

fn cmdEcho(engine: *Engine, session: *Session, args: []const []const u8, out: *Io.Writer) Io.Writer.Error!Action {
    _ = engine;
    _ = session;
    try resp.writeBulk(out, args[1]);
    return .keep_open;
}

/// Only RESP2 exists here, so this is a handshake that confirms it. Clients that ask for
/// RESP3 get the error Redis uses for that, and then carry on with RESP2.
fn cmdHello(engine: *Engine, session: *Session, args: []const []const u8, out: *Io.Writer) Io.Writer.Error!Action {
    _ = engine;
    _ = session;
    if (args.len == 2) {
        const version = std.fmt.parseInt(i64, args[1], 10) catch {
            try resp.writeError(out, "ERR Protocol version is not an integer or out of range");
            return .keep_open;
        };
        if (version != 2) {
            try resp.writeError(out, "NOPROTO sorry, this protocol version is not supported");
            return .keep_open;
        }
    }
    try resp.writeArrayHeader(out, 6);
    try resp.writeBulk(out, "server");
    try resp.writeBulk(out, "ramusdb");
    try resp.writeBulk(out, "proto");
    try resp.writeInteger(out, 2);
    try resp.writeBulk(out, "mode");
    try resp.writeBulk(out, "standalone");
    return .keep_open;
}

fn cmdPing(engine: *Engine, session: *Session, args: []const []const u8, out: *Io.Writer) Io.Writer.Error!Action {
    _ = engine;
    _ = session;
    if (args.len == 2) try resp.writeBulk(out, args[1]) else try resp.writeSimple(out, "PONG");
    return .keep_open;
}

fn cmdQuit(engine: *Engine, session: *Session, args: []const []const u8, out: *Io.Writer) Io.Writer.Error!Action {
    _ = engine;
    _ = session;
    _ = args;
    try resp.writeSimple(out, "OK");
    return .close;
}

/// Maps an engine error to a reply. `branch` is the branch the error is about.
fn writeEngineError(out: *Io.Writer, branch: []const u8, err: Engine.Error) Io.Writer.Error!void {
    switch (err) {
        error.BranchNotFound => try writeErrorFmt(out, "ERR branch '{s}' does not exist", .{echo(branch)}),
        error.BranchAlreadyExists => try writeErrorFmt(out, "ERR branch '{s}' already exists", .{echo(branch)}),
        error.OutOfMemory => try resp.writeError(out, "OOM out of memory"),
    }
}

/// Writes an error reply built from a format string. The message is limited to a small
/// stack buffer: every client-supplied argument is cut by `echo` first, so it fits.
fn writeErrorFmt(out: *Io.Writer, comptime fmt: []const u8, args: anytype) Io.Writer.Error!void {
    var buf: [256]u8 = undefined;
    const message = std.fmt.bufPrint(&buf, fmt, args) catch "ERR error message too long";
    try resp.writeError(out, message);
}

fn echo(text: []const u8) []const u8 {
    return text[0..@min(text.len, max_echo_len)];
}
