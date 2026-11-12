//! A one-shot HTTP/1.1 client backing the `Net::HTTP` builtin, plus the
//! status-code-to-class table behind `Net::HTTPOK`, `Net::HTTPNotFound`, ...
//!
//! Requests go through `std.http.Client`, so both `http` and `https` (TLS
//! against the system CA bundle) work, and chunked or gzip/deflate bodies
//! arrive decoded. Every request opens its own connection and closes it
//! afterward; redirects are returned to the caller rather than followed,
//! as Ruby's `Net::HTTP` does. The class table is pure and unit-tested
//! here; the request itself takes an explicit `std.Io` (mirrors
//! `socket.zig`) and is exercised against a loopback server in `root.zig`.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const sockets = @import("socket.zig");

/// A request or response header.
pub const Header = std.http.Header;
/// An HTTP request method.
pub const Method = std.http.Method;

//------------------------------------------------------------------------------
// Response classes
//------------------------------------------------------------------------------

/// A `Net::HTTPResponse` subclass: its full name and its superclass's (a
/// status family, or `Net::HTTPResponse` for a family).
pub const ResponseClass = struct { name: []const u8, superclass: []const u8 };

/// The root of the response class hierarchy.
pub const base_response = "Net::HTTPResponse";

const families = [_]ResponseClass{
    .{ .name = "Net::HTTPInformation", .superclass = base_response },
    .{ .name = "Net::HTTPSuccess", .superclass = base_response },
    .{ .name = "Net::HTTPRedirection", .superclass = base_response },
    .{ .name = "Net::HTTPClientError", .superclass = base_response },
    .{ .name = "Net::HTTPServerError", .superclass = base_response },
};

const unknown_response: ResponseClass = .{ .name = "Net::HTTPUnknownResponse", .superclass = base_response };

const StatusEntry = struct { code: u16, name: []const u8 };

/// The status codes with a class of their own, as in Ruby's `net/http`.
const statuses = [_]StatusEntry{
    .{ .code = 100, .name = "Net::HTTPContinue" },
    .{ .code = 101, .name = "Net::HTTPSwitchProtocol" },
    .{ .code = 200, .name = "Net::HTTPOK" },
    .{ .code = 201, .name = "Net::HTTPCreated" },
    .{ .code = 202, .name = "Net::HTTPAccepted" },
    .{ .code = 203, .name = "Net::HTTPNonAuthoritativeInformation" },
    .{ .code = 204, .name = "Net::HTTPNoContent" },
    .{ .code = 205, .name = "Net::HTTPResetContent" },
    .{ .code = 206, .name = "Net::HTTPPartialContent" },
    .{ .code = 300, .name = "Net::HTTPMultipleChoices" },
    .{ .code = 301, .name = "Net::HTTPMovedPermanently" },
    .{ .code = 302, .name = "Net::HTTPFound" },
    .{ .code = 303, .name = "Net::HTTPSeeOther" },
    .{ .code = 304, .name = "Net::HTTPNotModified" },
    .{ .code = 307, .name = "Net::HTTPTemporaryRedirect" },
    .{ .code = 308, .name = "Net::HTTPPermanentRedirect" },
    .{ .code = 400, .name = "Net::HTTPBadRequest" },
    .{ .code = 401, .name = "Net::HTTPUnauthorized" },
    .{ .code = 403, .name = "Net::HTTPForbidden" },
    .{ .code = 404, .name = "Net::HTTPNotFound" },
    .{ .code = 405, .name = "Net::HTTPMethodNotAllowed" },
    .{ .code = 406, .name = "Net::HTTPNotAcceptable" },
    .{ .code = 408, .name = "Net::HTTPRequestTimeout" },
    .{ .code = 409, .name = "Net::HTTPConflict" },
    .{ .code = 410, .name = "Net::HTTPGone" },
    .{ .code = 411, .name = "Net::HTTPLengthRequired" },
    .{ .code = 412, .name = "Net::HTTPPreconditionFailed" },
    .{ .code = 413, .name = "Net::HTTPPayloadTooLarge" },
    .{ .code = 414, .name = "Net::HTTPURITooLong" },
    .{ .code = 415, .name = "Net::HTTPUnsupportedMediaType" },
    .{ .code = 422, .name = "Net::HTTPUnprocessableEntity" },
    .{ .code = 429, .name = "Net::HTTPTooManyRequests" },
    .{ .code = 500, .name = "Net::HTTPInternalServerError" },
    .{ .code = 501, .name = "Net::HTTPNotImplemented" },
    .{ .code = 502, .name = "Net::HTTPBadGateway" },
    .{ .code = 503, .name = "Net::HTTPServiceUnavailable" },
    .{ .code = 504, .name = "Net::HTTPGatewayTimeout" },
};

