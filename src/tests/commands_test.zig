//! Commands, sessions and the connection loop, tested without sockets: bytes go into a
//! `Connection` and replies are compared as exact RESP bytes. This is the same code path
//! the TCP server runs (see `server_test.zig` for the sockets themselves).

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Engine = @import("../engine/engine.zig");
const index = @import("../engine/index.zig");
const Connection = @import("../server/connection.zig");
const support = @import("server_support.zig");

const main = Engine.default_branch;

/// A simulated client: a `Connection` plus the replies it has produced.
const Client = struct {
    conn: Connection,
    out: Io.Writer.Allocating,
    replies: std.ArrayList(u8) = .empty,
    closed: bool = false,

    fn init() !Client {
        return .{
            .conn = try Connection.init(testing.allocator, .{}),
            .out = .init(testing.allocator),
        };
    }

    fn deinit(c: *Client) void {
        c.replies.deinit(testing.allocator);
        c.out.deinit();
        c.conn.deinit();
    }

    /// Delivers raw bytes as if they had arrived in one read, runs every command that
    /// is now complete, and returns the replies produced by this call.
    fn send(c: *Client, engine: *Engine, bytes: []const u8) ![]const u8 {
        c.replies.clearRetainingCapacity();
        try c.conn.feed(bytes);
        while (true) {
            const status = try c.conn.process(engine, &c.out);
            try c.replies.appendSlice(testing.allocator, c.out.written());
            c.out.clearRetainingCapacity();
            switch (status) {
                .output_full => {},
                .need_input => break,
                .close => {
                    c.closed = true;
                    break;
                },
            }
        }
        return c.replies.items;
    }

    /// Sends one command, encoded as a RESP array of bulk strings.
    fn run(c: *Client, engine: *Engine, args: []const []const u8) ![]const u8 {
        const request = try encode(args);
        defer testing.allocator.free(request);
        return c.send(engine, request);
    }

    fn expect(c: *Client, engine: *Engine, args: []const []const u8, expected: []const u8) !void {
        try testing.expectEqualStrings(expected, try c.run(engine, args));
    }
};

const encode = support.encode;

const ok = "+OK\r\n";
const nil = "$-1\r\n";

fn sameVersion(engine: *const Engine, a: []const u8, b: []const u8) bool {
    return index.Index.sameVersion(engine.branches.get(a).?.root, engine.branches.get(b).?.root);
}

// --- SET, GET, DEL ---------------------------------------------------------------

test "SET then GET" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{ "SET", "foo", "bar" }, ok);
    try c.expect(&engine, &.{ "GET", "foo" }, "$3\r\nbar\r\n");
    // The write really went to the engine's main branch.
    try testing.expectEqualStrings("bar", (try engine.get(main, "foo")).?);
}

test "GET of a missing key is null" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{ "GET", "nope" }, nil);
}

test "SET overwrites; values may be empty, contain spaces or arbitrary bytes" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{ "SET", "k", "one" }, ok);
    try c.expect(&engine, &.{ "SET", "k", "two words" }, ok);
    try c.expect(&engine, &.{ "GET", "k" }, "$9\r\ntwo words\r\n");

    try c.expect(&engine, &.{ "SET", "k", "" }, ok);
    try c.expect(&engine, &.{ "GET", "k" }, "$0\r\n\r\n");

    const binary = "a\r\n\x00\xff*3\r\n$1\r\nx";
    try c.expect(&engine, &.{ "SET", "k", binary }, ok);
    try c.expect(&engine, &.{ "GET", "k" }, "$" ++ "14" ++ "\r\n" ++ binary ++ "\r\n");

    // Keys are arbitrary bytes too, including spaces and the empty key.
    try c.expect(&engine, &.{ "SET", "a key", "v" }, ok);
    try c.expect(&engine, &.{ "GET", "a key" }, "$1\r\nv\r\n");
    try c.expect(&engine, &.{ "SET", "", "empty" }, ok);
    try c.expect(&engine, &.{ "GET", "" }, "$5\r\nempty\r\n");
}

test "DEL returns 1 if the key existed and 0 if not" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{ "SET", "k", "v" }, ok);
    try c.expect(&engine, &.{ "DEL", "k" }, ":1\r\n");
    try c.expect(&engine, &.{ "GET", "k" }, nil);
    try c.expect(&engine, &.{ "DEL", "k" }, ":0\r\n");
    try c.expect(&engine, &.{ "DEL", "never-set" }, ":0\r\n");
    try testing.expectEqual(@as(usize, 0), try engine.dbsize(main));
}

test "command names are case-insensitive, keys are not" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{ "set", "Key", "v" }, ok);
    try c.expect(&engine, &.{ "GeT", "Key" }, "$1\r\nv\r\n");
    try c.expect(&engine, &.{ "GET", "key" }, nil);
    try c.expect(&engine, &.{ "dEl", "Key" }, ":1\r\n");
}

