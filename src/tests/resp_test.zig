const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const resp = @import("../server/resp.zig");

const limits: resp.Limits = .{};

/// Parses `buf` and returns the result; `args` receives the arguments.
fn parseOne(buf: []const u8, args: *resp.Request) !resp.Result {
    return resp.parse(testing.allocator, buf, limits, args);
}

fn expectArgs(args: []const []const u8, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, args.len);
    for (expected, args) |e, a| try testing.expectEqualStrings(e, a);
}

fn expectInvalid(buf: []const u8) !void {
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);
    const result = try parseOne(buf, &args);
    switch (result) {
        .invalid => {},
        else => {
            std.debug.print("expected invalid, got {any} for {any}\n", .{ result, buf });
            return error.TestExpectedInvalid;
        },
    }
}

test "parses a complete command" {
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);

    const input = "*3\r\n$3\r\nSET\r\n$3\r\nfoo\r\n$3\r\nbar\r\n";
    const result = try parseOne(input, &args);
    try testing.expectEqual(resp.Result{ .complete = input.len }, result);
    try expectArgs(args.items(), &.{ "SET", "foo", "bar" });
}

test "values may contain spaces, CRLF, NUL and any other byte" {
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);

    const tricky = "hello world\r\n*1\r\n$3\r\nfoo\x00\xff end";
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(testing.allocator);
    try input.print(testing.allocator, "*3\r\n$3\r\nSET\r\n$1\r\nk\r\n${d}\r\n{s}\r\n", .{ tricky.len, tricky });

    const result = try parseOne(input.items, &args);
    try testing.expectEqual(resp.Result{ .complete = input.items.len }, result);
    try expectArgs(args.items(), &.{ "SET", "k", tricky });
}

test "empty bulk strings are valid arguments" {
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);

    const result = try parseOne("*3\r\n$3\r\nSET\r\n$0\r\n\r\n$0\r\n\r\n", &args);
    try testing.expect(result == .complete);
    try expectArgs(args.items(), &.{ "SET", "", "" });
}

test "an empty array is a complete command with no arguments" {
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);

    try testing.expectEqual(resp.Result{ .complete = 4 }, try parseOne("*0\r\n", &args));
    try testing.expectEqual(@as(usize, 0), args.items().len);
}

test "an empty buffer is incomplete" {
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);
    try testing.expectEqual(resp.Result{ .incomplete = 1 }, try parseOne("", &args));
}

test "partial reads: every proper prefix is incomplete, the whole input is complete" {
    const input = "*3\r\n$3\r\nSET\r\n$11\r\nhello world\r\n$0\r\n\r\n";
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);

    var len: usize = 0;
    while (len < input.len) : (len += 1) {
        const result = try parseOne(input[0..len], &args);
        switch (result) {
            .incomplete => |need| {
                // The bound is always a real lower bound: more bytes are needed, and
                // never more than the whole request.
                try testing.expect(need > len);
                try testing.expect(need <= input.len);
            },
            else => {
                std.debug.print("prefix of {d} bytes gave {any}\n", .{ len, result });
                return error.TestUnexpectedResult;
            },
        }
    }
    try testing.expectEqual(resp.Result{ .complete = input.len }, try parseOne(input, &args));
    try expectArgs(args.items(), &.{ "SET", "hello world", "" });
}

test "the incomplete bound lets the caller skip re-parsing while a large value arrives" {
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);

    // Header says 1000 bytes of value; only the header has arrived.
    const header = "*2\r\n$3\r\nGET\r\n$1000\r\n";
    const result = try parseOne(header, &args);
    try testing.expectEqual(resp.Result{ .incomplete = header.len + 1000 + 2 }, result);
}

test "multiple commands in one stream" {
    const stream = "*2\r\n$3\r\nGET\r\n$1\r\na\r\n" ++
        "*3\r\n$3\r\nSET\r\n$1\r\nb\r\n$1\r\n2\r\n" ++
        "*1\r\n$4\r\nQUIT\r\n";
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);

    var rest: []const u8 = stream;
    const expected = [_][]const []const u8{
        &.{ "GET", "a" },
        &.{ "SET", "b", "2" },
        &.{"QUIT"},
    };
    for (expected) |want| {
        const result = try parseOne(rest, &args);
        try testing.expect(result == .complete);
        try expectArgs(args.items(), want);
        rest = rest[result.complete..];
    }
    try testing.expectEqual(@as(usize, 0), rest.len);
}

