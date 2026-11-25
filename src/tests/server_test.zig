//! The TCP server over real loopback sockets: a server on an OS-chosen port and
//! clients that speak raw RESP. Protocol and command details are covered without
//! sockets in `resp_test.zig` and `commands_test.zig`; these tests are about what only
//! a network can show: several clients at once, reads split across packets, clients
//! that vanish, and a clean shutdown.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const net = Io.net;
const Engine = @import("../engine/engine.zig");
const Server = @import("../server/server.zig");
const support = @import("server_support.zig");

const io = testing.io;
const ok = "+OK\r\n";
const nil = "$-1\r\n";

/// If a test hangs (a reply that never comes), fail loudly instead of blocking forever.
const watchdog_seconds = 60;

const RunResult = @typeInfo(@TypeOf(Server.run)).@"fn".return_type.?;

/// An engine and a server running on its own task. Heap-allocated: the server must not
/// move once it runs.
const TestServer = struct {
    engine: Engine,
    server: Server,
    run_future: Io.Future(RunResult),
    watchdog: Io.Future(Io.Cancelable!void),
    stopped: bool = false,

    /// Use `.port = 0` so the OS picks a free port.
    fn start(config: Server.Config) !*TestServer {
        const self = try testing.allocator.create(TestServer);
        errdefer testing.allocator.destroy(self);

        self.engine = try Engine.init(testing.allocator);
        errdefer self.engine.deinit();
        self.server = try Server.init(testing.allocator, io, &self.engine, config);
        errdefer self.server.deinit();

        self.stopped = false;
        self.run_future = try io.concurrent(Server.run, .{&self.server});
        errdefer _ = self.run_future.cancel(io) catch {};
        self.watchdog = try io.concurrent(watch, .{});
        return self;
    }

    fn watch() Io.Cancelable!void {
        try io.sleep(.fromSeconds(watchdog_seconds), .awake);
        std.debug.panic("server test timed out after {d}s", .{watchdog_seconds});
    }

    fn port(self: *const TestServer) u16 {
        return self.server.port();
    }

    /// Stops the server: every open connection is closed and its task finished.
    fn stop(self: *TestServer) void {
        if (self.stopped) return;
        self.stopped = true;
        if (self.run_future.cancel(io)) |_| {} else |err| switch (err) {
            error.Canceled => {},
            else => std.debug.panic("server stopped with {s}", .{@errorName(err)}),
        }
    }

    fn destroy(self: *TestServer) void {
        self.stop();
        self.watchdog.cancel(io) catch {};
        self.server.deinit();
        self.engine.deinit();
        testing.allocator.destroy(self);
    }

    /// Waits (briefly) until the server has finished with all but `n` connections.
    fn waitForOpenConnections(self: *TestServer, n: usize) !void {
        var attempts: usize = 0;
        while (self.server.open_connections.load(.monotonic) != n) : (attempts += 1) {
            if (attempts > 500) return error.ConnectionsNotClosed;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }
};

/// A raw RESP client. Must stay where it is after `connect` (its reader points into it).
const TestClient = struct {
    stream: net.Stream,
    reader: net.Stream.Reader,
    read_buffer: [4096]u8,

    fn connect(c: *TestClient, port: u16) !void {
        const address: net.IpAddress = .{ .ip4 = .loopback(port) };
        c.stream = try address.connect(io, .{ .mode = .stream });
        c.reader = c.stream.reader(io, &c.read_buffer);
    }

    fn close(c: *TestClient) void {
        c.stream.close(io);
    }

    fn send(c: *TestClient, bytes: []const u8) !void {
        var writer = c.stream.writer(io, &.{});
        try writer.interface.writeAll(bytes);
    }

    fn command(c: *TestClient, args: []const []const u8) !void {
        const request = try support.encode(args);
        defer testing.allocator.free(request);
        try c.send(request);
    }

    /// Reads exactly `expected.len` bytes and compares them.
    fn expectReply(c: *TestClient, expected: []const u8) !void {
        const got = try testing.allocator.alloc(u8, expected.len);
        defer testing.allocator.free(got);
        try c.reader.interface.readSliceAll(got);
        try testing.expectEqualStrings(expected, got);
    }

    /// Sends a command and checks the reply.
    fn expect(c: *TestClient, args: []const []const u8, expected: []const u8) !void {
        try c.command(args);
        try c.expectReply(expected);
    }

    /// The server has closed the connection: the next read ends (or fails), and yields no data.
    fn expectClosed(c: *TestClient) !void {
        if (c.reader.interface.takeByte()) |byte| {
            std.debug.print("expected the connection to be closed, got byte {d}\n", .{byte});
            return error.TestExpectedClosed;
        } else |err| switch (err) {
            error.EndOfStream, error.ReadFailed => {},
        }
    }
};

// --- one client --------------------------------------------------------------------

test "a redis-cli style session: branches over a real connection" {
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();
    var c: TestClient = undefined;
    try c.connect(s.port());
    defer c.close();

    try c.expect(&.{ "SET", "foo", "bar" }, ok);
    try c.expect(&.{ "GET", "foo" }, "$3\r\nbar\r\n");
    try c.expect(&.{ "BRANCH", "dev" }, ok);
    try c.expect(&.{ "USE", "dev" }, ok);
    try c.expect(&.{ "SET", "foo", "baz" }, ok);
    try c.expect(&.{ "GET", "foo" }, "$3\r\nbaz\r\n");
    try c.expect(&.{ "USE", "main" }, ok);
    try c.expect(&.{ "GET", "foo" }, "$3\r\nbar\r\n");
    try c.expect(&.{ "GET", "missing" }, nil);
    try c.expect(&.{ "DEL", "foo" }, ":1\r\n");
    try c.expect(&.{ "DEL", "foo" }, ":0\r\n");
    try c.expect(&.{"NOPE"}, "-ERR unknown command 'NOPE'\r\n");
    try c.expect(&.{ "USE", "ghost" }, "-ERR branch 'ghost' does not exist\r\n");
    try c.expect(&.{ "BRANCH", "dev" }, "-ERR branch 'dev' already exists\r\n");

    // The data is in the engine the server was given.
    try testing.expectEqualStrings("baz", (try s.engine.get("dev", "foo")).?);
    try testing.expect((try s.engine.get("main", "foo")) == null);
}

test "pipelined commands in one write are answered in order" {
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();
    var c: TestClient = undefined;
    try c.connect(s.port());
    defer c.close();

    try c.send("*3\r\n$3\r\nSET\r\n$1\r\na\r\n$1\r\n1\r\n" ++
        "*2\r\n$3\r\nGET\r\n$1\r\na\r\n" ++
        "*1\r\n$4\r\nPING\r\n" ++
        "*2\r\n$3\r\nDEL\r\n$1\r\na\r\n" ++
        "*2\r\n$3\r\nGET\r\n$1\r\na\r\n");
    try c.expectReply(ok ++ "$1\r\n1\r\n" ++ "+PONG\r\n" ++ ":1\r\n" ++ nil);
}

test "a command sent in pieces with pauses is executed once complete" {
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();
    var c: TestClient = undefined;
    try c.connect(s.port());
    defer c.close();
    var observer: TestClient = undefined;
    try observer.connect(s.port());
    defer observer.close();

    const request = "*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n$11\r\nhello world\r\n";
    const cuts = [_]usize{ 2, 9, 20, 33, request.len - 1 };
    var pos: usize = 0;
    for (cuts) |cut| {
        try c.send(request[pos..cut]);
        pos = cut;
        try io.sleep(.fromMilliseconds(25), .awake);
        // Not executed yet, however many bytes have arrived.
        try observer.expect(&.{ "GET", "key" }, nil);
    }
    try c.send(request[pos..]);
    try c.expectReply(ok);
    try observer.expect(&.{ "GET", "key" }, "$11\r\nhello world\r\n");
}

test "inline commands work over a real connection, as from telnet or nc" {
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();
    var c: TestClient = undefined;
    try c.connect(s.port());
    defer c.close();

    try c.send("PING\r\n");
    try c.expectReply("+PONG\r\n");
    try c.send("SET greeting \"hello world\"\r\nGET greeting\r\n");
    try c.expectReply(ok ++ "$11\r\nhello world\r\n");
    // The handshake redis-cli --pipe ends with.
    try c.send("ECHO 0123456789abcdefghij\r\n");
    try c.expectReply("$20\r\n0123456789abcdefghij\r\n");
}

test "an inline command sent in pieces with pauses" {
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();
    var c: TestClient = undefined;
    try c.connect(s.port());
    defer c.close();
    var observer: TestClient = undefined;
    try observer.connect(s.port());
    defer observer.close();

    const pieces = [_][]const u8{ "SET ke", "y \"hello ", "wor", "ld\"", "\r" };
    for (pieces) |piece| {
        try c.send(piece);
        try io.sleep(.fromMilliseconds(25), .awake);
        try observer.expect(&.{ "GET", "key" }, nil);
    }
    try c.send("\n");
    try c.expectReply(ok);
    try observer.expect(&.{ "GET", "key" }, "$11\r\nhello world\r\n");
}

test "BRANCHES and DELBRANCH across clients" {
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();
    var a: TestClient = undefined;
    var b: TestClient = undefined;
    try a.connect(s.port());
    defer a.close();
    try b.connect(s.port());
    defer b.close();

    try a.expect(&.{ "BRANCH", "dev" }, ok);
    try b.expect(&.{ "USE", "dev" }, ok);
    try b.expect(&.{ "SET", "k", "v" }, ok);
    try b.expect(&.{"BRANCHES"}, "*2\r\n$3\r\ndev\r\n$4\r\nmain\r\n");

    // A deletes the branch B is standing on; B is told, and recovers with USE.
    try a.expect(&.{ "DELBRANCH", "dev" }, ok);
    try b.expect(&.{ "GET", "k" }, "-ERR branch 'dev' does not exist\r\n");
    try b.expect(&.{ "USE", "main" }, ok);
    try b.expect(&.{"BRANCHES"}, "*1\r\n$4\r\nmain\r\n");
    try a.expect(&.{ "DELBRANCH", "main" }, "-ERR cannot delete the default branch 'main'\r\n");
    try s.engine.checkIndex();
}

test "a large value goes over the wire intact in both directions" {
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();
    var c: TestClient = undefined;
    try c.connect(s.port());
    defer c.close();

    const value = try testing.allocator.alloc(u8, 3 * 1024 * 1024);
    defer testing.allocator.free(value);
    for (value, 0..) |*b, i| b.* = @truncate((i *% 2654435761) >> 7);

    try c.command(&.{ "SET", "big", value });
    try c.expectReply(ok);
    try c.command(&.{ "GET", "big" });
    const header = try std.fmt.allocPrint(testing.allocator, "${d}\r\n", .{value.len});
    defer testing.allocator.free(header);
    try c.expectReply(header);
    const got = try testing.allocator.alloc(u8, value.len);
    defer testing.allocator.free(got);
    try c.reader.interface.readSliceAll(got);
    try testing.expectEqualSlices(u8, value, got);
    try c.expectReply("\r\n");
}

test "QUIT is answered and then the server closes the connection" {
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();
    var c: TestClient = undefined;
    try c.connect(s.port());
    defer c.close();

    try c.expect(&.{"QUIT"}, ok);
    try c.expectClosed();
    try s.waitForOpenConnections(0);
}

// --- several clients ---------------------------------------------------------------

test "two clients: branch selection is per connection and branches are isolated" {
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();
    var a: TestClient = undefined;
    var b: TestClient = undefined;
    try a.connect(s.port());
    defer a.close();
    try b.connect(s.port());
    defer b.close();

    try a.expect(&.{ "SET", "key", "hello" }, ok);
    try a.expect(&.{ "BRANCH", "dev" }, ok);
    try a.expect(&.{ "USE", "dev" }, ok);
    try a.expect(&.{ "SET", "key", "world" }, ok);
    try a.expect(&.{ "GET", "key" }, "$5\r\nworld\r\n");

    // B is still on main.
    try b.expect(&.{ "GET", "key" }, "$5\r\nhello\r\n");
    // And B's selection does not move A.
    try b.expect(&.{ "USE", "dev" }, ok);
    try b.expect(&.{ "USE", "main" }, ok);
    try a.expect(&.{ "GET", "key" }, "$5\r\nworld\r\n");

    // A third client starts on main as well.
    var late: TestClient = undefined;
    try late.connect(s.port());
    defer late.close();
    try late.expect(&.{ "GET", "key" }, "$5\r\nhello\r\n");
}

fn clientTask(port: u16, id: usize, failures: *std.atomic.Value(usize)) Io.Cancelable!void {
    runClient(port, id) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {
            std.debug.print("client {d} failed: {s}\n", .{ id, @errorName(err) });
            _ = failures.fetchAdd(1, .monotonic);
        },
    };
}