// --- BRANCH and USE --------------------------------------------------------------

test "BRANCH creates a branch with the contents of the selected one, sharing structure" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{ "SET", "a", "1" }, ok);
    try c.expect(&engine, &.{ "SET", "b", "2" }, ok);
    try c.expect(&engine, &.{ "BRANCH", "dev" }, ok);

    try testing.expect(engine.hasBranch("dev"));
    // The engine's branch: the same version, not a copy.
    try testing.expect(sameVersion(&engine, main, "dev"));
    // BRANCH does not select the new branch.
    try c.expect(&engine, &.{ "SET", "c", "3" }, ok);
    try testing.expectEqualStrings("3", (try engine.get(main, "c")).?);
    try testing.expect((try engine.get("dev", "c")) == null);

    try c.expect(&engine, &.{ "USE", "dev" }, ok);
    try c.expect(&engine, &.{ "GET", "a" }, "$1\r\n1\r\n");
    try c.expect(&engine, &.{ "GET", "b" }, "$1\r\n2\r\n");
    try c.expect(&engine, &.{ "GET", "c" }, nil);
    try engine.checkIndex();
}

test "BRANCH is based on the connection's selected branch, not on main" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{ "SET", "k", "main-value" }, ok);
    try c.expect(&engine, &.{ "BRANCH", "dev" }, ok);
    try c.expect(&engine, &.{ "USE", "dev" }, ok);
    try c.expect(&engine, &.{ "SET", "k", "dev-value" }, ok);
    try c.expect(&engine, &.{ "BRANCH", "dev2" }, ok); // from dev

    try c.expect(&engine, &.{ "USE", "dev2" }, ok);
    try c.expect(&engine, &.{ "GET", "k" }, "$9\r\ndev-value\r\n");
    try testing.expectEqualStrings("main-value", (try engine.get(main, "k")).?);
    try testing.expect(sameVersion(&engine, "dev", "dev2"));
    try testing.expect(!sameVersion(&engine, main, "dev2"));
}

test "BRANCH with a name that already exists is an error and changes nothing" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{ "SET", "k", "v" }, ok);
    try c.expect(&engine, &.{ "BRANCH", "dev" }, ok);
    try c.expect(&engine, &.{ "BRANCH", "dev" }, "-ERR branch 'dev' already exists\r\n");
    try c.expect(&engine, &.{ "BRANCH", "main" }, "-ERR branch 'main' already exists\r\n");

    try testing.expectEqual(@as(usize, 2), engine.branchCount());
    try c.expect(&engine, &.{ "GET", "k" }, "$1\r\nv\r\n");
    try engine.checkIndex();
}

test "USE selects an existing branch; unknown branches are an error and keep the selection" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{ "USE", "ghost" }, "-ERR branch 'ghost' does not exist\r\n");
    try c.expect(&engine, &.{ "USE", "main" }, ok);

    try c.expect(&engine, &.{ "BRANCH", "dev" }, ok);
    try c.expect(&engine, &.{ "USE", "dev" }, ok);
    try c.expect(&engine, &.{ "USE", "ghost" }, "-ERR branch 'ghost' does not exist\r\n");
    // Still on dev.
    try c.expect(&engine, &.{ "SET", "k", "v" }, ok);
    try testing.expectEqualStrings("v", (try engine.get("dev", "k")).?);
    try testing.expect((try engine.get(main, "k")) == null);
    // Branch names are case-sensitive.
    try c.expect(&engine, &.{ "USE", "DEV" }, "-ERR branch 'DEV' does not exist\r\n");
}

test "a branch deleted by the host while selected gives errors, and USE recovers" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{ "BRANCH", "dev" }, ok);
    try c.expect(&engine, &.{ "USE", "dev" }, ok);
    try engine.deleteBranch("dev");

    const gone = "-ERR branch 'dev' does not exist\r\n";
    try c.expect(&engine, &.{ "GET", "k" }, gone);
    try c.expect(&engine, &.{ "SET", "k", "v" }, gone);
    try c.expect(&engine, &.{ "DEL", "k" }, gone);
    try c.expect(&engine, &.{ "BRANCH", "x" }, gone);
    try c.expect(&engine, &.{ "USE", "main" }, ok);
    try c.expect(&engine, &.{ "SET", "k", "v" }, ok);
}

// --- isolation and connection-local selection --------------------------------------

