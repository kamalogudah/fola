//! The Redis wire protocol (RESP2) and connection settings backing the
//! `Redis` builtin class.
//!
//! Everything here is pure and unit-tested directly from this file: command
//! encoding, incremental reply parsing, and `redis://` URL parsing. The
//! socket I/O and the Ruby-facing dispatch live in `eval.zig`, on top of
//! `socket.zig`.

const std = @import("std");

/// The host `Redis.new` connects to by default.
pub const default_host = "127.0.0.1";
/// The port `Redis.new` connects to by default.
pub const default_port: u16 = 6379;

/// One RESP2 reply. `bulk` and `array` are `null` for Redis's nil replies
/// (`$-1`, `*-1`).
pub const Reply = union(enum) {
    status: []const u8,
    err: []const u8,
    integer: i64,
    bulk: ?[]const u8,
    array: ?[]const Reply,
};

/// Encode `args` as a RESP command: an array of bulk strings.
pub fn encodeCommand(allocator: std.mem.Allocator, args: []const []const u8) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    w.print("*{d}\r\n", .{args.len}) catch return error.OutOfMemory;
    for (args) |arg| w.print("${d}\r\n{s}\r\n", .{ arg.len, arg }) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// Why `parseReply` couldn't produce a reply.
pub const ParseError = error{
    /// `bytes` holds only part of a reply; read more and try again.
    Incomplete,
    /// `bytes` isn't valid RESP.
    Protocol,
    OutOfMemory,
};

/// How deeply arrays may nest before a reply is rejected as malformed.
const max_depth = 32;

/// A parsed reply and how many bytes of the input it took.
pub const Parsed = struct { reply: Reply, len: usize };

/// Parse the first reply in `bytes`. Strings in the reply borrow `bytes`;
/// only array storage is allocated.
pub fn parseReply(allocator: std.mem.Allocator, bytes: []const u8) ParseError!Parsed {
    var pos: usize = 0;
    const reply = try parseAt(allocator, bytes, &pos, 0);
    return .{ .reply = reply, .len = pos };
}

fn parseAt(allocator: std.mem.Allocator, bytes: []const u8, pos: *usize, depth: usize) ParseError!Reply {
    if (depth > max_depth) return error.Protocol;
    const line = try readLine(bytes, pos);
    if (line.len == 0) return error.Protocol;
    const body = line[1..];
    switch (line[0]) {
        '+' => return .{ .status = body },
        '-' => return .{ .err = body },
        ':' => return .{ .integer = std.fmt.parseInt(i64, body, 10) catch return error.Protocol },
        '$' => {
            const len = std.fmt.parseInt(i64, body, 10) catch return error.Protocol;
            if (len == -1) return .{ .bulk = null };
            if (len < 0) return error.Protocol;
            const n: usize = @intCast(len);
            if (bytes.len - pos.* < n + 2) return error.Incomplete;
            const data = bytes[pos.* .. pos.* + n];
            if (!std.mem.eql(u8, bytes[pos.* + n .. pos.* + n + 2], "\r\n")) return error.Protocol;
            pos.* += n + 2;
            return .{ .bulk = data };
        },
        '*' => {
            const len = std.fmt.parseInt(i64, body, 10) catch return error.Protocol;
            if (len == -1) return .{ .array = null };
            if (len < 0) return error.Protocol;
            // Each element takes at least 3 bytes, which bounds a length
            // claimed by a short or hostile reply before allocating.
            const n: usize = @intCast(len);
            if (n > (bytes.len - pos.*) / 3) return error.Incomplete;
            const items = try allocator.alloc(Reply, n);
            var filled: usize = 0;
            errdefer {
                for (items[0..filled]) |item| freeReply(allocator, item);
                allocator.free(items);
            }
            while (filled < n) : (filled += 1) items[filled] = try parseAt(allocator, bytes, pos, depth + 1);
            return .{ .array = items };
        },
        else => return error.Protocol,
    }
}

/// The next `\r\n`-terminated line, without its terminator.
fn readLine(bytes: []const u8, pos: *usize) ParseError![]const u8 {
    const rest = bytes[pos.*..];
    const end = std.mem.indexOf(u8, rest, "\r\n") orelse return error.Incomplete;
    pos.* += end + 2;
    return rest[0..end];
}

/// Free the array storage of a reply from `parseReply`.
pub fn freeReply(allocator: std.mem.Allocator, reply: Reply) void {
    switch (reply) {
        .array => |maybe| if (maybe) |items| {
            for (items) |item| freeReply(allocator, item);
            allocator.free(items);
        },
        else => {},
    }
}

/// Where and how to connect.
pub const Config = struct {
    host: []const u8 = default_host,
    port: u16 = default_port,
    db: i64 = 0,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
};

/// A malformed `redis://` URL.
pub const UrlError = error{InvalidUrl};