fn runClient(port: u16, id: usize) !void {
    var c: TestClient = undefined;
    try c.connect(port);
    defer c.close();

    var name_buf: [32]u8 = undefined;
    const branch = try std.fmt.bufPrint(&name_buf, "branch-{d}", .{id});
    var value_buf: [32]u8 = undefined;

    try c.expect(&.{ "BRANCH", branch }, ok);
    try c.expect(&.{ "USE", branch }, ok);
    for (0..25) |round| {
        const value = try std.fmt.bufPrint(&value_buf, "v-{d}-{d}", .{ id, round });
        try c.expect(&.{ "SET", "k", value }, ok);
        var expected_buf: [64]u8 = undefined;
        const expected = try std.fmt.bufPrint(&expected_buf, "${d}\r\n{s}\r\n", .{ value.len, value });
        try c.expect(&.{ "GET", "k" }, expected);
    }
}

test "many clients at once, each on its own branch" {
    const clients = 16;
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();

    var failures: std.atomic.Value(usize) = .init(0);
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (0..clients) |id| try group.concurrent(io, clientTask, .{ s.port(), id, &failures });
    try group.await(io);
    try testing.expectEqual(@as(usize, 0), failures.load(.monotonic));

    // Every client's last write is on its own branch; main is untouched.
    try testing.expectEqual(@as(usize, clients + 1), s.engine.branchCount());
    try testing.expect((try s.engine.get("main", "k")) == null);
    for (0..clients) |id| {
        var name_buf: [32]u8 = undefined;
        const branch = try std.fmt.bufPrint(&name_buf, "branch-{d}", .{id});
        var want_buf: [32]u8 = undefined;
        const want = try std.fmt.bufPrint(&want_buf, "v-{d}-24", .{id});
        try testing.expectEqualStrings(want, (try s.engine.get(branch, "k")).?);
    }
    try s.engine.checkIndex();
    try s.waitForOpenConnections(0);
}