test "branches are isolated: the example from the specification" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var a = try Client.init();
    defer a.deinit();
    var b = try Client.init();
    defer b.deinit();

    try a.expect(&engine, &.{ "SET", "key", "hello" }, ok);
    try a.expect(&engine, &.{ "BRANCH", "dev" }, ok);
    try a.expect(&engine, &.{ "USE", "dev" }, ok);
    try a.expect(&engine, &.{ "SET", "key", "world" }, ok);
    try a.expect(&engine, &.{ "GET", "key" }, "$5\r\nworld\r\n");

    // Client B never selected anything: still on main.
    try b.expect(&engine, &.{ "GET", "key" }, "$5\r\nhello\r\n");

    // Deleting on dev does not touch main, and vice versa.
    try a.expect(&engine, &.{ "DEL", "key" }, ":1\r\n");
    try a.expect(&engine, &.{ "GET", "key" }, nil);
    try b.expect(&engine, &.{ "GET", "key" }, "$5\r\nhello\r\n");
    try b.expect(&engine, &.{ "SET", "only-main", "1" }, ok);
    try a.expect(&engine, &.{ "GET", "only-main" }, nil);
    try engine.checkIndex();
}

test "branch selection is per connection" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var a = try Client.init();
    defer a.deinit();
    var b = try Client.init();
    defer b.deinit();

    try a.expect(&engine, &.{ "BRANCH", "dev" }, ok);
    try a.expect(&engine, &.{ "USE", "dev" }, ok);
    try a.expect(&engine, &.{ "SET", "k", "from-a" }, ok);

    // B's writes land on main although A selected dev earlier.
    try b.expect(&engine, &.{ "SET", "k", "from-b" }, ok);
    try testing.expectEqualStrings("from-b", (try engine.get(main, "k")).?);
    try testing.expectEqualStrings("from-a", (try engine.get("dev", "k")).?);

    // B moves to dev; A is unaffected and stays there.
    try b.expect(&engine, &.{ "USE", "dev" }, ok);
    try b.expect(&engine, &.{ "GET", "k" }, "$6\r\nfrom-a\r\n");
    try a.expect(&engine, &.{ "USE", "main" }, ok);
    try b.expect(&engine, &.{ "GET", "k" }, "$6\r\nfrom-a\r\n");
    try a.expect(&engine, &.{ "GET", "k" }, "$6\r\nfrom-b\r\n");

    // A connection opened later starts on main, whatever the others selected.
    var late = try Client.init();
    defer late.deinit();
    try late.expect(&engine, &.{ "GET", "k" }, "$6\r\nfrom-b\r\n");
}

test "branches created by one connection are visible to the others" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var a = try Client.init();
    defer a.deinit();
    var b = try Client.init();
    defer b.deinit();

    try b.expect(&engine, &.{ "USE", "dev" }, "-ERR branch 'dev' does not exist\r\n");
    try a.expect(&engine, &.{ "BRANCH", "dev" }, ok);
    try b.expect(&engine, &.{ "USE", "dev" }, ok);
    try b.expect(&engine, &.{ "BRANCH", "dev" }, "-ERR branch 'dev' already exists\r\n");
}

// --- invalid commands and arguments ------------------------------------------------

test "unknown commands are errors and the connection stays usable" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{"FLUSHALL"}, "-ERR unknown command 'FLUSHALL'\r\n");
    try c.expect(&engine, &.{ "MGET", "a", "b" }, "-ERR unknown command 'MGET'\r\n");
    try c.expect(&engine, &.{""}, "-ERR unknown command ''\r\n");
    try testing.expect(!c.closed);
    try c.expect(&engine, &.{ "SET", "k", "v" }, ok);
}

test "an unknown command name cannot break the reply framing or be echoed without limit" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    const reply = try c.run(&engine, &.{"evil\r\n+OK\r\nname"});
    try testing.expectEqualStrings("-ERR unknown command 'evil  +OK  name'\r\n", reply);

    const long: [5000]u8 = @splat('x');
    const long_reply = try c.run(&engine, &.{&long});
    try testing.expect(long_reply.len < 200);
    try testing.expect(std.mem.endsWith(u8, long_reply, "'\r\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, long_reply, "\r\n"));
}

test "wrong numbers of arguments" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    const e = "-ERR wrong number of arguments for '";
    try c.expect(&engine, &.{"GET"}, e ++ "get' command\r\n");
    try c.expect(&engine, &.{ "GET", "a", "b" }, e ++ "get' command\r\n");
    try c.expect(&engine, &.{"SET"}, e ++ "set' command\r\n");
    try c.expect(&engine, &.{ "SET", "a" }, e ++ "set' command\r\n");
    try c.expect(&engine, &.{ "SET", "a", "b", "c" }, e ++ "set' command\r\n");
    try c.expect(&engine, &.{"DEL"}, e ++ "del' command\r\n");
    try c.expect(&engine, &.{ "DEL", "a", "b" }, e ++ "del' command\r\n");
    try c.expect(&engine, &.{"BRANCH"}, e ++ "branch' command\r\n");
    try c.expect(&engine, &.{ "BRANCH", "a", "b" }, e ++ "branch' command\r\n");
    try c.expect(&engine, &.{"USE"}, e ++ "use' command\r\n");
    try c.expect(&engine, &.{ "USE", "a", "b" }, e ++ "use' command\r\n");
    try c.expect(&engine, &.{ "BRANCHES", "a" }, e ++ "branches' command\r\n");
    try c.expect(&engine, &.{"DELBRANCH"}, e ++ "delbranch' command\r\n");
    try c.expect(&engine, &.{ "DELBRANCH", "a", "b" }, e ++ "delbranch' command\r\n");
    try c.expect(&engine, &.{"ECHO"}, e ++ "echo' command\r\n");
    try c.expect(&engine, &.{ "ECHO", "a", "b" }, e ++ "echo' command\r\n");
    try c.expect(&engine, &.{ "HELLO", "2", "AUTH" }, e ++ "hello' command\r\n");
    try c.expect(&engine, &.{ "PING", "a", "b" }, e ++ "ping' command\r\n");
    try c.expect(&engine, &.{ "QUIT", "now" }, e ++ "quit' command\r\n");

    // Nothing was executed and the connection is still open.
    try testing.expectEqual(@as(usize, 1), engine.branchCount());
    try testing.expectEqual(@as(usize, 0), try engine.dbsize(main));
    try testing.expect(!c.closed);
}