test "bytes after a complete command are not consumed, even if they are a partial next command" {
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);

    const first = "*2\r\n$3\r\nGET\r\n$1\r\na\r\n";
    const result = try parseOne(first ++ "*2\r\n$3\r\nGE", &args);
    try testing.expectEqual(resp.Result{ .complete = first.len }, result);
    try expectArgs(args.items(), &.{ "GET", "a" });
}

test "malformed requests are reported, not crashed on" {
    // Bad array headers.
    try expectInvalid("*\r\n");
    try expectInvalid("*-1\r\n");
    try expectInvalid("*abc\r\n");
    try expectInvalid("*1x\r\n");
    try expectInvalid("*+1\r\n");
    try expectInvalid("* 1\r\n");
    try expectInvalid("*99999999999999999999999999\r\n");
    // Elements that are not bulk strings.
    try expectInvalid("*1\r\n+OK\r\n");
    try expectInvalid("*1\r\n:5\r\n");
    try expectInvalid("*1\r\nGET\r\n");
    // Bad bulk headers.
    try expectInvalid("*1\r\n$\r\n");
    try expectInvalid("*1\r\n$-1\r\n");
    try expectInvalid("*1\r\n$x\r\n");
    try expectInvalid("*1\r\n$99999999999999999999999999\r\n");
    // Bulk length that disagrees with the data.
    try expectInvalid("*1\r\n$3\r\nfoobar\r\n");
    try expectInvalid("*1\r\n$3\r\nfo\r\n\r\n");
    try expectInvalid("*1\r\n$3\r\nfooXY");
}

test "a bare LF is not a line ending" {
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);

    // The header never ends, so the parser keeps waiting for CRLF...
    try testing.expect((try parseOne("*1\n$3\nfoo\n", &args)) == .incomplete);
    // ...until the line is longer than any valid header.
    var long: [100]u8 = undefined;
    @memset(&long, 'x');
    long[0] = '*';
    try expectInvalid(&long);
}

test "limits are enforced" {
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);

    const small: resp.Limits = .{ .max_args = 2, .max_bulk_len = 5, .max_line_len = 8, .max_request_len = 40 };

    // Too many arguments.
    try testing.expect((try resp.parse(testing.allocator, "*3\r\n", small, &args)) == .invalid);
    // Bulk string too long.
    try testing.expect((try resp.parse(testing.allocator, "*1\r\n$6\r\n", small, &args)) == .invalid);
    // Header line that never ends is cut off instead of buffered forever.
    try testing.expect((try resp.parse(testing.allocator, "*1\r\n$00000000000000000000", small, &args)) == .invalid);
    try testing.expect((try resp.parse(testing.allocator, "*00000000000000000000", small, &args)) == .invalid);
    // At the limits is fine.
    const ok = try resp.parse(testing.allocator, "*2\r\n$5\r\nhello\r\n$5\r\nworld\r\n", small, &args);
    try testing.expect(ok == .complete);
    // A request that is within the per-bulk limit but over the request limit.
    const tiny: resp.Limits = .{ .max_request_len = 20 };
    try testing.expect((try resp.parse(testing.allocator, "*1\r\n$100\r\n", tiny, &args)) == .invalid);
}

test "parsing does not leak when the argument list allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var args: resp.Request = .{};
            defer args.deinit(gpa);
            _ = try resp.parse(gpa, "*2\r\n$3\r\nGET\r\n$1\r\na\r\n", .{}, &args);
        }
    }.run, .{});
}

// --- inline commands -----------------------------------------------------------------

fn expectInline(input: []const u8, expected_args: []const []const u8) !void {
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);
    const result = try parseOne(input, &args);
    try testing.expectEqual(resp.Result{ .complete = input.len }, result);
    try expectArgs(args.items(), expected_args);
}