test "connections beyond the limit are refused, and a slot frees up when a client leaves" {
    const s = try TestServer.start(.{ .port = 0, .max_connections = 1 });
    defer s.destroy();

    {
        var first: TestClient = undefined;
        try first.connect(s.port());
        defer first.close();
        try first.expect(&.{"PING"}, "+PONG\r\n");

        var second: TestClient = undefined;
        try second.connect(s.port());
        defer second.close();
        try second.expectReply("-ERR max number of clients reached\r\n");
        try second.expectClosed();
        // The first client is unaffected.
        try first.expect(&.{"PING"}, "+PONG\r\n");
    }

    try s.waitForOpenConnections(0);
    var third: TestClient = undefined;
    try third.connect(s.port());
    defer third.close();
    try third.expect(&.{"PING"}, "+PONG\r\n");
}

// --- bad clients -------------------------------------------------------------------

test "a malformed request gets an error and a closed connection; others are unaffected" {
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();
    var good: TestClient = undefined;
    var bad: TestClient = undefined;
    try good.connect(s.port());
    defer good.close();
    try bad.connect(s.port());
    defer bad.close();

    try good.expect(&.{ "SET", "k", "v" }, ok);
    try bad.send("*1\r\n$3\r\nfoobar\r\n");
    const prefix = "-ERR Protocol error: ";
    var got: [prefix.len]u8 = undefined;
    try bad.reader.interface.readSliceAll(&got);
    try testing.expectEqualStrings(prefix, &got);
    // The rest of the line, then end of stream.
    const line = try bad.reader.interface.takeDelimiterInclusive('\n');
    try testing.expect(std.mem.endsWith(u8, line, "\r\n"));
    try bad.expectClosed();

    try good.expect(&.{ "GET", "k" }, "$1\r\nv\r\n");
    try s.waitForOpenConnections(1);
}