fn familyOf(code: u16) ?ResponseClass {
    return if (code >= 100 and code < 600) families[code / 100 - 1] else null;
}

/// The class for a response with status `code`: its own class when it has
/// one, otherwise its family's (`Net::HTTPSuccess` for a `299`), otherwise
/// `Net::HTTPUnknownResponse`.
pub fn responseClass(code: u16) ResponseClass {
    const family = familyOf(code) orelse return unknown_response;
    for (statuses) |entry| {
        if (entry.code == code) return .{ .name = entry.name, .superclass = family.name };
    }
    return family;
}

/// The superclass of the response class `name`, or `null` when `name`
/// isn't one below `Net::HTTPResponse`.
pub fn responseSuperclass(name: []const u8) ?[]const u8 {
    for (families) |family| if (std.mem.eql(u8, name, family.name)) return family.superclass;
    if (std.mem.eql(u8, name, unknown_response.name)) return unknown_response.superclass;
    for (statuses) |entry| {
        if (std.mem.eql(u8, name, entry.name)) return familyOf(entry.code).?.name;
    }
    return null;
}

/// The full name of the response class `Net::<short>` (`"HTTPOK"`), or
/// `null` when there's no such class.
pub fn responseClassNamed(short: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, short, base_response[5..])) return base_response;
    for (families) |family| if (std.mem.eql(u8, short, family.name[5..])) return family.name;
    if (std.mem.eql(u8, short, unknown_response.name[5..])) return unknown_response.name;
    for (statuses) |entry| if (std.mem.eql(u8, short, entry.name[5..])) return entry.name;
    return null;
}

/// A `Net::HTTP::Get`-style request class.
pub const RequestClass = struct {
    name: []const u8,
    method: Method,
    /// Whether the request carries a body (`request_body_permitted?`).
    has_body: bool,
};

/// The `Net::HTTP::*` request classes, one per method.
pub const request_classes = [_]RequestClass{
    .{ .name = "Net::HTTP::Get", .method = .GET, .has_body = false },
    .{ .name = "Net::HTTP::Head", .method = .HEAD, .has_body = false },
    .{ .name = "Net::HTTP::Post", .method = .POST, .has_body = true },
    .{ .name = "Net::HTTP::Put", .method = .PUT, .has_body = true },
    .{ .name = "Net::HTTP::Delete", .method = .DELETE, .has_body = false },
    .{ .name = "Net::HTTP::Patch", .method = .PATCH, .has_body = true },
    .{ .name = "Net::HTTP::Options", .method = .OPTIONS, .has_body = false },
};

/// The request class `Net::HTTP::<short>` (`"Get"`), or the one for
/// `method` when `short` is `null`.
pub fn requestClass(short: ?[]const u8, method: ?Method) ?RequestClass {
    for (request_classes) |rc| {
        if (short) |s| {
            if (std.mem.eql(u8, s, rc.name["Net::HTTP::".len..])) return rc;
        } else if (method.? == rc.method) return rc;
    }
    return null;
}

//------------------------------------------------------------------------------
// Requests
//------------------------------------------------------------------------------

/// A request for `perform` (`Net::HTTP#request`).
pub const Request = struct {
    method: Method,
    /// `http://host:port/path?query` (or `https://...`), already escaped.
    url: []const u8,
    /// Sent in order; a `Host`, `User-Agent`, `Authorization`,
    /// `Content-Type`, `Accept-Encoding`, or `Connection` header replaces
    /// the default the client would send.
    headers: []const Header = &.{},
    body: ?[]const u8 = null,
};

/// A response `perform` read in full.
pub const Response = struct {
    /// `"1.1"` or `"1.0"`.
    http_version: []const u8,
    code: u16,
    message: []const u8,
    /// In the order received, names as the server spelled them.
    headers: []const Header,
    body: []const u8,
    /// Whether a gzip/deflate body was decoded (so `Content-Encoding` and
    /// `Content-Length` no longer describe `body`).
    decoded: bool,
};

/// Why `perform` failed: a bad URL or header, or a connection, protocol or
/// decoding failure from `std.http`.
pub const Error = error{
    OutOfMemory,
    InvalidUrl,
    /// A header name or value that would split the request (`\r`, `\n`, or
    /// a `:` in a name).
    InvalidHeader,
    /// A gzip/deflate/zstd body that doesn't decode.
    InvalidCompressedBody,
} || std.http.Client.RequestError || std.http.Client.Request.ReceiveHeadError || std.http.Reader.BodyError || error{ WriteFailed, UnsupportedCompressionMethod };

/// Whether `header` can be sent as-is.
pub fn validHeader(header: Header) bool {
    if (header.name.len == 0 or std.mem.indexOfAny(u8, header.name, ":\r\n") != null) return false;
    return std.mem.indexOfAny(u8, header.value, "\r\n") == null;
}

