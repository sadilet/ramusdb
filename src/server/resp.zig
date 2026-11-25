//! RESP2: request parsing and reply encoding. Knows nothing about sockets or the engine.
//!
//! Two request forms are accepted, as in Redis. The normal one is an array of bulk
//! strings, which is what `redis-cli` and client libraries send:
//!
//!     *<argc>\r\n  ( $<len>\r\n<len bytes>\r\n ) * argc
//!
//! The other is an *inline command*, a text line (`SET foo "a b"\r\n`) for `telnet`/`nc`
//! and for `redis-cli --pipe`'s closing `ECHO`. A request is inline if it does not start
//! with `*`. Arguments are separated by whitespace; double quotes allow `\n \r \t \b \a
//! \xHH \" \\` escapes and single quotes allow `\'`. The line ends at `\n` (a `\r`
//! before it is dropped). A blank line is an empty command.
//!
//! `parse` is a stateless function over the bytes buffered so far. TCP gives no
//! guarantee that a read ends at a command boundary, so it reports one of three things:
//! the buffer holds no complete command yet (`incomplete`), it starts with one
//! (`complete`, with the number of bytes it occupies) or it is malformed (`invalid`).
//! Bytes after a complete command are not looked at: they may be the next command, or
//! part of it.
//!
//! Replies are encoded with the `write*` functions below.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Limits = struct {
    /// Most arguments in one command, including the command name.
    max_args: usize = 1024,
    /// Longest single bulk string.
    max_bulk_len: usize = 64 * 1024 * 1024,
    /// Longest inline command line (without the line ending).
    max_inline_len: usize = 64 * 1024,
    /// Longest `*<n>` or `$<n>` header line (without the CRLF).
    max_line_len: usize = 64,
    /// Most bytes one request may occupy. Bounds the input buffer: the parser never
    /// asks for more than this.
    max_request_len: usize = 64 * 1024 * 1024 + 4096,
};

pub const Result = union(enum) {
    /// No complete command in the buffer yet. The payload is a lower bound on the
    /// total number of bytes the buffer must hold before parsing again can succeed.
    incomplete: usize,
    /// The buffer starts with a complete command that takes this many bytes. Its
    /// arguments are in the list passed to `parse`.
    complete: usize,
    /// The request is malformed (a static, human-readable reason). The connection
    /// cannot be resynchronized and should be closed.
    invalid: []const u8,
};

/// The arguments of a parsed request, with the storage they may live in. Reuse one
/// `Request` for every call to `parse` on a connection.
pub const Request = struct {
    args: std.ArrayList([]const u8) = .empty,
    /// Unescaped text of inline arguments.
    scratch: std.ArrayList(u8) = .empty,

    /// The arguments of the last request parsed. Bulk-string arguments are slices of
    /// the buffer given to `parse`, inline ones of `scratch`: valid until the buffer is
    /// modified or `parse` is called again.
    pub fn items(self: *const Request) []const []const u8 {
        return self.args.items;
    }

    pub fn deinit(self: *Request, gpa: Allocator) void {
        self.args.deinit(gpa);
        self.scratch.deinit(gpa);
        self.* = undefined;
    }
};