test "a client that disconnects in the middle of a command leaves no trace" {
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();

    {
        var quitter: TestClient = undefined;
        try quitter.connect(s.port());
        // Half of a SET, with a value of 100 bytes of which 10 arrive.
        try quitter.send("*3\r\n$3\r\nSET\r\n$1\r\nk\r\n$100\r\n0123456789");
        quitter.close();
    }
    try s.waitForOpenConnections(0);

    var c: TestClient = undefined;
    try c.connect(s.port());
    defer c.close();
    try c.expect(&.{ "GET", "k" }, nil);
    try c.expect(&.{ "SET", "k", "v" }, ok);
}

test "a client that disconnects without reading its replies does not hurt the server" {
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();

    var setup: TestClient = undefined;
    try setup.connect(s.port());
    defer setup.close();
    const value = try testing.allocator.alloc(u8, 16 * 1024);
    defer testing.allocator.free(value);
    @memset(value, 'x');
    try setup.command(&.{ "SET", "big", value });
    try setup.expectReply(ok);

    // 3000 GETs of 16 KiB is about 48 MiB of replies, far more than the socket buffers
    // hold: the server is blocked writing when the client vanishes.
    const get = try support.encode(&.{ "GET", "big" });
    defer testing.allocator.free(get);
    var batch: std.ArrayList(u8) = .empty;
    defer batch.deinit(testing.allocator);
    for (0..3000) |_| try batch.appendSlice(testing.allocator, get);

    var quitter: TestClient = undefined;
    try quitter.connect(s.port());
    try quitter.send(batch.items);
    try io.sleep(.fromMilliseconds(50), .awake);
    quitter.close();

    try s.waitForOpenConnections(1);
    try setup.expect(&.{ "GET", "missing" }, nil);
    var fresh: TestClient = undefined;
    try fresh.connect(s.port());
    defer fresh.close();
    try fresh.expect(&.{ "PING", "still alive" }, "$11\r\nstill alive\r\n");
}