// --- BRANCHES and DELBRANCH -----------------------------------------------------------

test "BRANCHES lists every branch, sorted" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{"BRANCHES"}, "*1\r\n$4\r\nmain\r\n");
    try c.expect(&engine, &.{ "BRANCH", "zeta" }, ok);
    try c.expect(&engine, &.{ "BRANCH", "alpha" }, ok);
    try c.expect(&engine, &.{ "BRANCH", "Beta" }, ok);
    try c.expect(&engine, &.{"branches"}, "*4\r\n$4\r\nBeta\r\n$5\r\nalpha\r\n$4\r\nmain\r\n$4\r\nzeta\r\n");
}

test "BRANCHES is the same for every connection" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var a = try Client.init();
    defer a.deinit();
    var b = try Client.init();
    defer b.deinit();

    try a.expect(&engine, &.{ "BRANCH", "dev" }, ok);
    try a.expect(&engine, &.{ "USE", "dev" }, ok);
    const from_a = try testing.allocator.dupe(u8, try a.run(&engine, &.{"BRANCHES"}));
    defer testing.allocator.free(from_a);
    try b.expect(&engine, &.{"BRANCHES"}, from_a);
    try testing.expectEqualStrings("*2\r\n$3\r\ndev\r\n$4\r\nmain\r\n", from_a);
}

test "DELBRANCH removes a branch and returns what it owned" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    for (0..200) |i| {
        var key: [16]u8 = undefined;
        _ = try c.run(&engine, &.{ "SET", try std.fmt.bufPrint(&key, "key-{d}", .{i}), "value" });
    }
    const live_before = engine.index.stats.liveBytes();
    try c.expect(&engine, &.{ "BRANCH", "dev" }, ok);
    try c.expect(&engine, &.{ "USE", "dev" }, ok);
    for (0..200) |i| {
        var key: [16]u8 = undefined;
        _ = try c.run(&engine, &.{ "SET", try std.fmt.bufPrint(&key, "key-{d}", .{i}), "diverged" });
    }
    try testing.expect(engine.index.stats.liveBytes() > live_before);
    try c.expect(&engine, &.{ "USE", "main" }, ok);

    try c.expect(&engine, &.{ "DELBRANCH", "dev" }, ok);
    try testing.expect(!engine.hasBranch("dev"));
    try c.expect(&engine, &.{"BRANCHES"}, "*1\r\n$4\r\nmain\r\n");
    // Everything dev had to itself was freed; main is untouched.
    try testing.expectEqual(live_before, engine.index.stats.liveBytes());
    try c.expect(&engine, &.{ "GET", "key-7" }, "$5\r\nvalue\r\n");
    try engine.checkIndex();
}

test "DELBRANCH of a missing branch, of main, or of the connection's own branch is refused" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{ "DELBRANCH", "ghost" }, "-ERR branch 'ghost' does not exist\r\n");
    try c.expect(&engine, &.{ "DELBRANCH", "main" }, "-ERR cannot delete the default branch 'main'\r\n");

    try c.expect(&engine, &.{ "BRANCH", "dev" }, ok);
    try c.expect(&engine, &.{ "USE", "dev" }, ok);
    try c.expect(&engine, &.{ "DELBRANCH", "dev" }, "-ERR cannot delete the branch selected by this connection; USE another branch first\r\n");
    try testing.expect(engine.hasBranch("dev"));
    // The connection is unaffected by the refusals.
    try c.expect(&engine, &.{ "SET", "k", "v" }, ok);
    try testing.expectEqual(@as(usize, 2), engine.branchCount());
    // main stays protected even when it is not the selected branch.
    try c.expect(&engine, &.{ "DELBRANCH", "main" }, "-ERR cannot delete the default branch 'main'\r\n");
}

