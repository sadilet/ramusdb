//! One client connection, without any I/O: its input buffer, its session (and so its
//! selected branch) and the loop that turns buffered bytes into replies.
//!
//! The network layer only moves bytes:
//!
//!     const space = try conn.reserve();     // writable space for the next read
//!     const n = <read from the socket into space>;
//!     conn.commit(n);
//!     while (true) {
//!         const status = try conn.process(engine, &out);   // runs every complete command
//!         <write out.written() to the socket, then out.clearRetainingCapacity()>
//!         switch (status) { .output_full => continue, .need_input => break, .close => return }
//!     }
//!
//! Because this layer has no sockets, partial reads, pipelining and malformed input are
//! tested with plain byte strings, through exactly the code the server runs.
//!
//! `process` touches the engine, which is single-threaded: the caller must hold
//! whatever lock serializes engine access around each call.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Engine = @import("../engine/engine.zig");
const commands = @import("commands.zig");
const resp = @import("resp.zig");
const Session = @import("session.zig");

const Connection = @This();

/// How much free space `reserve` offers for the next read.
pub const read_chunk_len = 16 * 1024;
/// `process` stops to let the caller send the replies once this many bytes are queued,
/// so a client that pipelines many commands cannot make the reply buffer grow unbounded.
pub const flush_threshold = 64 * 1024;
/// Capacity above which an empty input buffer is released instead of kept.
const retained_capacity_limit = 64 * 1024;

pub const Status = enum {
    /// All complete commands were run; read more bytes before calling `process` again.
    need_input,
    /// Many replies are queued. Send them, then call `process` again: there may be
    /// more complete commands in the buffer.
    output_full,
    /// The connection must be closed after the queued replies are sent (QUIT, or a
    /// protocol error, for which an error reply has been queued).
    close,
};

gpa: Allocator,
limits: resp.Limits,
session: Session,
/// Bytes received and not yet consumed start at `start`.
input: std.ArrayList(u8),
start: usize,
/// Lower bound on `input.items.len - start` before parsing can succeed (from the
/// parser's `incomplete` result). Avoids re-parsing a large value on every read.
need: usize,
/// Reused between commands.
request: resp.Request,

pub fn init(gpa: Allocator, limits: resp.Limits) Allocator.Error!Connection {
    return .{
        .gpa = gpa,
        .limits = limits,
        .session = try Session.init(gpa, Engine.default_branch),
        .input = .empty,
        .start = 0,
        .need = 0,
        .request = .{},
    };
}

pub fn deinit(self: *Connection) void {
    self.request.deinit(self.gpa);
    self.input.deinit(self.gpa);
    self.session.deinit();
    self.* = undefined;
}

/// Free space at the end of the input buffer, for the next read. Valid until the next
/// call to a method of `Connection`. Moves unconsumed bytes to the front first.
pub fn reserve(self: *Connection) Allocator.Error![]u8 {
    self.compact();
    try self.input.ensureUnusedCapacity(self.gpa, read_chunk_len);
    return self.input.unusedCapacitySlice();
}

/// Declares that the first `n` bytes of the slice returned by `reserve` were filled.
pub fn commit(self: *Connection, n: usize) void {
    std.debug.assert(n <= self.input.unusedCapacitySlice().len);
    self.input.items.len += n;
}

/// Convenience over `reserve` and `commit` for callers that already hold the bytes.
pub fn feed(self: *Connection, bytes: []const u8) Allocator.Error!void {
    self.compact();
    try self.input.appendSlice(self.gpa, bytes);
}

/// Runs every complete command in the buffer in order, appending one reply per command
/// to `out`. Failure is only out-of-memory, in which case the connection should be
/// dropped.
pub fn process(self: *Connection, engine: *Engine, out: *Io.Writer.Allocating) Allocator.Error!Status {
    while (true) {
        const pending = self.input.items[self.start..];
        if (pending.len < self.need) return .need_input;
        if (out.written().len >= flush_threshold) return .output_full;

        switch (try resp.parse(self.gpa, pending, self.limits, &self.request)) {
            .incomplete => |n| {
                self.need = n;
                return .need_input;
            },
            .invalid => |reason| {
                // The stream cannot be resynchronized: report and close.
                replyProtocolError(out, reason) catch return error.OutOfMemory;
                return .close;
            },
            .complete => |consumed| {
                self.need = 0;
                // Empty arrays and blank inline lines are ignored, as Redis does.
                const action: commands.Action = if (self.request.items().len == 0)
                    .keep_open
                else
                    // An `Io.Writer.Allocating` fails only when it cannot allocate.
                    commands.execute(engine, &self.session, self.request.items(), &out.writer) catch return error.OutOfMemory;
                // The arguments point into `input`; both are done with before it changes.
                self.start += consumed;
                if (action == .close) return .close;
            },
        }
    }
}

fn replyProtocolError(out: *Io.Writer.Allocating, reason: []const u8) Io.Writer.Error!void {
    try out.writer.writeAll("-ERR Protocol error: ");
    try out.writer.writeAll(reason);
    try out.writer.writeAll("\r\n");
}

/// Drops consumed bytes. An emptied buffer that grew large is released, so an idle
/// connection does not keep the memory of one big request.
fn compact(self: *Connection) void {
    if (self.start == 0) return;
    const remaining = self.input.items.len - self.start;
    if (remaining == 0 and self.input.capacity > retained_capacity_limit) {
        self.input.clearAndFree(self.gpa);
    } else {
        std.mem.copyForwards(u8, self.input.items[0..remaining], self.input.items[self.start..]);
        self.input.items.len = remaining;
    }
    self.start = 0;
}