/// Send `request` over a fresh connection and read the whole response.
/// Everything in the result is allocated with `allocator`.
pub fn perform(allocator: Allocator, io: Io, request: Request) Error!Response {
    const uri = std.Uri.parse(request.url) catch return error.InvalidUrl;

    var standard: std.http.Client.Request.Headers = .{};
    var extra: std.ArrayList(Header) = .empty;
    defer extra.deinit(allocator);
    for (request.headers) |header| {
        if (!validHeader(header)) return error.InvalidHeader;
        const override: std.http.Client.Request.Headers.Value = .{ .override = header.value };
        if (std.ascii.eqlIgnoreCase(header.name, "host")) {
            standard.host = override;
        } else if (std.ascii.eqlIgnoreCase(header.name, "user-agent")) {
            standard.user_agent = override;
        } else if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            standard.authorization = override;
        } else if (std.ascii.eqlIgnoreCase(header.name, "content-type")) {
            standard.content_type = override;
        } else if (std.ascii.eqlIgnoreCase(header.name, "accept-encoding")) {
            standard.accept_encoding = override;
        } else if (std.ascii.eqlIgnoreCase(header.name, "connection")) {
            standard.connection = override;
        } else if (!std.ascii.eqlIgnoreCase(header.name, "content-length")) {
            // The body's length is always sent from the body itself.
            try extra.append(allocator, header);
        }
    }

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var req = try client.request(request.method, uri, .{
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = standard,
        .extra_headers = extra.items,
    });
    defer req.deinit();

    if (request.body) |body| {
        req.transfer_encoding = .{ .content_length = body.len };
        var body_writer = try req.sendBodyUnflushed(&.{});
        try body_writer.writer.writeAll(body);
        try body_writer.end();
        try req.connection.?.flush();
    } else {
        try req.sendBodiless();
    }

    var response = try req.receiveHead(&.{});
    const head = response.head;

    // Header strings point into the connection's buffer, which reading
    // the body reuses, so copy them out first.
    var headers: std.ArrayList(Header) = .empty;
    var it = head.iterateHeaders();
    while (it.next()) |header| {
        try headers.append(allocator, .{ .name = try allocator.dupe(u8, header.name), .value = try allocator.dupe(u8, header.value) });
    }
    const message = try allocator.dupe(u8, head.reason);

    const version: []const u8 = switch (head.version) {
        .@"HTTP/1.0" => "1.0",
        .@"HTTP/1.1" => "1.1",
    };
    const code: u16 = @intFromEnum(head.status);
    // A HEAD reply (or a 204/304) describes a body it doesn't send, so
    // there's nothing to read or decode.
    if (!request.method.responseHasBody() or code == 204 or code == 304) return .{
        .http_version = version,
        .code = code,
        .message = message,
        .headers = try headers.toOwnedSlice(allocator),
        .body = "",
        .decoded = false,
    };

    const decompress_buffer: []u8 = switch (head.content_encoding) {
        .identity => &.{},
        .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try allocator.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer allocator.free(decompress_buffer);
    var transfer_buffer: [64]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
    var body: Io.Writer.Allocating = .init(allocator);
    errdefer body.deinit();
    _ = reader.streamRemaining(&body.writer) catch |err| switch (err) {
        // Without a body error, it was the decompressor that failed.
        error.ReadFailed => return response.bodyErr() orelse error.InvalidCompressedBody,
        error.WriteFailed => return error.OutOfMemory,
    };

    return .{
        .http_version = version,
        .code = code,
        .message = message,
        .headers = try headers.toOwnedSlice(allocator),
        .body = try body.toOwnedSlice(),
        .decoded = head.content_encoding != .identity,
    };
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "responseClass: exact codes, family fallbacks, and unknown codes" {
    try testing.expectEqualStrings("Net::HTTPOK", responseClass(200).name);
    try testing.expectEqualStrings("Net::HTTPSuccess", responseClass(200).superclass);
    try testing.expectEqualStrings("Net::HTTPNotFound", responseClass(404).name);
    try testing.expectEqualStrings("Net::HTTPClientError", responseClass(404).superclass);
    try testing.expectEqualStrings("Net::HTTPSuccess", responseClass(299).name);
    try testing.expectEqualStrings("Net::HTTPResponse", responseClass(299).superclass);
    try testing.expectEqualStrings("Net::HTTPUnknownResponse", responseClass(700).name);
}

test "responseSuperclass/responseClassNamed: the Net::HTTPResponse hierarchy" {
    try testing.expectEqualStrings("Net::HTTPRedirection", responseSuperclass("Net::HTTPFound").?);
    try testing.expectEqualStrings("Net::HTTPResponse", responseSuperclass("Net::HTTPServerError").?);
    try testing.expectEqual(@as(?[]const u8, null), responseSuperclass("Net::HTTPResponse"));
    try testing.expectEqualStrings("Net::HTTPNotFound", responseClassNamed("HTTPNotFound").?);
    try testing.expectEqualStrings("Net::HTTPResponse", responseClassNamed("HTTPResponse").?);
    try testing.expectEqual(@as(?[]const u8, null), responseClassNamed("HTTP"));
}

test "requestClass: by constant name or by method" {
    try testing.expectEqual(Method.POST, requestClass("Post", null).?.method);
    try testing.expect(requestClass("Post", null).?.has_body);
    try testing.expectEqualStrings("Net::HTTP::Delete", requestClass(null, .DELETE).?.name);
    try testing.expectEqual(@as(?RequestClass, null), requestClass("Trace", null));
}

test "validHeader: rejects names and values that would split the request" {
    try testing.expect(validHeader(.{ .name = "X-Token", .value = "abc" }));
    try testing.expect(!validHeader(.{ .name = "X-Token", .value = "a\r\nInjected: 1" }));
    try testing.expect(!validHeader(.{ .name = "Bad:Name", .value = "x" }));
    try testing.expect(!validHeader(.{ .name = "", .value = "x" }));
}

/// A server on a background thread that answers one request on loopback
/// with `reply`, keeping the raw request it received.
const OneShotServer = struct {
    listener: std.Io.net.Socket,
    reply: []const u8,
    received: [1024]u8 = undefined,
    received_len: usize = 0,

    fn run(server: *OneShotServer) void {
        const io = testing.io;
        const conn = sockets.accept(io, server.listener.handle) catch return;
        defer sockets.close(io, conn.handle);
        // Read until the headers and a `Content-Length` body are in.
        while (server.received_len < server.received.len) {
            const n = sockets.read(io, conn.handle, server.received[server.received_len..]) catch return;
            if (n == 0) break;
            server.received_len += n;
            const got = server.received[0..server.received_len];
            const head_end = (std.mem.indexOf(u8, got, "\r\n\r\n") orelse continue) + 4;
            const length = if (std.ascii.indexOfIgnoreCase(got[0..head_end], "content-length: ")) |i|
                std.fmt.parseInt(usize, std.mem.sliceTo(got[i + 16 ..], '\r'), 10) catch 0
            else
                0;
            if (got.len >= head_end + length) break;
        }
        sockets.writeAll(io, conn.handle, server.reply) catch {};
    }
};

test "perform: a POST over loopback sends headers and body, and decodes a chunked reply" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server: OneShotServer = .{
        .listener = try sockets.listen(testing.io, sockets.literalAddress("127.0.0.1", 0, null).?, 1),
        .reply = "HTTP/1.1 201 Created\r\nX-Id: 7\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n",
    };
    defer sockets.close(testing.io, server.listener.handle);
    const thread = try std.Thread.spawn(.{}, OneShotServer.run, .{&server});
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/items?x=1", .{server.listener.address.getPort()});
    const response = try perform(a, testing.io, .{
        .method = .POST,
        .url = url,
        .headers = &.{ .{ .name = "Content-Type", .value = "text/plain" }, .{ .name = "X-Token", .value = "t0k" } },
        .body = "hello",
    });
    thread.join();

    try testing.expectEqual(@as(u16, 201), response.code);
    try testing.expectEqualStrings("Created", response.message);
    try testing.expectEqualStrings("1.1", response.http_version);
    try testing.expectEqualStrings("abcde", response.body);
    try testing.expectEqualStrings("X-Id", response.headers[0].name);
    try testing.expectEqualStrings("7", response.headers[0].value);

    const sent = server.received[0..server.received_len];
    try testing.expect(std.mem.startsWith(u8, sent, "POST /items?x=1 HTTP/1.1\r\n"));
    try testing.expect(std.ascii.indexOfIgnoreCase(sent, "content-type: text/plain\r\n") != null);
    try testing.expect(std.ascii.indexOfIgnoreCase(sent, "x-token: t0k\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, sent, "\r\n\r\nhello"));
}

test "perform: an unsupported scheme and a refused connection are errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.UnsupportedUriScheme, perform(arena.allocator(), testing.io, .{ .method = .GET, .url = "ftp://127.0.0.1/" }));
    const listener = try sockets.listen(testing.io, sockets.literalAddress("127.0.0.1", 0, null).?, 1);
    const port = listener.address.getPort();
    sockets.close(testing.io, listener.handle);
    const url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/", .{port});
    try testing.expectError(error.ConnectionRefused, perform(arena.allocator(), testing.io, .{ .method = .GET, .url = url }));
}