test "a branch deleted by one connection gives errors to another that had it selected, until USE" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var a = try Client.init();
    defer a.deinit();
    var b = try Client.init();
    defer b.deinit();

    try a.expect(&engine, &.{ "BRANCH", "dev" }, ok);
    try b.expect(&engine, &.{ "USE", "dev" }, ok);
    try b.expect(&engine, &.{ "SET", "k", "v" }, ok);

    try a.expect(&engine, &.{ "DELBRANCH", "dev" }, ok);
    const gone = "-ERR branch 'dev' does not exist\r\n";
    try b.expect(&engine, &.{ "GET", "k" }, gone);
    try b.expect(&engine, &.{ "SET", "k", "v" }, gone);
    try b.expect(&engine, &.{ "DELBRANCH", "dev" }, gone);
    try b.expect(&engine, &.{ "USE", "main" }, ok);
    try b.expect(&engine, &.{ "GET", "k" }, nil);
    try engine.checkIndex();
}

test "a deleted branch name can be created again, empty of its old data" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{ "SET", "base", "1" }, ok);
    try c.expect(&engine, &.{ "BRANCH", "dev" }, ok);
    try c.expect(&engine, &.{ "USE", "dev" }, ok);
    try c.expect(&engine, &.{ "SET", "only-dev", "x" }, ok);
    try c.expect(&engine, &.{ "USE", "main" }, ok);
    try c.expect(&engine, &.{ "DELBRANCH", "dev" }, ok);

    try c.expect(&engine, &.{ "BRANCH", "dev" }, ok);
    try c.expect(&engine, &.{ "USE", "dev" }, ok);
    try c.expect(&engine, &.{ "GET", "only-dev" }, nil);
    try c.expect(&engine, &.{ "GET", "base" }, "$1\r\n1\r\n");
}

test "deleting a branch that others were created from does not affect them" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{ "SET", "k", "main" }, ok);
    try c.expect(&engine, &.{ "BRANCH", "a" }, ok);
    try c.expect(&engine, &.{ "USE", "a" }, ok);
    try c.expect(&engine, &.{ "SET", "k", "from-a" }, ok);
    try c.expect(&engine, &.{ "BRANCH", "b" }, ok); // b is made from a
    try c.expect(&engine, &.{ "USE", "main" }, ok);
    try c.expect(&engine, &.{ "DELBRANCH", "a" }, ok);

    try c.expect(&engine, &.{ "USE", "b" }, ok);
    try c.expect(&engine, &.{ "GET", "k" }, "$6\r\nfrom-a\r\n");
    try engine.checkIndex();
}

// --- ECHO and HELLO ------------------------------------------------------------------

test "ECHO returns its argument, whatever the bytes" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{ "ECHO", "hello world" }, "$11\r\nhello world\r\n");
    try c.expect(&engine, &.{ "echo", "" }, "$0\r\n\r\n");
    try c.expect(&engine, &.{ "ECHO", "a\r\n\x00\xff" }, "$5\r\na\r\n\x00\xff\r\n");
}

test "HELLO confirms RESP2 and refuses RESP3" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    const info = "*6\r\n$6\r\nserver\r\n$7\r\nramusdb\r\n$5\r\nproto\r\n:2\r\n$4\r\nmode\r\n$10\r\nstandalone\r\n";
    try c.expect(&engine, &.{"HELLO"}, info);
    try c.expect(&engine, &.{ "HELLO", "2" }, info);
    try c.expect(&engine, &.{ "HELLO", "3" }, "-NOPROTO sorry, this protocol version is not supported\r\n");
    try c.expect(&engine, &.{ "HELLO", "1" }, "-NOPROTO sorry, this protocol version is not supported\r\n");
    try c.expect(&engine, &.{ "HELLO", "two" }, "-ERR Protocol version is not an integer or out of range\r\n");
    // The connection keeps working in RESP2 after a refused HELLO.
    try c.expect(&engine, &.{ "SET", "k", "v" }, ok);
}

// --- inline commands -----------------------------------------------------------------

test "inline commands run like array commands" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try testing.expectEqualStrings("+PONG\r\n", try c.send(&engine, "PING\r\n"));
    try testing.expectEqualStrings(ok, try c.send(&engine, "SET foo bar\r\n"));
    try testing.expectEqualStrings("$3\r\nbar\r\n", try c.send(&engine, "get foo\n"));
    try testing.expectEqualStrings(ok, try c.send(&engine, "SET \"two words\" \"hello world\"\r\n"));
    try testing.expectEqualStrings("$11\r\nhello world\r\n", try c.send(&engine, "GET 'two words'\r\n"));
    try testing.expectEqualStrings("$3\r\nbar\r\n", try c.run(&engine, &.{ "GET", "foo" }));
    try testing.expectEqualStrings("-ERR unknown command '+OK'\r\n", try c.send(&engine, "+OK\r\n"));
    try testing.expectEqualStrings("-ERR wrong number of arguments for 'get' command\r\n", try c.send(&engine, "GET\r\n"));
}