test "many clients connect and drop abruptly" {
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();

    for (0..50) |i| {
        var c: TestClient = undefined;
        try c.connect(s.port());
        // Some say nothing, some send half a command, some a whole one.
        switch (i % 3) {
            0 => {},
            1 => try c.send("*2\r\n$3\r\nGET\r\n$5\r\nab"),
            else => try c.command(&.{ "SET", "k", "v" }),
        }
        c.close();
    }
    try s.waitForOpenConnections(0);

    var c: TestClient = undefined;
    try c.connect(s.port());
    defer c.close();
    try c.expect(&.{"PING"}, "+PONG\r\n");
}

// --- lifecycle ---------------------------------------------------------------------

test "stopping the server closes open connections and frees everything" {
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();
    var a: TestClient = undefined;
    var b: TestClient = undefined;
    try a.connect(s.port());
    defer a.close();
    try b.connect(s.port());
    defer b.close();
    try a.expect(&.{ "SET", "k", "v" }, ok);
    try b.expect(&.{"PING"}, "+PONG\r\n");
    // `b` is mid-command when the server goes away.
    try b.send("*3\r\n$3\r\nSET\r\n$1\r\nk\r\n");
    try io.sleep(.fromMilliseconds(25), .awake);

    s.stop();
    try a.expectClosed();
    try b.expectClosed();
    try testing.expectEqual(@as(usize, 0), s.server.open_connections.load(.monotonic));
    // The engine outlives the server and is unchanged by the unfinished command.
    try testing.expectEqualStrings("v", (try s.engine.get("main", "k")).?);
    // (testing.allocator verifies at the end of the test that nothing leaked.)
}

test "a second server cannot take over a port that is in use" {
    const s = try TestServer.start(.{ .port = 0 });
    defer s.destroy();

    var other = try Engine.init(testing.allocator);
    defer other.deinit();
    try testing.expectError(error.AddressInUse, Server.init(testing.allocator, io, &other, .{ .port = s.port() }));
}

test "an invalid address is reported" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    try testing.expectError(error.InvalidAddress, Server.init(testing.allocator, io, &engine, .{ .address = "not an address", .port = 0 }));
    try testing.expectError(error.InvalidAddress, Server.init(testing.allocator, io, &engine, .{ .address = "", .port = 0 }));
}