/// Parse `redis://[[username]:password@]host[:port][/db]`. Fields the URL
/// leaves out keep their defaults. Credentials are not percent-decoded.
pub fn parseUrl(url: []const u8) UrlError!Config {
    const scheme = "redis://";
    if (!std.ascii.startsWithIgnoreCase(url, scheme)) return error.InvalidUrl;
    var rest = url[scheme.len..];
    var config: Config = .{};
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at| {
        const userinfo = rest[0..at];
        rest = rest[at + 1 ..];
        if (std.mem.indexOfScalar(u8, userinfo, ':')) |colon| {
            if (colon > 0) config.username = userinfo[0..colon];
            config.password = userinfo[colon + 1 ..];
        } else if (userinfo.len > 0) {
            config.password = userinfo;
        }
    }
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash];
    if (slash < rest.len) {
        const path = rest[slash + 1 ..];
        if (path.len > 0) config.db = std.fmt.parseInt(i64, path, 10) catch return error.InvalidUrl;
    }
    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        config.port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return error.InvalidUrl;
        if (colon > 0) config.host = authority[0..colon];
    } else if (authority.len > 0) {
        config.host = authority;
    }
    return config;
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "encodeCommand writes an array of bulk strings" {
    const bytes = try encodeCommand(testing.allocator, &.{ "SET", "k", "" });
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("*3\r\n$3\r\nSET\r\n$1\r\nk\r\n$0\r\n\r\n", bytes);
}

test "parseReply handles every reply type" {
    const a = testing.allocator;
    try testing.expectEqualStrings("OK", (try parseReply(a, "+OK\r\n")).reply.status);
    try testing.expectEqualStrings("ERR nope", (try parseReply(a, "-ERR nope\r\n")).reply.err);
    try testing.expectEqual(@as(i64, -42), (try parseReply(a, ":-42\r\n")).reply.integer);
    try testing.expectEqualStrings("a\r\nb", (try parseReply(a, "$4\r\na\r\nb\r\n")).reply.bulk.?);
    try testing.expectEqual(@as(?[]const u8, null), (try parseReply(a, "$-1\r\n")).reply.bulk);
    try testing.expectEqual(@as(?[]const Reply, null), (try parseReply(a, "*-1\r\n")).reply.array);

    const parsed = try parseReply(a, "*3\r\n$1\r\nx\r\n:1\r\n*1\r\n$-1\r\n+extra");
    defer freeReply(a, parsed.reply);
    const items = parsed.reply.array.?;
    try testing.expectEqual(@as(usize, 3), items.len);
    try testing.expectEqualStrings("x", items[0].bulk.?);
    try testing.expectEqual(@as(i64, 1), items[1].integer);
    try testing.expectEqual(@as(?[]const u8, null), items[2].array.?[0].bulk);
    try testing.expectEqual(@as(usize, "*3\r\n$1\r\nx\r\n:1\r\n*1\r\n$-1\r\n".len), parsed.len);
}

test "parseReply reports partial input as Incomplete" {
    const a = testing.allocator;
    const full = "*2\r\n$5\r\nhello\r\n$5\r\nworld\r\n";
    for (0..full.len) |cut| try testing.expectError(error.Incomplete, parseReply(a, full[0..cut]));
    const parsed = try parseReply(a, full);
    freeReply(a, parsed.reply);
}

test "parseReply rejects malformed input" {
    const a = testing.allocator;
    try testing.expectError(error.Protocol, parseReply(a, "?what\r\n"));
    try testing.expectError(error.Protocol, parseReply(a, ":abc\r\n"));
    try testing.expectError(error.Protocol, parseReply(a, "$-2\r\n"));
    try testing.expectError(error.Protocol, parseReply(a, "$1\r\nxyz\r\n"));
    try testing.expectError(error.Protocol, parseReply(a, "\r\n"));
    // A huge claimed length waits for data instead of allocating.
    try testing.expectError(error.Incomplete, parseReply(a, "*999999999\r\n"));
    // A nested array already parsed is freed when a later element fails.
    try testing.expectError(error.Protocol, parseReply(a, "*2\r\n*1\r\n:1\r\n?bad\r\n"));
    const deep = "*1\r\n" ** (max_depth + 2);
    try testing.expectError(error.Protocol, parseReply(a, deep ++ ":1\r\n"));
}

test "parseUrl reads host, port, db, and credentials" {
    const full = try parseUrl("redis://user:secret@cache.local:6380/2");
    try testing.expectEqualStrings("cache.local", full.host);
    try testing.expectEqual(@as(u16, 6380), full.port);
    try testing.expectEqual(@as(i64, 2), full.db);
    try testing.expectEqualStrings("user", full.username.?);
    try testing.expectEqualStrings("secret", full.password.?);

    const password_only = try parseUrl("redis://:pw@localhost");
    try testing.expectEqual(@as(?[]const u8, null), password_only.username);
    try testing.expectEqualStrings("pw", password_only.password.?);
    try testing.expectEqualStrings("localhost", password_only.host);
    try testing.expectEqual(default_port, password_only.port);

    const bare = try parseUrl("redis://");
    try testing.expectEqualStrings(default_host, bare.host);
    try testing.expectEqual(@as(i64, 0), bare.db);

    try testing.expectError(error.InvalidUrl, parseUrl("http://localhost"));
    try testing.expectError(error.InvalidUrl, parseUrl("redis://localhost:notaport"));
    try testing.expectError(error.InvalidUrl, parseUrl("redis://localhost/x"));
}