test "inline escapes give binary-safe values" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try testing.expectEqualStrings(ok, try c.send(&engine, "SET k \"a\\r\\n\\x00\\xff\\\"\"\r\n"));
    try testing.expectEqualStrings("a\r\n\x00\xff\"", (try engine.get(main, "k")).?);
}

test "redis-cli --pipe's closing ECHO gets its bulk reply" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    const reply = try c.send(&engine, "*3\r\n$3\r\nSET\r\n$1\r\nk\r\n$1\r\nv\r\nECHO 0123456789abcdefghij\r\n");
    try testing.expectEqualStrings(ok ++ "$20\r\n0123456789abcdefghij\r\n", reply);
}

test "blank inline lines are ignored" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try testing.expectEqualStrings("", try c.send(&engine, "\r\n\n  \r\n"));
    try testing.expectEqualStrings("+PONG\r\n", try c.send(&engine, "\r\nPING\r\n\r\n"));
}

test "an inline command with unbalanced quotes closes the connection" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    const reply = try c.send(&engine, "SET k \"oops\r\n");
    try testing.expectEqualStrings("-ERR Protocol error: unbalanced quotes in request\r\n", reply);
    try testing.expect(c.closed);
    try testing.expect((try engine.get(main, "k")) == null);
}

test "every way of splitting a stream of inline and array commands into two reads" {
    const stream =
        "SET \"k k\" \"v\\x20v\"\r\n" ++
        "*2\r\n$3\r\nGET\r\n$3\r\nk k\r\n" ++
        "get 'k k'\n" ++
        "\r\n" ++
        "BRANCH b\r\n" ++
        "*2\r\n$3\r\nUSE\r\n$1\r\nb\r\n" ++
        "DEL \"k k\"\r\n" ++
        "GET \"k k\"\r\n";
    const expected = ok ++ "$3\r\nv v\r\n" ++ "$3\r\nv v\r\n" ++ ok ++ ok ++ ":1\r\n" ++ nil;

    var split: usize = 0;
    while (split <= stream.len) : (split += 1) {
        var engine = try Engine.init(testing.allocator);
        defer engine.deinit();
        var c = try Client.init();
        defer c.deinit();

        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(testing.allocator);
        try got.appendSlice(testing.allocator, try c.send(&engine, stream[0..split]));
        try got.appendSlice(testing.allocator, try c.send(&engine, stream[split..]));
        try testing.expectEqualStrings(expected, got.items);
    }
}

// --- PING and QUIT -----------------------------------------------------------------

test "PING" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try c.expect(&engine, &.{"PING"}, "+PONG\r\n");
    try c.expect(&engine, &.{ "ping", "hello world" }, "$11\r\nhello world\r\n");
}

test "QUIT replies +OK and closes; later bytes are not executed" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    const reply = try c.send(&engine, "*1\r\n$4\r\nQUIT\r\n*3\r\n$3\r\nSET\r\n$1\r\nk\r\n$1\r\nv\r\n");
    try testing.expectEqualStrings(ok, reply);
    try testing.expect(c.closed);
    try testing.expect((try engine.get(main, "k")) == null);
}

// --- the connection loop: framing --------------------------------------------------

test "multiple commands in one read get their replies in order" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    const batch =
        "*3\r\n$3\r\nSET\r\n$1\r\na\r\n$1\r\n1\r\n" ++
        "*2\r\n$3\r\nGET\r\n$1\r\na\r\n" ++
        "*2\r\n$3\r\nGET\r\n$7\r\nmissing\r\n" ++
        "*2\r\n$3\r\nDEL\r\n$1\r\na\r\n" ++
        "*1\r\n$4\r\nPING\r\n" ++
        "*2\r\n$6\r\nBRANCH\r\n$3\r\ndev\r\n";
    const expected = ok ++ "$1\r\n1\r\n" ++ nil ++ ":1\r\n" ++ "+PONG\r\n" ++ ok;
    try testing.expectEqualStrings(expected, try c.send(&engine, batch));
}

test "a command split across reads is executed when its last byte arrives" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    const request = "*3\r\n$3\r\nSET\r\n$3\r\nfoo\r\n$11\r\nhello world\r\n";
    for (request[0 .. request.len - 1]) |byte| {
        try testing.expectEqualStrings("", try c.send(&engine, &.{byte}));
    }
    // Nothing has been executed yet.
    try testing.expect((try engine.get(main, "foo")) == null);
    try testing.expectEqualStrings(ok, try c.send(&engine, request[request.len - 1 ..]));
    try testing.expectEqualStrings("hello world", (try engine.get(main, "foo")).?);
}