/// Parses one request from the start of `buf`. On `.complete` the arguments are in
/// `request` (cleared first; its capacity is reused between calls).
pub fn parse(
    gpa: Allocator,
    buf: []const u8,
    limits: Limits,
    request: *Request,
) Allocator.Error!Result {
    request.args.clearRetainingCapacity();
    request.scratch.clearRetainingCapacity();
    if (buf.len == 0) return .{ .incomplete = 1 };
    if (buf[0] != '*') return parseInline(gpa, buf, limits, request);
    const args = &request.args;

    var pos: usize = 0;
    const header = switch (readLine(buf, pos, limits)) {
        .incomplete => return .{ .incomplete = buf.len + 1 },
        .invalid => |reason| return .{ .invalid = reason },
        .line => |l| l,
    };
    pos = header.next;
    const argc = parseCount(header.text[1..]) orelse return .{ .invalid = "invalid multibulk length" };
    if (argc > limits.max_args) return .{ .invalid = "invalid multibulk length" };

    try args.ensureTotalCapacity(gpa, argc);
    var i: usize = 0;
    while (i < argc) : (i += 1) {
        if (pos >= buf.len) return .{ .incomplete = pos + 1 };
        if (buf[pos] != '$') return .{ .invalid = "expected '$' before an argument" };

        const bulk_header = switch (readLine(buf, pos, limits)) {
            .incomplete => return .{ .incomplete = buf.len + 1 },
            .invalid => |reason| return .{ .invalid = reason },
            .line => |l| l,
        };
        const len = parseCount(bulk_header.text[1..]) orelse return .{ .invalid = "invalid bulk length" };
        if (len > limits.max_bulk_len) return .{ .invalid = "invalid bulk length" };

        const start = bulk_header.next;
        // `len` is at most `max_bulk_len` and `start` is at most the buffer length,
        // so this cannot overflow.
        const end = start + len;
        const need = end + 2;
        if (need > limits.max_request_len) return .{ .invalid = "request too large" };
        if (buf.len < need) return .{ .incomplete = need };
        if (buf[end] != '\r' or buf[end + 1] != '\n') return .{ .invalid = "bulk string is not terminated by CRLF" };

        args.appendAssumeCapacity(buf[start..end]);
        pos = need;
    }
    return .{ .complete = pos };
}

fn parseInline(gpa: Allocator, buf: []const u8, limits: Limits, request: *Request) Allocator.Error!Result {
    // The line plus its '\n' must fit in this window.
    const window = buf[0..@min(buf.len, limits.max_inline_len + 1)];
    const newline = std.mem.indexOfScalar(u8, window, '\n') orelse {
        if (buf.len > limits.max_inline_len) return .{ .invalid = "too big inline request" };
        return .{ .incomplete = buf.len + 1 };
    };
    var line = buf[0..newline];
    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];

    // An unescaped argument is never longer than its source, so with this capacity the
    // scratch buffer never reallocates and the slices into it stay valid.
    try request.scratch.ensureTotalCapacity(gpa, line.len);
    if (try splitInline(gpa, line, limits, request)) |reason| return .{ .invalid = reason };
    return .{ .complete = newline + 1 };
}

/// Splits an inline line into arguments. Returns a reason if the line is invalid.
fn splitInline(gpa: Allocator, line: []const u8, limits: Limits, request: *Request) Allocator.Error!?[]const u8 {
    const unbalanced = "unbalanced quotes in request";
    const scratch = &request.scratch;
    var i: usize = 0;
    while (true) {
        while (i < line.len and std.ascii.isWhitespace(line[i])) i += 1;
        if (i >= line.len) return null;
        if (request.args.items.len >= limits.max_args) return "too many arguments in inline request";

        const start = scratch.items.len;
        var quote: u8 = 0; // 0: not quoted, otherwise the open quote character
        while (true) {
            if (quote == '"') {
                if (i >= line.len) return unbalanced;
                const c = line[i];
                if (c == '\\' and i + 3 < line.len and line[i + 1] == 'x' and
                    std.ascii.isHex(line[i + 2]) and std.ascii.isHex(line[i + 3]))
                {
                    const hex = [2]u8{ line[i + 2], line[i + 3] };
                    scratch.appendAssumeCapacity(std.fmt.parseInt(u8, &hex, 16) catch unreachable);
                    i += 4;
                } else if (c == '\\' and i + 1 < line.len) {
                    scratch.appendAssumeCapacity(switch (line[i + 1]) {
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        'b' => 0x08,
                        'a' => 0x07,
                        else => |escaped| escaped,
                    });
                    i += 2;
                } else if (c == '"') {
                    // A closing quote must be followed by whitespace or the end.
                    if (i + 1 < line.len and !std.ascii.isWhitespace(line[i + 1])) return unbalanced;
                    i += 1;
                    break;
                } else {
                    scratch.appendAssumeCapacity(c);
                    i += 1;
                }
            } else if (quote == '\'') {
                if (i >= line.len) return unbalanced;
                const c = line[i];
                if (c == '\\' and i + 1 < line.len and line[i + 1] == '\'') {
                    scratch.appendAssumeCapacity('\'');
                    i += 2;
                } else if (c == '\'') {
                    if (i + 1 < line.len and !std.ascii.isWhitespace(line[i + 1])) return unbalanced;
                    i += 1;
                    break;
                } else {
                    scratch.appendAssumeCapacity(c);
                    i += 1;
                }
            } else {
                if (i >= line.len) break;
                const c = line[i];
                if (std.ascii.isWhitespace(c)) break;
                if (c == '"' or c == '\'') {
                    quote = c;
                } else {
                    scratch.appendAssumeCapacity(c);
                }
                i += 1;
            }
        }
        try request.args.append(gpa, scratch.items[start..]);
    }
}

