//! TCP server: a listener, an accept loop and one task per client connection. It only
//! moves bytes between sockets and `Connection`s; protocol and commands live elsewhere
//! and the engine is used only through them.
//!
//! Execution model: every connection runs as its own task (`Io.Group.concurrent`), so
//! a slow or idle client never blocks the others. Commands, however, run strictly one
//! at a time: `mutex` is held while a connection executes the commands it has
//! received (`Connection.process`, which only touches memory) and never during socket
//! I/O. The engine is single-threaded and sees exactly one caller at a time.
//!
//! Lifecycle: `init` binds and listens, `run` accepts until it is canceled or fails
//! (and then closes every open connection and waits for the tasks to finish), `deinit`
//! closes the listener. A `Server` must not be moved after `run` has started.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = Io.net;
const Engine = @import("../engine/engine.zig");
const Connection = @import("connection.zig");
const resp = @import("resp.zig");

const log = std.log.scoped(.server);

const Server = @This();

pub const default_address = "127.0.0.1";
pub const default_port: u16 = 6380;

pub const Config = struct {
    /// An IPv4 or IPv6 address literal.
    address: []const u8 = default_address,
    /// 0 asks the OS for a free port (see `port`).
    port: u16 = default_port,
    /// Connections beyond this many are told so and closed immediately.
    max_connections: usize = 1024,
    /// Sets SO_REUSEADDR *and* SO_REUSEPORT (std offers only both together). Off by
    /// default: SO_REUSEPORT lets a second server process bind the same port, so two
    /// independent engines would silently share one address. Turn it on only to
    /// restart quickly while old connections linger in TIME_WAIT.
    reuse_address: bool = false,
    limits: resp.Limits = .{},
};

pub const InitError = net.IpAddress.ListenError || error{InvalidAddress};
pub const RunError = net.Server.AcceptError;

gpa: Allocator,
io: Io,
engine: *Engine,
config: Config,
listener: net.Server,
/// Serializes command execution (see the module comment).
mutex: Io.Mutex = .init,
/// All connection tasks.
connections: Io.Group = .init,
open_connections: std.atomic.Value(usize) = .init(0),

/// Binds and starts listening. `engine` must outlive the server.
pub fn init(gpa: Allocator, io: Io, engine: *Engine, config: Config) InitError!Server {
    const address = net.IpAddress.parse(config.address, config.port) catch return error.InvalidAddress;
    const listener = try address.listen(io, .{ .reuse_address = config.reuse_address });
    return .{
        .gpa = gpa,
        .io = io,
        .engine = engine,
        .config = config,
        .listener = listener,
    };
}

/// Closes the listener. `run` must have returned.
pub fn deinit(self: *Server) void {
    self.listener.deinit(self.io);
    self.* = undefined;
}

/// The port actually bound (useful with `Config.port = 0`).
pub fn port(self: *const Server) u16 {
    return self.listener.socket.address.getPort();
}

/// Accepts connections until canceled (returns `error.Canceled`) or until accepting
/// fails for a reason that retrying cannot fix. On the way out every connection is
/// canceled and awaited, so no task outlives `run`.
pub fn run(self: *Server) (RunError || Io.Cancelable)!void {
    defer self.connections.cancel(self.io);
    while (true) {
        const stream = self.listener.accept(self.io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            // The client went away before we got to it.
            error.ConnectionAborted, error.ProtocolFailure, error.BlockedByFirewall, error.WouldBlock => continue,
            // Out of descriptors or memory: existing clients may free some; back off
            // instead of spinning.
            error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => {
                log.warn("accept failed ({s}); retrying", .{@errorName(err)});
                try self.io.sleep(.fromMilliseconds(100), .awake);
                continue;
            },
            else => return err,
        };

        if (self.open_connections.load(.monotonic) >= self.config.max_connections) {
            rejectConnection(self.io, stream);
            continue;
        }
        _ = self.open_connections.fetchAdd(1, .monotonic);
        self.connections.concurrent(self.io, serve, .{ self, stream }) catch |err| {
            // No way to run the task (for example, out of threads).
            log.warn("cannot serve connection: {s}", .{@errorName(err)});
            _ = self.open_connections.fetchSub(1, .monotonic);
            stream.close(self.io);
        };
    }
}

/// Best effort: tells the client why it is being turned away.
fn rejectConnection(io: Io, stream: net.Stream) void {
    defer stream.close(io);
    log.info("too many connections; rejecting a client", .{});
    var writer = stream.writer(io, &.{});
    writer.interface.writeAll("-ERR max number of clients reached\r\n") catch {};
}

/// Task for one connection. Owns `stream` and closes it on every path.
fn serve(self: *Server, stream: net.Stream) Io.Cancelable!void {
    defer {
        stream.close(self.io);
        _ = self.open_connections.fetchSub(1, .monotonic);
    }
    self.serveConnection(stream) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        // Disconnects, resets and protocol errors are the client's business.
        else => log.debug("connection closed: {s}", .{@errorName(err)}),
    };
}

fn serveConnection(self: *Server, stream: net.Stream) !void {
    var conn = try Connection.init(self.gpa, self.config.limits);
    defer conn.deinit();
    var out: Io.Writer.Allocating = .init(self.gpa);
    defer out.deinit();

    while (true) {
        // Read whatever the client has sent; a read boundary says nothing about
        // command boundaries, `Connection` finds those.
        var buffers: [1][]u8 = .{try conn.reserve()};
        const n = try stream.read(self.io, &buffers);
        if (n == 0) return; // the client closed its end
        conn.commit(n);

        while (true) {
            const status = try self.execute(&conn, &out);
            try sendAll(self.io, stream, out.written());
            out.clearRetainingCapacity();
            switch (status) {
                .output_full => {},
                .need_input => break,
                .close => return,
            }
        }
    }
}

/// Runs the commands buffered in `conn` with exclusive access to the engine.
fn execute(self: *Server, conn: *Connection, out: *Io.Writer.Allocating) !Connection.Status {
    try self.mutex.lock(self.io);
    defer self.mutex.unlock(self.io);
    return conn.process(self.engine, out);
}

fn sendAll(io: Io, stream: net.Stream, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    var writer = stream.writer(io, &.{});
    try writer.interface.writeAll(bytes);
}