test "reads that end in the middle of a command, with complete commands before it" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    const get_a = "*2\r\n$3\r\nGET\r\n$1\r\na\r\n";
    const set_a = "*3\r\n$3\r\nSET\r\n$1\r\na\r\n$1\r\n1\r\n";

    // Read 1: a complete SET and half of a GET. Read 2: the rest of the GET and half of
    // another GET. Read 3: the rest.
    try testing.expectEqualStrings(ok, try c.send(&engine, set_a ++ get_a[0..10]));
    try testing.expectEqualStrings("$1\r\n1\r\n", try c.send(&engine, get_a[10..] ++ get_a[0..5]));
    try testing.expectEqualStrings("$1\r\n1\r\n", try c.send(&engine, get_a[5..]));
}

test "every way of splitting a pipelined stream into two reads gives the same replies" {
    const stream =
        "*3\r\n$3\r\nSET\r\n$3\r\nk k\r\n$3\r\n\r\n\x00\r\n" ++
        "*2\r\n$3\r\nGET\r\n$3\r\nk k\r\n" ++
        "*2\r\n$6\r\nBRANCH\r\n$1\r\nb\r\n" ++
        "*2\r\n$3\r\nUSE\r\n$1\r\nb\r\n" ++
        "*2\r\n$3\r\nDEL\r\n$3\r\nk k\r\n" ++
        "*2\r\n$3\r\nGET\r\n$3\r\nk k\r\n";
    const expected = ok ++ "$3\r\n\r\n\x00\r\n" ++ ok ++ ok ++ ":1\r\n" ++ nil;

    var split: usize = 0;
    while (split <= stream.len) : (split += 1) {
        var engine = try Engine.init(testing.allocator);
        defer engine.deinit();
        var c = try Client.init();
        defer c.deinit();

        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(testing.allocator);
        try got.appendSlice(testing.allocator, try c.send(&engine, stream[0..split]));
        try got.appendSlice(testing.allocator, try c.send(&engine, stream[split..]));
        try testing.expectEqualStrings(expected, got.items);
    }
}

test "a large value arriving in small pieces" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    const value = try testing.allocator.alloc(u8, 300_000);
    defer testing.allocator.free(value);
    for (value, 0..) |*b, i| b.* = @truncate(i *% 31 +% 7);

    const request = try encode(&.{ "SET", "big", value });
    defer testing.allocator.free(request);

    var pos: usize = 0;
    while (pos < request.len) {
        const n = @min(1000, request.len - pos);
        const reply = try c.send(&engine, request[pos..][0..n]);
        pos += n;
        try testing.expectEqualStrings(if (pos == request.len) ok else "", reply);
    }
    try testing.expectEqualSlices(u8, value, (try engine.get(main, "big")).?);

    // And read back through the protocol.
    const reply = try c.run(&engine, &.{ "GET", "big" });
    try testing.expect(std.mem.startsWith(u8, reply, "$300000\r\n"));
    try testing.expectEqualSlices(u8, value, reply["$300000\r\n".len..][0..value.len]);
    try testing.expect(std.mem.endsWith(u8, reply, "\r\n"));
}

test "an empty array is ignored" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    try testing.expectEqualStrings("", try c.send(&engine, "*0\r\n"));
    try testing.expectEqualStrings("+PONG\r\n", try c.send(&engine, "*0\r\n*1\r\n$4\r\nPING\r\n*0\r\n"));
}

test "many pipelined commands: replies are flushed in bounded pieces and none are lost" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    const value: [100]u8 = @splat('v');
    try c.expect(&engine, &.{ "SET", "k", &value }, ok);

    const get = "*2\r\n$3\r\nGET\r\n$1\r\nk\r\n";
    const count = 3000;
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(testing.allocator);
    for (0..count) |_| try stream.appendSlice(testing.allocator, get);
    const reply_len = "$100\r\n".len + 100 + 2;

    // Drive `process` by hand to see the statuses.
    try c.conn.feed(stream.items);
    var total: usize = 0;
    var rounds: usize = 0;
    var saw_output_full = false;
    while (true) {
        const status = try c.conn.process(&engine, &c.out);
        // A round may overshoot the threshold by at most one reply.
        try testing.expect(c.out.written().len < Connection.flush_threshold + reply_len);
        total += c.out.written().len;
        c.out.clearRetainingCapacity();
        rounds += 1;
        if (status == .output_full) {
            saw_output_full = true;
            continue;
        }
        try testing.expectEqual(Connection.Status.need_input, status);
        break;
    }
    try testing.expect(saw_output_full);
    try testing.expect(rounds > 1);
    try testing.expectEqual(@as(usize, count * reply_len), total);
}