test "inline commands: plain words, any line ending, extra whitespace" {
    try expectInline("PING\r\n", &.{"PING"});
    try expectInline("SET foo bar\r\n", &.{ "SET", "foo", "bar" });
    try expectInline("get foo\n", &.{ "get", "foo" }); // bare LF
    try expectInline("  \t SET   a \t  b  \r\n", &.{ "SET", "a", "b" });
    try expectInline("+OK\r\n", &.{"+OK"}); // not special inline
    try expectInline("$3\r\n", &.{"$3"});
}

test "inline commands: a blank line is an empty command" {
    try expectInline("\r\n", &.{});
    try expectInline("\n", &.{});
    try expectInline("   \r\n", &.{});
}

test "inline commands: quotes keep spaces, and escapes work inside them" {
    try expectInline("SET foo \"hello world\"\r\n", &.{ "SET", "foo", "hello world" });
    try expectInline("SET foo 'hello world'\r\n", &.{ "SET", "foo", "hello world" });
    try expectInline("SET k \"a\\nb\\tc\\r\"\r\n", &.{ "SET", "k", "a\nb\tc\r" });
    try expectInline("SET k \"\\x41\\x00\\xff\"\r\n", &.{ "SET", "k", "A\x00\xff" });
    try expectInline("SET k \"say \\\"hi\\\" \\\\\"\r\n", &.{ "SET", "k", "say \"hi\" \\" });
    try expectInline("SET k 'it\\'s'\r\n", &.{ "SET", "k", "it's" });
    // No escapes in single quotes other than \'.
    try expectInline("SET k 'a\\nb'\r\n", &.{ "SET", "k", "a\\nb" });
    // Empty quoted arguments, and quotes in the middle of a word.
    try expectInline("SET \"\" ''\r\n", &.{ "SET", "", "" });
    try expectInline("ECHO ab\"c d\"\r\n", &.{ "ECHO", "abc d" });
    // An unknown escape is just the character; outside quotes a backslash is literal.
    try expectInline("ECHO \"\\q\"\r\n", &.{ "ECHO", "q" });
    try expectInline("ECHO a\\b\r\n", &.{ "ECHO", "a\\b" });
}

test "inline commands: redis-cli --pipe's closing ECHO" {
    try expectInline("ECHO 0123456789abcdefghij\r\n", &.{ "ECHO", "0123456789abcdefghij" });
}

test "inline commands: unbalanced quotes are a protocol error" {
    try expectInvalid("GET \"foo\r\n");
    try expectInvalid("GET 'foo\r\n");
    try expectInvalid("GET \"foo\"bar\r\n");
    try expectInvalid("GET 'foo'bar\r\n");
    try expectInvalid("GET \"foo\\\"\r\n");
}

test "inline commands: partial reads" {
    const input = "SET \"a b\" c\r\n";
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);

    var len: usize = 0;
    while (len < input.len) : (len += 1) {
        const result = try parseOne(input[0..len], &args);
        switch (result) {
            .incomplete => |need| {
                try testing.expect(need > len);
                try testing.expect(need <= input.len);
            },
            else => return error.TestUnexpectedResult,
        }
    }
    try testing.expectEqual(resp.Result{ .complete = input.len }, try parseOne(input, &args));
}

test "inline commands: the next request is left alone, and forms can be mixed" {
    const stream = "PING\r\n" ++ "*2\r\n$4\r\nECHO\r\n$1\r\nx\r\n" ++ "GET k\nrest";
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);

    var rest: []const u8 = stream;
    const first = try parseOne(rest, &args);
    try testing.expectEqual(resp.Result{ .complete = 6 }, first);
    try expectArgs(args.items(), &.{"PING"});
    rest = rest[first.complete..];

    const second = try parseOne(rest, &args);
    try testing.expect(second == .complete);
    try expectArgs(args.items(), &.{ "ECHO", "x" });
    rest = rest[second.complete..];

    const third = try parseOne(rest, &args);
    try testing.expectEqual(resp.Result{ .complete = 6 }, third);
    try expectArgs(args.items(), &.{ "GET", "k" });
    try testing.expectEqualStrings("rest", rest[third.complete..]);
}