const Line = union(enum) {
    /// `text` includes the type byte, excludes the CRLF; `next` is the offset after it.
    line: struct { text: []const u8, next: usize },
    incomplete,
    invalid: []const u8,
};

fn readLine(buf: []const u8, pos: usize, limits: Limits) Line {
    const window = buf[pos..@min(buf.len, pos + limits.max_line_len + 2)];
    if (std.mem.indexOf(u8, window, "\r\n")) |idx| {
        return .{ .line = .{ .text = window[0..idx], .next = pos + idx + 2 } };
    }
    if (window.len >= limits.max_line_len + 2) return .{ .invalid = "header line too long" };
    return .incomplete;
}

/// A non-negative decimal number: digits only, no sign, no spaces, no overflow.
fn parseCount(text: []const u8) ?usize {
    if (text.len == 0) return null;
    var n: usize = 0;
    for (text) |c| {
        if (c < '0' or c > '9') return null;
        n = std.math.mul(usize, n, 10) catch return null;
        n = std.math.add(usize, n, c - '0') catch return null;
    }
    return n;
}

// --- replies ---------------------------------------------------------------------

/// `+<text>\r\n`. CR and LF in `text` are replaced by spaces: they would end the line.
pub fn writeSimple(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    try w.writeByte('+');
    try writeLine(w, text);
}

/// `-<message>\r\n`, conventionally starting with an error kind (`ERR ...`). CR and LF
/// in `message` are replaced by spaces.
pub fn writeError(w: *Io.Writer, message: []const u8) Io.Writer.Error!void {
    try w.writeByte('-');
    try writeLine(w, message);
}

/// `:<n>\r\n`.
pub fn writeInteger(w: *Io.Writer, n: i64) Io.Writer.Error!void {
    try w.print(":{d}\r\n", .{n});
}

/// `$<len>\r\n<bytes>\r\n`. Any bytes are allowed.
pub fn writeBulk(w: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    try w.print("${d}\r\n", .{bytes.len});
    try w.writeAll(bytes);
    try w.writeAll("\r\n");
}

/// `*<n>\r\n`: the header of an array reply; the caller writes `n` elements after it.
pub fn writeArrayHeader(w: *Io.Writer, n: usize) Io.Writer.Error!void {
    try w.print("*{d}\r\n", .{n});
}

/// The RESP2 null bulk string, `$-1\r\n`: "no such key".
pub fn writeNull(w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll("$-1\r\n");
}

fn writeLine(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    var start: usize = 0;
    for (text, 0..) |c, i| {
        if (c == '\r' or c == '\n') {
            try w.writeAll(text[start..i]);
            try w.writeByte(' ');
            start = i + 1;
        }
    }
    try w.writeAll(text[start..]);
    try w.writeAll("\r\n");
}