// --- malformed requests ------------------------------------------------------------

test "a malformed request gets a protocol error and closes the connection" {
    const bad_inputs = [_][]const u8{
        "GET \"foo\r\n", // inline command with an unclosed quote
        "*1\r\n+OK\r\n", // not a bulk string
        "*x\r\n",
        "*1\r\n$-1\r\n",
        "*1\r\n$3\r\nfoobar\r\n",
        "*9999999\r\n", // more arguments than allowed
        "*1\r\n$999999999999\r\n", // bulk longer than allowed
    };
    for (bad_inputs) |input| {
        var engine = try Engine.init(testing.allocator);
        defer engine.deinit();
        var c = try Client.init();
        defer c.deinit();

        const reply = try c.send(&engine, input);
        try testing.expect(std.mem.startsWith(u8, reply, "-ERR Protocol error: "));
        try testing.expect(std.mem.endsWith(u8, reply, "\r\n"));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, reply, "\r\n"));
        try testing.expect(c.closed);
    }
}

test "commands before a malformed request are still executed and answered" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    const reply = try c.send(&engine, "*3\r\n$3\r\nSET\r\n$1\r\nk\r\n$1\r\nv\r\n" ++ "*x\r\n" ++ "*1\r\n$4\r\nPING\r\n");
    try testing.expect(std.mem.startsWith(u8, reply, ok ++ "-ERR Protocol error: "));
    try testing.expect(c.closed);
    try testing.expectEqualStrings("v", (try engine.get(main, "k")).?);
}

test "one connection's protocol error does not disturb another" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var bad = try Client.init();
    defer bad.deinit();
    var good = try Client.init();
    defer good.deinit();

    try good.expect(&engine, &.{ "SET", "k", "v" }, ok);
    _ = try bad.send(&engine, "*x\r\n");
    try testing.expect(bad.closed);
    try good.expect(&engine, &.{ "GET", "k" }, "$1\r\nv\r\n");
}

// --- connection buffer lifecycle ---------------------------------------------------

test "reserve and commit work like feed" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var conn = try Connection.init(testing.allocator, .{});
    defer conn.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const request = "*1\r\n$4\r\nPING\r\n";
    for (0..2) |_| {
        const space = try conn.reserve();
        try testing.expect(space.len >= Connection.read_chunk_len);
        @memcpy(space[0..request.len], request);
        conn.commit(request.len);
        try testing.expectEqual(Connection.Status.need_input, try conn.process(&engine, &out));
    }
    try testing.expectEqualStrings("+PONG\r\n+PONG\r\n", out.written());
}

test "the input buffer of an idle connection does not keep a big request's memory" {
    var engine = try Engine.init(testing.allocator);
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    const value = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(value);
    @memset(value, 'x');
    const request = try encode(&.{ "SET", "big", value });
    defer testing.allocator.free(request);

    try testing.expectEqualStrings(ok, try c.send(&engine, request));
    try testing.expect(c.conn.input.capacity >= value.len);
    // The next read compacts (and releases) the consumed bytes.
    _ = try c.conn.reserve();
    try testing.expect(c.conn.input.capacity <= 64 * 1024 + Connection.read_chunk_len);
}

// --- out of memory -------------------------------------------------------------------

test "out of memory in the engine becomes an error reply and leaves it consistent" {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        var engine = Engine.init(failing.allocator()) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer engine.deinit();
        var c = try Client.init();
        defer c.deinit();

        // Replies may be errors; the point is that nothing crashes or leaks and the
        // engine's reference counts stay exact.
        _ = try c.run(&engine, &.{ "SET", "a", "1" });
        _ = try c.run(&engine, &.{ "BRANCH", "dev" });
        _ = try c.run(&engine, &.{ "USE", "dev" });
        _ = try c.run(&engine, &.{ "SET", "a", "2" });
        _ = try c.run(&engine, &.{ "DEL", "a" });
        // Failures are sticky: stop injecting before verifying (the check allocates).
        const induced = failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        try engine.checkIndex();

        if (!induced) break;
    }
    try testing.expect(fail_index > 3);
}

test "an allocation failure reply is an OOM error" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var engine = try Engine.init(failing.allocator());
    defer engine.deinit();
    var c = try Client.init();
    defer c.deinit();

    // Fail the next allocation, which is the one SET needs.
    failing.fail_index = failing.alloc_index;
    try c.expect(&engine, &.{ "SET", "a", "1" }, "-OOM out of memory\r\n");
    failing.fail_index = std.math.maxInt(usize);
    try c.expect(&engine, &.{ "GET", "a" }, nil);
    try c.expect(&engine, &.{ "SET", "a", "1" }, ok);
    try engine.checkIndex();
}