test "inline commands: limits" {
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);

    const small: resp.Limits = .{ .max_inline_len = 16, .max_args = 3 };
    // A line of exactly the limit is fine; one more byte is not.
    try testing.expect((try resp.parse(testing.allocator, "0123456789abcdef\n", small, &args)) == .complete);
    try testing.expect((try resp.parse(testing.allocator, "0123456789abcdefg\n", small, &args)) == .invalid);
    // A line that never ends is cut off instead of buffered forever, but one that may
    // still end is waited for.
    try testing.expect((try resp.parse(testing.allocator, "0123456789abcdefg", small, &args)) == .invalid);
    try testing.expect((try resp.parse(testing.allocator, "0123456789abcdef", small, &args)) == .incomplete);
    // Too many arguments.
    try testing.expect((try resp.parse(testing.allocator, "a b c\n", small, &args)) == .complete);
    try testing.expect((try resp.parse(testing.allocator, "a b c d\n", small, &args)) == .invalid);
}

test "inline commands: arguments stay valid after the whole line is parsed" {
    var args: resp.Request = .{};
    defer args.deinit(testing.allocator);

    // Many escaped arguments, so any reallocation of the scratch buffer would show.
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(testing.allocator);
    for (0..200) |i| try line.print(testing.allocator, "\"\\x{x:0>2}-{d}\" ", .{ i, i });
    try line.appendSlice(testing.allocator, "\r\n");

    try testing.expect((try parseOne(line.items, &args)) == .complete);
    try testing.expectEqual(@as(usize, 200), args.items().len);
    for (args.items(), 0..) |a, i| {
        var want: [16]u8 = undefined;
        const text = try std.fmt.bufPrint(&want, "{c}-{d}", .{ @as(u8, @intCast(i)), i });
        try testing.expectEqualStrings(text, a);
    }
}

test "inline parsing does not leak when an allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var args: resp.Request = .{};
            defer args.deinit(gpa);
            _ = try resp.parse(gpa, "SET \"a b\" c\r\n", .{}, &args);
        }
    }.run, .{});
}

// --- replies ---------------------------------------------------------------------

fn expectEncoded(expected: []const u8, comptime encode: anytype, args: anytype) !void {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try @call(.auto, encode, .{&out.writer} ++ args);
    try testing.expectEqualStrings(expected, out.written());
}

test "array header encoding" {
    try expectEncoded("*0\r\n", resp.writeArrayHeader, .{@as(usize, 0)});
    try expectEncoded("*12\r\n", resp.writeArrayHeader, .{@as(usize, 12)});
}

test "reply encoding" {
    try expectEncoded("+OK\r\n", resp.writeSimple, .{"OK"});
    try expectEncoded("-ERR boom\r\n", resp.writeError, .{"ERR boom"});
    try expectEncoded(":0\r\n", resp.writeInteger, .{@as(i64, 0)});
    try expectEncoded(":1\r\n", resp.writeInteger, .{@as(i64, 1)});
    try expectEncoded(":-42\r\n", resp.writeInteger, .{@as(i64, -42)});
    try expectEncoded("$5\r\nhello\r\n", resp.writeBulk, .{"hello"});
    try expectEncoded("$0\r\n\r\n", resp.writeBulk, .{""});
    try expectEncoded("$-1\r\n", resp.writeNull, .{});
}

test "bulk replies are binary safe" {
    try expectEncoded("$6\r\na\r\n\x00b\xff\r\n", resp.writeBulk, .{"a\r\n\x00b\xff"});
}

test "CR and LF in a simple string or error cannot break the line" {
    try expectEncoded("-ERR bad name 'a  b'\r\n", resp.writeError, .{"ERR bad name 'a\r\nb'"});
    try expectEncoded("+a b c\r\n", resp.writeSimple, .{"a\nb\rc"});
    try expectEncoded("-\r\n", resp.writeError, .{""});
}
