//! The HTTP/1.1 side of `Fola::Web` (`require 'fola/web'`): a request
//! parser, the helpers that turn a parsed request into a Rack-like env
//! (header names as CGI variables, percent-decoding, query strings,
//! `Host`, cookies), and the response serializer.
//!
//! `parse` reads one request from the start of a buffer and reports how
//! many bytes it used, or that the buffer doesn't hold a whole request
//! yet, so a server can read until it does and keep the rest (a pipelined
//! next request). Parsing follows RFC 9112 and is strict wherever being
//! lenient could let two parsers disagree about where a request ends:
//! whitespace before a header's colon, folded header lines, a request
//! with both `Transfer-Encoding` and `Content-Length`, conflicting
//! `Content-Length`s, and any transfer coding but `chunked` are all
//! errors. A bare LF ends a line, as RFC 9112 allows. Each error maps to
//! the status a server should answer it with (`errorStatus`).
//!
//! It also holds the routing side: matching route patterns like
//! `/users/:id` and `/files/*path` against request paths, and resolving
//! request paths to files for static serving without leaving the root.
//!
//! Everything here is pure and unit-tested below; `eval.zig` builds the
//! `Fola::Web::Request`, `Response`, `Builder`, `Router`, and `Static`
//! objects on top of it.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// One header field, name as received (case preserved) and value with
/// surrounding whitespace trimmed.
pub const Header = struct { name: []const u8, value: []const u8 };

/// The HTTP versions the parser accepts.
pub const Version = enum {
    @"HTTP/1.0",
    @"HTTP/1.1",

    /// The version as it appears on the request and status lines.
    pub fn text(version: Version) []const u8 {
        return @tagName(version);
    }
};

/// One parsed request. Its strings point into the parsed buffer, except
/// `headers` (allocated) and a chunked `body` (decoded into an allocation).
pub const Request = struct {
    method: []const u8,
    /// The request-target exactly as sent: `/path?query`, an absolute URL
    /// (`http://host/path`), `*`, or a CONNECT authority (`host:port`).
    target: []const u8,
    /// The target's path, still percent-encoded (`/` for `*`-less
    /// absolute URLs with no path). Empty for an authority-form target.
    path: []const u8,
    /// Everything after the first `?`, without it; empty when there's none.
    query: []const u8,
    /// The authority of an absolute-form target (`http://host:8080/`),
    /// which takes the place of the `Host` header.
    authority: ?[]const u8,
    version: Version,
    /// In the order received, names as sent; values without surrounding
    /// whitespace.
    headers: []const Header,
    body: []const u8,
    /// Whether the connection stays open after this request: HTTP/1.1
    /// unless `Connection: close`, HTTP/1.0 only with `Connection:
    /// keep-alive`.
    keep_alive: bool,

    /// The first header named `name` (case-insensitively).
    pub fn header(request: Request, name: []const u8) ?[]const u8 {
        for (request.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    /// The host the request is for: the absolute-form target's authority,
    /// else the `Host` header.
    pub fn host(request: Request) ?[]const u8 {
        return request.authority orelse request.header("host");
    }
};

/// Size limits a request must fit; exceeding one is a parse error rather
/// than unbounded buffering.
pub const Limits = struct {
    /// The request line and headers together.
    max_head_bytes: usize = 64 * 1024,
    max_headers: usize = 100,
    max_body_bytes: usize = 16 * 1024 * 1024,
};

/// Why a request failed to parse; `errorStatus` maps each to the HTTP status
/// to answer with.
pub const ParseError = error{
    OutOfMemory,
    InvalidRequestLine,
    InvalidMethod,
    InvalidTarget,
    UnsupportedVersion,
    InvalidHeader,
    /// An HTTP/1.1 request without exactly one `Host` header.
    MissingHost,
    HeadersTooLarge,
    TooManyHeaders,
    InvalidContentLength,
    /// Both `Transfer-Encoding` and `Content-Length`.
    ConflictingLength,
    UnsupportedTransferEncoding,
    InvalidChunk,
    BodyTooLarge,
};

/// The outcome of `parse` on a buffer that held no malformed request.
pub const Parsed = union(enum) {
    complete: struct { request: Request, consumed: usize },
    /// The buffer ends before the request does.
    incomplete,
};

/// The status to answer a request that failed to parse with `err`.
pub fn errorStatus(err: ParseError) u16 {
    return switch (err) {
        error.HeadersTooLarge, error.TooManyHeaders => 431,
        error.BodyTooLarge => 413,
        error.UnsupportedVersion => 505,
        error.UnsupportedTransferEncoding => 501,
        error.OutOfMemory => 500,
        else => 400,
    };
}

/// A short description of `err`, for a `ParseError` message.
pub fn errorMessage(err: ParseError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.InvalidRequestLine => "invalid request line",
        error.InvalidMethod => "invalid request method",
        error.InvalidTarget => "invalid request target",
        error.UnsupportedVersion => "unsupported HTTP version",
        error.InvalidHeader => "invalid header field",
        error.MissingHost => "HTTP/1.1 request needs exactly one Host header",
        error.HeadersTooLarge => "request header fields too large",
        error.TooManyHeaders => "too many header fields",
        error.InvalidContentLength => "invalid Content-Length",
        error.ConflictingLength => "both Transfer-Encoding and Content-Length",
        error.UnsupportedTransferEncoding => "unsupported Transfer-Encoding",
        error.InvalidChunk => "invalid chunked body",
        error.BodyTooLarge => "request body too large",
    };
}

/// Whether `c` may appear in a token (a method or a header name).
fn isTokenChar(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

/// Whether `s` is a non-empty RFC 9110 token (a valid method or header name).
pub fn isToken(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!isTokenChar(c)) return false;
    return true;
}

/// Whether `c` may appear in a header value: visible characters, spaces
/// and tabs, and obs-text, but no other control character.
fn isFieldValueChar(c: u8) bool {
    return c == '\t' or (c >= ' ' and c != 0x7f);
}

/// The line starting at `start` (without its CRLF or LF) and where the
/// next one starts, or `null` when no line end is buffered yet.
const Line = struct { text: []const u8, next: usize };

fn readLine(bytes: []const u8, start: usize) error{InvalidHeader}!?Line {
    const lf = std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse return null;
    var end = lf;
    if (end > start and bytes[end - 1] == '\r') end -= 1;
    // A CR anywhere else in a line is never valid.
    if (std.mem.indexOfScalar(u8, bytes[start..end], '\r') != null) return error.InvalidHeader;
    return .{ .text = bytes[start..end], .next = lf + 1 };
}

/// Parse the request at the start of `bytes`. `headers` and a chunked
/// body are allocated with `allocator`; everything else points into
/// `bytes`.
pub fn parse(allocator: Allocator, bytes: []const u8, limits: Limits) ParseError!Parsed {
    // A server should ignore empty lines before a request line.
    var pos: usize = 0;
    while (pos < bytes.len and (bytes[pos] == '\r' or bytes[pos] == '\n')) pos += 1;
    const head_start = pos;

    const request_line = (readLine(bytes, pos) catch return error.InvalidRequestLine) orelse {
        if (bytes.len - head_start > limits.max_head_bytes) return error.HeadersTooLarge;
        return .incomplete;
    };
    if (request_line.next - head_start > limits.max_head_bytes) return error.HeadersTooLarge;
    pos = request_line.next;

    var request: Request = undefined;
    try parseRequestLine(request_line.text, &request);

    var headers: std.ArrayList(Header) = .empty;
    errdefer headers.deinit(allocator);
    while (true) {
        const line = (try readLine(bytes, pos)) orelse {
            if (bytes.len - head_start > limits.max_head_bytes) return error.HeadersTooLarge;
            headers.deinit(allocator);
            return .incomplete;
        };
        if (line.next - head_start > limits.max_head_bytes) return error.HeadersTooLarge;
        pos = line.next;
        if (line.text.len == 0) break;
        if (headers.items.len == limits.max_headers) return error.TooManyHeaders;
        try headers.append(allocator, try parseHeaderLine(line.text));
    }
    request.headers = headers.items;

    const framing = try bodyFraming(request);
    request.keep_alive = keepAlive(request);
    switch (framing) {
        .none => request.body = "",
        .length => |length| {
            if (length > limits.max_body_bytes) return error.BodyTooLarge;
            if (bytes.len - pos < length) {
                headers.deinit(allocator);
                return .incomplete;
            }
            request.body = bytes[pos..][0..length];
            pos += length;
        },
        .chunked => {
            var body: std.ArrayList(u8) = .empty;
            errdefer body.deinit(allocator);
            const end = (try decodeChunked(allocator, bytes, pos, &body, limits)) orelse {
                body.deinit(allocator);
                headers.deinit(allocator);
                return .incomplete;
            };
            pos = end;
            request.body = try body.toOwnedSlice(allocator);
        },
    }
    request.headers = try headers.toOwnedSlice(allocator);
    return .{ .complete = .{ .request = request, .consumed = pos } };
}

fn parseRequestLine(line: []const u8, request: *Request) ParseError!void {
    const first_space = std.mem.indexOfScalar(u8, line, ' ') orelse return error.InvalidRequestLine;
    const last_space = std.mem.lastIndexOfScalar(u8, line, ' ').?;
    if (first_space == last_space) return error.InvalidRequestLine;
    const method = line[0..first_space];
    const target = line[first_space + 1 .. last_space];
    const version = line[last_space + 1 ..];
    if (!isToken(method)) return error.InvalidMethod;

    request.version = if (std.mem.eql(u8, version, "HTTP/1.1"))
        .@"HTTP/1.1"
    else if (std.mem.eql(u8, version, "HTTP/1.0"))
        .@"HTTP/1.0"
    else if (version.len == 8 and std.mem.startsWith(u8, version, "HTTP/") and std.ascii.isDigit(version[5]) and version[6] == '.' and std.ascii.isDigit(version[7]))
        return error.UnsupportedVersion
    else
        return error.InvalidRequestLine;

    if (target.len == 0) return error.InvalidTarget;
    for (target) |c| if (c <= ' ' or c == 0x7f) return error.InvalidTarget;
    request.method = method;
    request.target = target;
    request.authority = null;
    request.query = "";

    var rest = target;
    if (target[0] == '/') {
        // origin-form
    } else if (std.mem.eql(u8, target, "*")) {
        if (!std.mem.eql(u8, method, "OPTIONS")) return error.InvalidTarget;
        request.path = "*";
        return;
    } else if (std.mem.eql(u8, method, "CONNECT")) {
        // authority-form: `host:port`.
        if (std.mem.indexOfAny(u8, target, "/?#") != null or std.mem.lastIndexOfScalar(u8, target, ':') == null) return error.InvalidTarget;
        request.authority = target;
        request.path = "";
        return;
    } else {
        // absolute-form: `scheme://authority[/path][?query]`.
        const sep = std.mem.indexOf(u8, target, "://") orelse return error.InvalidTarget;
        if (sep == 0 or !std.ascii.isAlphabetic(target[0])) return error.InvalidTarget;
        for (target[0..sep]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '+' or c == '-' or c == '.')) return error.InvalidTarget;
        const after = target[sep + 3 ..];
        const authority_end = std.mem.indexOfAny(u8, after, "/?#") orelse after.len;
        if (authority_end == 0) return error.InvalidTarget;
        request.authority = after[0..authority_end];
        rest = after[authority_end..];
    }
    // A client never sends a fragment, but drop one rather than treat it
    // as part of the path or query.
    if (std.mem.indexOfScalar(u8, rest, '#')) |hash| rest = rest[0..hash];
    if (std.mem.indexOfScalar(u8, rest, '?')) |q| {
        request.path = rest[0..q];
        request.query = rest[q + 1 ..];
    } else {
        request.path = rest;
    }
    if (request.path.len == 0) request.path = "/";
}

fn parseHeaderLine(line: []const u8) ParseError!Header {
    // A line starting with whitespace continues the previous one
    // (obs-fold), which RFC 9112 lets a server reject.
    if (line[0] == ' ' or line[0] == '\t') return error.InvalidHeader;
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeader;
    const name = line[0..colon];
    // No whitespace is allowed between a name and its colon.
    if (!isToken(name)) return error.InvalidHeader;
    const raw_value = line[colon + 1 ..];
    for (raw_value) |c| if (!isFieldValueChar(c)) return error.InvalidHeader;
    return .{ .name = name, .value = std.mem.trim(u8, raw_value, " \t") };
}

const Framing = union(enum) { none, length: usize, chunked };

fn bodyFraming(request: Request) ParseError!Framing {
    var host_count: usize = 0;
    var length: ?usize = null;
    var transfer_encoding: ?[]const u8 = null;
    for (request.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "host")) {
            host_count += 1;
        } else if (std.ascii.eqlIgnoreCase(h.name, "content-length")) {
            // A list of identical values (`5, 5`) means one length.
            var it = std.mem.splitScalar(u8, h.value, ',');
            while (it.next()) |part| {
                const n = try parseContentLength(std.mem.trim(u8, part, " \t"));
                if (length) |seen| if (seen != n) return error.InvalidContentLength;
                length = n;
            }
        } else if (std.ascii.eqlIgnoreCase(h.name, "transfer-encoding")) {
            if (transfer_encoding != null) return error.UnsupportedTransferEncoding;
            transfer_encoding = h.value;
        }
    }
    if (request.version == .@"HTTP/1.1" and host_count != 1) return error.MissingHost;
    if (host_count > 1) return error.MissingHost;
    if (transfer_encoding) |coding| {
        if (length != null) return error.ConflictingLength;
        // HTTP/1.0 has no transfer codings.
        if (request.version == .@"HTTP/1.0") return error.UnsupportedTransferEncoding;
        if (!std.ascii.eqlIgnoreCase(coding, "chunked")) return error.UnsupportedTransferEncoding;
        return .chunked;
    }
    if (length) |n| return if (n == 0) .none else .{ .length = n };
    return .none;
}

fn parseContentLength(text: []const u8) ParseError!usize {
    if (text.len == 0) return error.InvalidContentLength;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidContentLength;
    return std.fmt.parseInt(usize, text, 10) catch error.InvalidContentLength;
}

fn keepAlive(request: Request) bool {
    var close = false;
    var keep = false;
    for (request.headers) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "connection")) continue;
        var it = std.mem.splitScalar(u8, h.value, ',');
        while (it.next()) |part| {
            const option = std.mem.trim(u8, part, " \t");
            if (std.ascii.eqlIgnoreCase(option, "close")) close = true;
            if (std.ascii.eqlIgnoreCase(option, "keep-alive")) keep = true;
        }
    }
    if (close) return false;
    return request.version == .@"HTTP/1.1" or keep;
}

/// Decode the chunked body starting at `start` into `body`, returning
/// where the message ends (after any trailer fields), or `null` when it
/// isn't all buffered yet. Chunk extensions and trailers are checked and
/// dropped.
fn decodeChunked(allocator: Allocator, bytes: []const u8, start: usize, body: *std.ArrayList(u8), limits: Limits) ParseError!?usize {
    var pos = start;
    while (true) {
        const line = (readLine(bytes, pos) catch return error.InvalidChunk) orelse {
            if (bytes.len - pos > 1024) return error.InvalidChunk;
            return null;
        };
        const size_text = line.text[0 .. std.mem.indexOfScalar(u8, line.text, ';') orelse line.text.len];
        const trimmed = std.mem.trimEnd(u8, size_text, " \t");
        if (trimmed.len == 0 or trimmed.len > 16) return error.InvalidChunk;
        for (trimmed) |c| if (!std.ascii.isHex(c)) return error.InvalidChunk;
        const size = std.fmt.parseInt(usize, trimmed, 16) catch return error.InvalidChunk;
        pos = line.next;
        if (size == 0) break;
        if (size > limits.max_body_bytes or body.items.len + size > limits.max_body_bytes) return error.BodyTooLarge;
        if (bytes.len - pos < size) return null;
        try body.appendSlice(allocator, bytes[pos..][0..size]);
        pos += size;
        // The chunk's data ends with its own CRLF.
        if (bytes.len - pos < 1) return null;
        if (bytes[pos] == '\n') {
            pos += 1;
        } else {
            if (bytes.len - pos < 2) return null;
            if (bytes[pos] != '\r' or bytes[pos + 1] != '\n') return error.InvalidChunk;
            pos += 2;
        }
    }
    // Trailer fields, up to an empty line.
    var trailers: usize = 0;
    while (true) {
        const line = (readLine(bytes, pos) catch return error.InvalidChunk) orelse return null;
        pos = line.next;
        if (line.text.len == 0) return pos;
        trailers += 1;
        if (trailers > limits.max_headers) return error.TooManyHeaders;
        _ = parseHeaderLine(line.text) catch return error.InvalidChunk;
    }
}

//------------------------------------------------------------------------------
// The Rack-like env
//------------------------------------------------------------------------------

/// The env key for header `name`: `CONTENT_TYPE` and `CONTENT_LENGTH` for
/// those two, otherwise `HTTP_` and the name upcased with `-` as `_`
/// (`X-Request-Id` -> `HTTP_X_REQUEST_ID`).
pub fn envKey(allocator: Allocator, name: []const u8) Allocator.Error![]u8 {
    const bare = std.ascii.eqlIgnoreCase(name, "content-type") or std.ascii.eqlIgnoreCase(name, "content-length");
    const prefix = if (bare) "" else "HTTP_";
    const key = try allocator.alloc(u8, prefix.len + name.len);
    @memcpy(key[0..prefix.len], prefix);
    for (name, key[prefix.len..]) |c, *out| out.* = if (c == '-') '_' else std.ascii.toUpper(c);
    return key;
}

/// The header name for an env key, the inverse of `envKey` with each
/// word capitalized (`HTTP_X_REQUEST_ID` -> `X-Request-Id`), or `null`
/// when `key` isn't a header's.
pub fn headerName(allocator: Allocator, key: []const u8) Allocator.Error!?[]u8 {
    const words = if (std.mem.startsWith(u8, key, "HTTP_"))
        key[5..]
    else if (std.mem.eql(u8, key, "CONTENT_TYPE") or std.mem.eql(u8, key, "CONTENT_LENGTH"))
        key
    else
        return null;
    if (words.len == 0) return null;
    const name = try allocator.alloc(u8, words.len);
    var start_of_word = true;
    for (words, name) |c, *out| {
        if (c == '_') {
            out.* = '-';
            start_of_word = true;
        } else {
            out.* = if (start_of_word) std.ascii.toUpper(c) else std.ascii.toLower(c);
            start_of_word = false;
        }
    }
    return name;
}

/// How repeated header fields combine into one env value: cookies with
/// `; ` (RFC 6265), everything else with `, `.
pub fn headerJoiner(name: []const u8) []const u8 {
    return if (std.ascii.eqlIgnoreCase(name, "cookie")) "; " else ", ";
}

/// A `Host` value split into host name and optional port.
pub const HostPort = struct { name: []const u8, port: ?u16 };

/// Split a `Host` value (`example.com:8080`, `[::1]:3000`) into name and
/// port. A port that isn't a number is left as part of the name.
pub fn splitHost(host: []const u8) HostPort {
    if (host.len > 0 and host[0] == '[') {
        const close = std.mem.indexOfScalar(u8, host, ']') orelse return .{ .name = host, .port = null };
        const name = host[0 .. close + 1];
        if (close + 1 < host.len and host[close + 1] == ':') {
            return .{ .name = name, .port = std.fmt.parseInt(u16, host[close + 2 ..], 10) catch null };
        }
        return .{ .name = name, .port = null };
    }
    const colon = std.mem.lastIndexOfScalar(u8, host, ':') orelse return .{ .name = host, .port = null };
    const port = std.fmt.parseInt(u16, host[colon + 1 ..], 10) catch return .{ .name = host, .port = null };
    return .{ .name = host[0..colon], .port = port };
}

/// `s` with `%XX` escapes decoded, and `+` as a space when `plus` (form
/// encoding). An escape that isn't two hex digits is kept as it is.
pub fn unescape(allocator: Allocator, s: []const u8, plus: bool) Allocator.Error![]u8 {
    var out = try allocator.alloc(u8, s.len);
    var len: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '%' and i + 2 < s.len and std.ascii.isHex(s[i + 1]) and std.ascii.isHex(s[i + 2])) {
            out[len] = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch unreachable;
            i += 2;
        } else {
            out[len] = if (plus and c == '+') ' ' else c;
        }
        len += 1;
    }
    return allocator.realloc(out, len) catch out[0..len];
}

/// `s` percent-encoded for a query string or form: everything but
/// unreserved characters (RFC 3986) escaped, with spaces as `+`.
pub fn escape(allocator: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try out.append(allocator, c);
        } else if (c == ' ') {
            try out.append(allocator, '+');
        } else {
            try out.print(allocator, "%{X:0>2}", .{c});
        }
    }
    return out.toOwnedSlice(allocator);
}

/// The `key=value` pairs of a query string or form body, separated by `&`
/// (or `;`). Neither part is decoded; a pair without `=` has a `null`
/// value, and empty pairs are skipped.
pub const QueryIterator = struct {
    rest: []const u8,

    /// One raw query pair.
    pub const Pair = struct { key: []const u8, value: ?[]const u8 };

    /// Iterate the pairs of `query` (without the leading `?`).
    pub fn init(query: []const u8) QueryIterator {
        return .{ .rest = query };
    }

    /// The next non-empty pair, or null at the end.
    pub fn next(it: *QueryIterator) ?Pair {
        while (it.rest.len > 0) {
            const end = std.mem.indexOfAny(u8, it.rest, "&;") orelse it.rest.len;
            const pair = it.rest[0..end];
            it.rest = if (end < it.rest.len) it.rest[end + 1 ..] else "";
            if (pair.len == 0) continue;
            if (std.mem.indexOfScalar(u8, pair, '=')) |eq| return .{ .key = pair[0..eq], .value = pair[eq + 1 ..] };
            return .{ .key = pair, .value = null };
        }
        return null;
    }
};

/// The parts of a (decoded) Rack-style nested parameter name:
/// `user[name]` is `user`, `name`; `tags[]` is `tags`, then an empty part
/// meaning "append". A name with unbalanced brackets is one plain part.
pub const ParamKeyIterator = struct {
    key: []const u8,
    pos: usize = 0,
    plain: bool,

    /// Iterate the parts of the parameter name `key`.
    pub fn init(key: []const u8) ParamKeyIterator {
        return .{ .key = key, .plain = !balanced(key) };
    }

    fn balanced(key: []const u8) bool {
        const open = std.mem.indexOfScalar(u8, key, '[') orelse return false;
        if (open == 0) return false;
        var i = open;
        while (i < key.len) {
            if (key[i] != '[') return false;
            const close = std.mem.indexOfScalarPos(u8, key, i, ']') orelse return false;
            if (std.mem.indexOfScalar(u8, key[i + 1 .. close], '[') != null) return false;
            i = close + 1;
        }
        return true;
    }

    /// The next part (empty for `[]`), or null after the last.
    pub fn next(it: *ParamKeyIterator) ?[]const u8 {
        if (it.pos >= it.key.len) return null;
        if (it.plain) {
            it.pos = it.key.len;
            return it.key;
        }
        if (it.pos == 0) {
            const open = std.mem.indexOfScalar(u8, it.key, '[').?;
            it.pos = open;
            return it.key[0..open];
        }
        const close = std.mem.indexOfScalarPos(u8, it.key, it.pos, ']').?;
        const part = it.key[it.pos + 1 .. close];
        it.pos = close + 1;
        return part;
    }
};

/// The cookies in a `Cookie` header, as `name=value` pairs separated by
/// `;`. Names and values aren't decoded; a value in double quotes loses
/// them.
pub const CookieIterator = struct {
    rest: []const u8,

    /// One cookie, undecoded.
    pub const Cookie = struct { name: []const u8, value: []const u8 };

    /// Iterate the cookies of a `Cookie` header value.
    pub fn init(header: []const u8) CookieIterator {
        return .{ .rest = header };
    }

    /// The next cookie, or null at the end. Pieces without `=` are skipped.
    pub fn next(it: *CookieIterator) ?Cookie {
        while (it.rest.len > 0) {
            const end = std.mem.indexOfScalar(u8, it.rest, ';') orelse it.rest.len;
            const pair = std.mem.trim(u8, it.rest[0..end], " \t");
            it.rest = if (end < it.rest.len) it.rest[end + 1 ..] else "";
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            const name = std.mem.trim(u8, pair[0..eq], " \t");
            if (name.len == 0) continue;
            var val = std.mem.trim(u8, pair[eq + 1 ..], " \t");
            if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') val = val[1 .. val.len - 1];
            return .{ .name = name, .value = val };
        }
        return null;
    }
};

//------------------------------------------------------------------------------
// Responses
//------------------------------------------------------------------------------

/// The reason phrase for `status`, or `null` for an unregistered code.
pub fn reasonPhrase(status: u16) ?[]const u8 {
    return switch (status) {
        100 => "Continue",
        101 => "Switching Protocols",
        103 => "Early Hints",
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        203 => "Non-Authoritative Information",
        204 => "No Content",
        205 => "Reset Content",
        206 => "Partial Content",
        300 => "Multiple Choices",
        301 => "Moved Permanently",
        302 => "Found",
        303 => "See Other",
        304 => "Not Modified",
        307 => "Temporary Redirect",
        308 => "Permanent Redirect",
        400 => "Bad Request",
        401 => "Unauthorized",
        402 => "Payment Required",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        406 => "Not Acceptable",
        407 => "Proxy Authentication Required",
        408 => "Request Timeout",
        409 => "Conflict",
        410 => "Gone",
        411 => "Length Required",
        412 => "Precondition Failed",
        413 => "Content Too Large",
        414 => "URI Too Long",
        415 => "Unsupported Media Type",
        416 => "Range Not Satisfiable",
        417 => "Expectation Failed",
        418 => "I'm a teapot",
        421 => "Misdirected Request",
        422 => "Unprocessable Content",
        425 => "Too Early",
        426 => "Upgrade Required",
        428 => "Precondition Required",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        451 => "Unavailable For Legal Reasons",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        505 => "HTTP Version Not Supported",
        507 => "Insufficient Storage",
        511 => "Network Authentication Required",
        else => null,
    };
}

/// Whether a response with `status` never has a body (1xx, 204, 304).
pub fn statusHasNoBody(status: u16) bool {
    return status < 200 or status == 204 or status == 304;
}

/// Whether `header` can be written as-is: a token name and a value with
/// no CR, LF, or NUL.
pub fn validHeader(header: Header) bool {
    if (!isToken(header.name)) return false;
    return std.mem.indexOfAny(u8, header.value, "\r\n\x00") == null;
}

/// How `writeResponse` frames a response.
pub const SerializeOptions = struct {
    version: Version = .@"HTTP/1.1",
    /// A reply to HEAD: headers as for the full response, but no body.
    head: bool = false,
};

/// Why a response could not be written: the writer failed, the status is
/// outside 100-999, or a header name or value is malformed (which would
/// allow response splitting).
pub const SerializeError = error{ WriteFailed, InvalidStatus, InvalidHeader };

/// Write a response: the status line, `headers` in order, a
/// `Content-Length` for `body` unless the headers give a length or a
/// transfer coding or the status has no body, then the body.
pub fn writeResponse(w: *std.Io.Writer, status: u16, headers: []const Header, body: []const u8, options: SerializeOptions) SerializeError!void {
    if (status < 100 or status > 999) return error.InvalidStatus;
    try w.print("{s} {d} {s}\r\n", .{ options.version.text(), status, reasonPhrase(status) orelse "" });
    var has_length = false;
    const no_body = statusHasNoBody(status);
    for (headers) |h| {
        if (!validHeader(h)) return error.InvalidHeader;
        if (std.ascii.eqlIgnoreCase(h.name, "content-length") or std.ascii.eqlIgnoreCase(h.name, "transfer-encoding")) {
            if (no_body) continue;
            has_length = true;
        }
        try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    if (!has_length and !no_body) try w.print("Content-Length: {d}\r\n", .{body.len});
    try w.writeAll("\r\n");
    if (!no_body and !options.head) try w.writeAll(body);
}

//------------------------------------------------------------------------------
// Routes
//------------------------------------------------------------------------------
//
// A route pattern is a path whose segments are literal text, `:name`
// parameters (which may share a segment with literal text, as in
// `/files/:name.:ext`, but not sit back to back), or, as the whole last
// segment, a splat: `*name`, or a bare `*` captured as `splat`, which
// takes the rest of the path, slashes and all.

/// A route pattern is malformed: it doesn't start with `/`, has a `:` with
/// no name or directly after another parameter, has a `*` splat that isn't
/// a whole final segment, or has a `?` or `#`.
pub const RouteError = error{InvalidRoute};

/// What a route pattern captured from a path: `value` is still
/// percent-encoded, as the path was.
pub const Capture = struct { name: []const u8, value: []const u8, splat: bool };

fn isParamChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn paramEnd(segment: []const u8, start: usize) usize {
    var i = start;
    while (i < segment.len and isParamChar(segment[i])) i += 1;
    return i;
}

/// Check that `pattern` is a route pattern (see above).
pub fn validateRoute(pattern: []const u8) RouteError!void {
    if (pattern.len == 0 or pattern[0] != '/') return error.InvalidRoute;
    var segments = std.mem.splitScalar(u8, pattern[1..], '/');
    while (segments.next()) |segment| {
        if (segment.len > 0 and segment[0] == '*') {
            if (segments.peek() != null or paramEnd(segment, 1) != segment.len) return error.InvalidRoute;
            continue;
        }
        var i: usize = 0;
        var after_param = false;
        while (i < segment.len) {
            switch (segment[i]) {
                '*', '?', '#' => return error.InvalidRoute,
                ':' => {
                    const end = paramEnd(segment, i + 1);
                    if (after_param or end == i + 1) return error.InvalidRoute;
                    i = end;
                    after_param = true;
                },
                else => {
                    i += 1;
                    after_param = false;
                },
            }
        }
    }
}

/// Match `path` against the valid route `pattern`, appending what it
/// captures to `out` in pattern order. On no match, `out` is left as it
/// was. Matching is exact: `/users` and `/users/` are different paths,
/// and a splat needs the slash before it (`/files/*` doesn't match
/// `/files`). A parameter matches one or more characters within a
/// segment, as many as still let the rest of the segment match.
pub fn matchRoute(allocator: Allocator, pattern: []const u8, path: []const u8, out: *std.ArrayList(Capture)) Allocator.Error!bool {
    const mark = out.items.len;
    if (matchSegments(allocator, pattern, path, out)) |matched| {
        if (matched) return true;
    } else |err| {
        out.shrinkRetainingCapacity(mark);
        return err;
    }
    out.shrinkRetainingCapacity(mark);
    return false;
}

fn matchSegments(allocator: Allocator, pattern: []const u8, path: []const u8, out: *std.ArrayList(Capture)) Allocator.Error!bool {
    if (pattern.len == 0 or path.len == 0 or path[0] != '/') return false;
    var segments = std.mem.splitScalar(u8, pattern[1..], '/');
    var rest: ?[]const u8 = path[1..];
    while (segments.next()) |segment| {
        const remaining = rest orelse return false;
        if (segment.len > 0 and segment[0] == '*') {
            try out.append(allocator, .{ .name = if (segment.len == 1) "splat" else segment[1..], .value = remaining, .splat = true });
            return true;
        }
        const piece = if (std.mem.indexOfScalar(u8, remaining, '/')) |slash| blk: {
            rest = remaining[slash + 1 ..];
            break :blk remaining[0..slash];
        } else blk: {
            rest = null;
            break :blk remaining;
        };
        if (!try matchSegment(allocator, segment, piece, out)) return false;
    }
    return rest == null;
}

fn matchSegment(allocator: Allocator, segment: []const u8, piece: []const u8, out: *std.ArrayList(Capture)) Allocator.Error!bool {
    if (segment.len == 0) return piece.len == 0;
    if (segment[0] != ':') {
        const literal = segment[0 .. std.mem.indexOfScalar(u8, segment, ':') orelse segment.len];
        if (!std.mem.startsWith(u8, piece, literal)) return false;
        return matchSegment(allocator, segment[literal.len..], piece[literal.len..], out);
    }
    const end = paramEnd(segment, 1);
    var len = piece.len;
    while (len >= 1) : (len -= 1) {
        const mark = out.items.len;
        try out.append(allocator, .{ .name = segment[1..end], .value = piece[0..len], .splat = false });
        if (try matchSegment(allocator, segment[end..], piece[len..], out)) return true;
        out.shrinkRetainingCapacity(mark);
    }
    return false;
}

//------------------------------------------------------------------------------
// Static files
//------------------------------------------------------------------------------

/// Whether request path `path` is `prefix` or under it, segment-wise:
/// `/assets` covers `/assets` and `/assets/app.css`, not `/assetsx`.
pub fn pathUnder(path: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    if (path.len == prefix.len or prefix.len == 0 or prefix[prefix.len - 1] == '/') return true;
    return path[prefix.len] == '/';
}

/// The file under the directory `root` that request path `path` names,
/// percent-decoded, with `index` appended to a path ending in `/`; `null`
/// when `path` could reach outside `root` (a `.` or `..` segment, a
/// backslash, or a NUL byte, encoded or not).
pub fn staticPath(allocator: Allocator, root: []const u8, path: []const u8, index: []const u8) Allocator.Error!?[]u8 {
    const decoded = try unescape(allocator, path, false);
    defer allocator.free(decoded);
    if (decoded.len == 0 or decoded[0] != '/') return null;
    if (std.mem.indexOfAny(u8, decoded, "\\\x00") != null) return null;
    var segments = std.mem.splitScalar(u8, decoded[1..], '/');
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return null;
    }
    const base = std.mem.trimEnd(u8, root, "/");
    const suffix: []const u8 = if (decoded[decoded.len - 1] == '/') index else "";
    return try std.mem.concat(allocator, u8, &.{ base, decoded, suffix });
}

/// The media type for a file named `path`, by its extension (any case).
pub fn mimeType(path: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return "application/octet-stream";
    if (std.mem.indexOfScalarPos(u8, path, dot, '/') != null) return "application/octet-stream";
    const ext = path[dot + 1 ..];
    const table = [_]struct { []const u8, []const u8 }{
        .{ "html", "text/html; charset=utf-8" },     .{ "htm", "text/html; charset=utf-8" },
        .{ "css", "text/css; charset=utf-8" },       .{ "js", "text/javascript; charset=utf-8" },
        .{ "mjs", "text/javascript; charset=utf-8" }, .{ "json", "application/json" },
        .{ "map", "application/json" },              .{ "txt", "text/plain; charset=utf-8" },
        .{ "md", "text/markdown; charset=utf-8" },   .{ "csv", "text/csv; charset=utf-8" },
        .{ "xml", "application/xml" },               .{ "svg", "image/svg+xml" },
        .{ "png", "image/png" },                     .{ "jpg", "image/jpeg" },
        .{ "jpeg", "image/jpeg" },                   .{ "gif", "image/gif" },
        .{ "webp", "image/webp" },                   .{ "avif", "image/avif" },
        .{ "ico", "image/x-icon" },                  .{ "wasm", "application/wasm" },
        .{ "pdf", "application/pdf" },               .{ "zip", "application/zip" },
        .{ "woff", "font/woff" },                    .{ "woff2", "font/woff2" },
        .{ "ttf", "font/ttf" },                      .{ "otf", "font/otf" },
        .{ "mp3", "audio/mpeg" },                    .{ "wav", "audio/wav" },
        .{ "mp4", "video/mp4" },                     .{ "webm", "video/webm" },
    };
    for (table) |entry| {
        if (std.ascii.eqlIgnoreCase(ext, entry[0])) return entry[1];
    }
    return "application/octet-stream";
}

//------------------------------------------------------------------------------
// Templates
//------------------------------------------------------------------------------
//
// An ERB-like template is text with tags in it:
//
//   <%= expr %>    the value of `expr`, HTML-escaped
//   <%== expr %>   the value of `expr`, as it is
//   <% code %>     code run for its effect (`if`, `each do |x|`, `end`, ...)
//   <%# note %>    a comment
//   <%% and %%>    a literal `<%` and `%>`
//
// A `<% %>` or `<%# %>` tag alone on its line takes the whole line with
// it, indentation and newline, so control flow leaves no blank lines.
// Elsewhere `-%>` drops the newline after a tag, and `<%-` the spaces and
// tabs before it.
//
// `compileTemplate` turns a template into Fola source that builds the
// result in `__fola_out` and evaluates to it, with each local in
// `locals` first read from the `__fola_locals` Hash (by Symbol). Text is
// emitted as single-quoted literals holding its newlines as they are, so
// line N of the template is line N of the source and a parse or runtime
// error points at the right template line.

/// Why a template failed to compile: a `<%` without its `%>`, or a local
/// variable name that isn't a valid identifier.
pub const TemplateError = error{ UnterminatedTag, InvalidLocal, OutOfMemory };

/// Where a template failed to compile.
pub const TemplateDiagnostic = struct { line: usize = 0 };

const TagKind = enum { expr, raw, code, comment };

/// Whether `name` can be a local variable: a lowercase letter or `_`
/// first, then letters, digits, and `_`.
pub fn isLocalName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!(std.ascii.isLower(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    const keywords = [_][]const u8{ "alias", "and", "begin", "break", "case", "class", "def", "defined", "do", "else", "elsif", "end", "ensure", "false", "for", "if", "in", "module", "next", "nil", "not", "or", "redo", "rescue", "retry", "return", "self", "super", "then", "true", "undef", "unless", "until", "when", "while", "yield", "__method__", "__FILE__", "__LINE__" };
    for (keywords) |k| if (std.mem.eql(u8, name, k)) return false;
    return true;
}

/// Compile the ERB-like `source` (see above) to Fola source.
pub fn compileTemplate(allocator: Allocator, source: []const u8, locals: []const []const u8, diagnostic: ?*TemplateDiagnostic) TemplateError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (locals) |name| {
        if (!isLocalName(name)) return error.InvalidLocal;
        try out.print(allocator, "{s} = __fola_locals[:{s}]; ", .{ name, name });
    }
    try out.appendSlice(allocator, "__fola_out = []; ");

    // Text not yet emitted, gathered so `<%%` joins the text around it.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    var pos: usize = 0;
    while (pos < source.len) {
        const open = std.mem.indexOfPos(u8, source, pos, "<%") orelse {
            try appendLiteral(allocator, &text, source[pos..]);
            break;
        };
        try appendLiteral(allocator, &text, source[pos..open]);
        var start = open + 2;
        if (start < source.len and source[start] == '%') {
            try text.appendSlice(allocator, "<%");
            pos = start + 1;
            continue;
        }
        var kind: TagKind = .code;
        var strip_before = false;
        if (std.mem.startsWith(u8, source[start..], "==")) {
            kind = .raw;
            start += 2;
        } else if (std.mem.startsWith(u8, source[start..], "=")) {
            kind = .expr;
            start += 1;
        } else if (std.mem.startsWith(u8, source[start..], "#")) {
            kind = .comment;
            start += 1;
        } else if (std.mem.startsWith(u8, source[start..], "-")) {
            strip_before = true;
            start += 1;
        }
        const close = std.mem.indexOfPos(u8, source, start, "%>") orelse {
            if (diagnostic) |d| d.line = std.mem.count(u8, source[0..open], "\n") + 1;
            return error.UnterminatedTag;
        };
        var content = source[start..close];
        var after = close + 2;
        var strip_newline = false;
        if (content.len > 0 and content[content.len - 1] == '-') {
            content = content[0 .. content.len - 1];
            strip_newline = true;
        }

        // A code or comment tag alone on its line takes the line.
        // Only spaces and tabs sit between the line's start and the tag,
        // and they are all in `text` (another tag would have been seen).
        const newline_len = newlineAt(source, after);
        const alone = (kind == .code or kind == .comment) and isLineStart(source, open) and (newline_len > 0 or after == source.len);
        if (alone or strip_before) {
            var keep = text.items.len;
            while (keep > 0 and (text.items[keep - 1] == ' ' or text.items[keep - 1] == '\t')) keep -= 1;
            text.shrinkRetainingCapacity(keep);
        }
        if (alone or strip_newline) {
            after += newline_len;
            strip_newline = newline_len > 0;
        }

        try flushText(allocator, &out, &text);
        switch (kind) {
            .expr => try out.print(allocator, "__fola_out << Fola::Web.escape_html(({s})); ", .{content}),
            .raw => try out.print(allocator, "__fola_out << (({s})).to_s; ", .{content}),
            .code => try out.print(allocator, "{s}; ", .{content}),
            // Keep the comment's lines, so later lines still line up.
            .comment => for (0..std.mem.count(u8, content, "\n")) |_| try out.append(allocator, '\n'),
        }
        // The newline the tag took still ends a source line.
        if (strip_newline) try out.append(allocator, '\n');
        pos = after;
    }
    try flushText(allocator, &out, &text);
    try out.appendSlice(allocator, "__fola_out.join\n");
    return out.toOwnedSlice(allocator);
}

/// Append template text, turning `%%>` into `%>`.
fn appendLiteral(allocator: Allocator, text: *std.ArrayList(u8), piece: []const u8) Allocator.Error!void {
    var rest = piece;
    while (std.mem.indexOf(u8, rest, "%%>")) |i| {
        try text.appendSlice(allocator, rest[0..i]);
        try text.appendSlice(allocator, "%>");
        rest = rest[i + 3 ..];
    }
    try text.appendSlice(allocator, rest);
}

fn isLineStart(source: []const u8, index: usize) bool {
    var i = index;
    while (i > 0) {
        i -= 1;
        switch (source[i]) {
            ' ', '\t' => continue,
            '\n' => return true,
            else => return false,
        }
    }
    return true;
}

/// The length of the line end (`\n` or `\r\n`) at `index`, or 0.
fn newlineAt(source: []const u8, index: usize) usize {
    if (std.mem.startsWith(u8, source[index..], "\n")) return 1;
    if (std.mem.startsWith(u8, source[index..], "\r\n")) return 2;
    return 0;
}

/// Emit the gathered text as a single-quoted literal.
fn flushText(allocator: Allocator, out: *std.ArrayList(u8), text: *std.ArrayList(u8)) Allocator.Error!void {
    if (text.items.len == 0) return;
    try out.appendSlice(allocator, "__fola_out << '");
    for (text.items) |c| {
        if (c == '\\' or c == '\'') try out.append(allocator, '\\');
        try out.append(allocator, c);
    }
    try out.appendSlice(allocator, "'; ");
    text.clearRetainingCapacity();
}

/// `s` with `&`, `<`, `>`, `"`, and `'` escaped for HTML text and
/// attribute values.
pub fn escapeHtml(allocator: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, s.len);
    for (s) |c| switch (c) {
        '&' => try out.appendSlice(allocator, "&amp;"),
        '<' => try out.appendSlice(allocator, "&lt;"),
        '>' => try out.appendSlice(allocator, "&gt;"),
        '"' => try out.appendSlice(allocator, "&quot;"),
        '\'' => try out.appendSlice(allocator, "&#39;"),
        else => try out.append(allocator, c),
    };
    return out.toOwnedSlice(allocator);
}

//------------------------------------------------------------------------------
// WebSockets (RFC 6455)
//------------------------------------------------------------------------------
//
// The opening handshake is an HTTP/1.1 GET with `Upgrade: websocket`,
// `Connection: Upgrade`, `Sec-WebSocket-Version: 13`, and a
// `Sec-WebSocket-Key` (16 random bytes in base64), answered with a 101
// whose `Sec-WebSocket-Accept` is `acceptKey` of that key. After it both
// sides send frames: `parseFrame` reads one from the start of a buffer
// (or reports it isn't all there yet), `writeFrame` writes one, and an
// `Assembler` joins fragmented frames into messages and checks what the
// protocol requires of them along the way.

/// The GUID RFC 6455 appends to a handshake key before hashing it.
pub const websocket_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// `Sec-WebSocket-Accept` for a `Sec-WebSocket-Key`: the base64 SHA-1 of
/// the key and the protocol's GUID.
pub fn acceptKey(key: []const u8) [28]u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(std.mem.trim(u8, key, " \t"));
    sha.update(websocket_guid);
    var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    sha.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

/// Whether `key` is a valid `Sec-WebSocket-Key`: 16 bytes in base64.
pub fn validWebSocketKey(key: []const u8) bool {
    const trimmed = std.mem.trim(u8, key, " \t");
    if (trimmed.len != 24) return false;
    var decoded: [18]u8 = undefined;
    const size = std.base64.standard.Decoder.calcSizeForSlice(trimmed) catch return false;
    if (size != 16) return false;
    std.base64.standard.Decoder.decode(decoded[0..size], trimmed) catch return false;
    return true;
}

/// Whether the comma-separated header `list` holds `token`, in any case
/// (`Connection: keep-alive, Upgrade`).
pub fn headerListHas(list: []const u8, token: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |item| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, item, " \t"), token)) return true;
    }
    return false;
}

/// A WebSocket frame opcode (RFC 6455 section 5.2); unknown values are kept
/// so the parser can reject them.
pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
    _,

    /// Whether this is a control opcode (close, ping, pong, or reserved 0xB-0xF).
    pub fn isControl(op: Opcode) bool {
        return @intFromEnum(op) & 0x8 != 0;
    }

    /// Whether RFC 6455 defines this opcode.
    pub fn known(op: Opcode) bool {
        return switch (op) {
            .continuation, .text, .binary, .close, .ping, .pong => true,
            _ => false,
        };
    }
};

/// One frame, with its payload unmasked (allocated).
pub const Frame = struct {
    fin: bool,
    opcode: Opcode,
    masked: bool,
    payload: []u8,
};

/// What `parseFrame` accepts.
pub const FrameLimits = struct {
    /// The default payload limit, 16 MiB.
    pub const default_max: usize = 16 * 1024 * 1024;

    /// The largest payload accepted, in a frame or a whole message.
    max_payload: usize = default_max,
    /// Whether frames must be masked (`true`: frames from a client, read
    /// by a server), must not be (`false`: from a server), or either.
    require_mask: ?bool = null,
};

/// Why a frame was rejected; `closeCodeFor` gives the close status to send.
pub const FrameError = error{
    ReservedBits,
    UnknownOpcode,
    ControlFrameTooLong,
    FragmentedControlFrame,
    NonMinimalLength,
    FrameTooLarge,
    UnmaskedFrame,
    MaskedFrame,
    OutOfMemory,
};

/// The outcome of `parseFrame`: a whole frame and the bytes it used, or a
/// buffer that ends before the frame does.
pub const FrameParsed = union(enum) {
    incomplete,
    complete: struct { frame: Frame, consumed: usize },
};

/// Read one frame from the start of `bytes`.
pub fn parseFrame(allocator: Allocator, bytes: []const u8, limits: FrameLimits) FrameError!FrameParsed {
    if (bytes.len < 2) return .incomplete;
    const b0 = bytes[0];
    const b1 = bytes[1];
    if (b0 & 0x70 != 0) return error.ReservedBits;
    const opcode: Opcode = @enumFromInt(@as(u4, @truncate(b0)));
    if (!opcode.known()) return error.UnknownOpcode;
    const fin = b0 & 0x80 != 0;
    const masked = b1 & 0x80 != 0;
    if (limits.require_mask) |must| {
        if (must and !masked) return error.UnmaskedFrame;
        if (!must and masked) return error.MaskedFrame;
    }
    var pos: usize = 2;
    var length: u64 = b1 & 0x7F;
    if (opcode.isControl()) {
        if (!fin) return error.FragmentedControlFrame;
        if (length > 125) return error.ControlFrameTooLong;
    }
    if (length == 126) {
        if (bytes.len < 4) return .incomplete;
        length = std.mem.readInt(u16, bytes[2..4], .big);
        if (length < 126) return error.NonMinimalLength;
        pos = 4;
    } else if (length == 127) {
        if (bytes.len < 10) return .incomplete;
        length = std.mem.readInt(u64, bytes[2..10], .big);
        if (length >> 63 != 0) return error.FrameTooLarge;
        if (length <= 0xFFFF) return error.NonMinimalLength;
        pos = 10;
    }
    if (length > limits.max_payload) return error.FrameTooLarge;
    var mask: [4]u8 = .{ 0, 0, 0, 0 };
    if (masked) {
        if (bytes.len < pos + 4) return .incomplete;
        mask = bytes[pos..][0..4].*;
        pos += 4;
    }
    const len: usize = @intCast(length);
    if (bytes.len - pos < len) return .incomplete;
    const payload = try allocator.dupe(u8, bytes[pos .. pos + len]);
    if (masked) applyMask(payload, mask);
    return .{ .complete = .{ .frame = .{ .fin = fin, .opcode = opcode, .masked = masked, .payload = payload }, .consumed = pos + len } };
}

fn applyMask(payload: []u8, mask: [4]u8) void {
    for (payload, 0..) |*b, i| b.* ^= mask[i % 4];
}

/// Write one frame, masked with `mask` when given (as a client must).
pub fn writeFrame(w: *std.Io.Writer, fin: bool, opcode: Opcode, payload: []const u8, mask: ?[4]u8) std.Io.Writer.Error!void {
    try w.writeByte(@as(u8, if (fin) 0x80 else 0) | @intFromEnum(opcode));
    const mask_bit: u8 = if (mask != null) 0x80 else 0;
    if (payload.len < 126) {
        try w.writeByte(mask_bit | @as(u8, @intCast(payload.len)));
    } else if (payload.len <= 0xFFFF) {
        try w.writeByte(mask_bit | 126);
        try w.writeInt(u16, @intCast(payload.len), .big);
    } else {
        try w.writeByte(mask_bit | 127);
        try w.writeInt(u64, payload.len, .big);
    }
    if (mask) |m| {
        try w.writeAll(&m);
        for (payload, 0..) |b, i| try w.writeByte(b ^ m[i % 4]);
    } else {
        try w.writeAll(payload);
    }
}

/// Whether a close frame may carry status `code` (RFC 6455 section 7.4).
pub fn validCloseCode(code: u16) bool {
    return switch (code) {
        1000...1003, 1007...1011 => true,
        3000...4999 => true,
        else => false,
    };
}

/// A close frame's payload: the status code (big-endian) and reason.
pub fn closePayload(allocator: Allocator, code: u16, reason: []const u8) Allocator.Error![]u8 {
    const out = try allocator.alloc(u8, 2 + reason.len);
    std.mem.writeInt(u16, out[0..2], code, .big);
    @memcpy(out[2..], reason);
    return out;
}

/// What a `Message` carries.
pub const MessageKind = enum { text, binary, ping, pong, close };

/// A whole message, or a control frame. A `close` with no status code
/// has `code` 1005 ("no status received").
pub const Message = struct {
    kind: MessageKind,
    data: []const u8,
    code: u16 = 0,
};

/// Why an `Assembler` rejected a frame: a continuation with no message in
/// progress, a new data frame before the last one finished, text that isn't
/// UTF-8, a message over the limit, or a malformed close payload.
pub const AssembleError = error{
    UnexpectedContinuation,
    ExpectedContinuation,
    InvalidUtf8,
    MessageTooLarge,
    InvalidClosePayload,
    OutOfMemory,
};

/// What went wrong, for a `FrameError` or `AssembleError`.
pub fn frameErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.ReservedBits => "reserved bits set",
        error.UnknownOpcode => "unknown opcode",
        error.ControlFrameTooLong => "control frame payload over 125 bytes",
        error.FragmentedControlFrame => "fragmented control frame",
        error.NonMinimalLength => "payload length not minimally encoded",
        error.FrameTooLarge => "frame too large",
        error.UnmaskedFrame => "unmasked frame from a client",
        error.MaskedFrame => "masked frame from a server",
        error.UnexpectedContinuation => "continuation frame with no message to continue",
        error.ExpectedContinuation => "new message before the last one finished",
        error.InvalidUtf8 => "invalid UTF-8 in a text message",
        error.MessageTooLarge => "message too large",
        error.InvalidClosePayload => "invalid close frame",
        else => "protocol error",
    };
}

/// The status to close the connection with after `err`.
pub fn closeCodeFor(err: anyerror) u16 {
    return switch (err) {
        error.InvalidUtf8 => 1007,
        error.FrameTooLarge, error.MessageTooLarge => 1009,
        else => 1002,
    };
}

/// Joins the frames of fragmented messages. `feed` takes each frame in
/// turn and returns a message once one is whole: a data message when its
/// last frame arrives, or a control frame (which may arrive between the
/// fragments of a data message) at once. Messages own their data.
pub const Assembler = struct {
    kind: ?MessageKind = null,
    buffer: std.ArrayList(u8) = .empty,
    max_message: usize = 16 * 1024 * 1024,

    /// Free any partially assembled message.
    pub fn deinit(self: *Assembler, allocator: Allocator) void {
        self.buffer.deinit(allocator);
    }

    /// Take the next frame; returns a message once one is complete, else null.
    pub fn feed(self: *Assembler, allocator: Allocator, frame: Frame) AssembleError!?Message {
        switch (frame.opcode) {
            .ping, .pong => return .{ .kind = if (frame.opcode == .ping) .ping else .pong, .data = try allocator.dupe(u8, frame.payload) },
            .close => {
                if (frame.payload.len == 0) return .{ .kind = .close, .data = "", .code = 1005 };
                if (frame.payload.len == 1) return error.InvalidClosePayload;
                const code = std.mem.readInt(u16, frame.payload[0..2], .big);
                if (!validCloseCode(code)) return error.InvalidClosePayload;
                const reason = frame.payload[2..];
                if (!std.unicode.utf8ValidateSlice(reason)) return error.InvalidUtf8;
                return .{ .kind = .close, .data = try allocator.dupe(u8, reason), .code = code };
            },
            .text, .binary => {
                if (self.kind != null) return error.ExpectedContinuation;
                const kind: MessageKind = if (frame.opcode == .text) .text else .binary;
                if (frame.fin) {
                    if (kind == .text and !std.unicode.utf8ValidateSlice(frame.payload)) return error.InvalidUtf8;
                    return .{ .kind = kind, .data = try allocator.dupe(u8, frame.payload) };
                }
                self.kind = kind;
                self.buffer.clearRetainingCapacity();
                try self.append(allocator, frame.payload);
                return null;
            },
            .continuation => {
                const kind = self.kind orelse return error.UnexpectedContinuation;
                try self.append(allocator, frame.payload);
                if (!frame.fin) return null;
                self.kind = null;
                if (kind == .text and !std.unicode.utf8ValidateSlice(self.buffer.items)) return error.InvalidUtf8;
                return .{ .kind = kind, .data = try allocator.dupe(u8, self.buffer.items) };
            },
            _ => unreachable,
        }
    }

    fn append(self: *Assembler, allocator: Allocator, payload: []const u8) AssembleError!void {
        if (self.buffer.items.len + payload.len > self.max_message) return error.MessageTooLarge;
        try self.buffer.appendSlice(allocator, payload);
    }
};

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

fn parseComplete(arena: Allocator, bytes: []const u8) !Request {
    const parsed = try parse(arena, bytes, .{});
    try testing.expect(parsed == .complete);
    try testing.expectEqual(bytes.len, parsed.complete.consumed);
    return parsed.complete.request;
}

test "parse: a GET with a query string and headers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const request = try parseComplete(arena.allocator(), "GET /search?q=zig&page=2 HTTP/1.1\r\nHost: example.com:8080\r\nUser-Agent:  curl/8 \r\nAccept: */*\r\n\r\n");
    try testing.expectEqualStrings("GET", request.method);
    try testing.expectEqualStrings("/search?q=zig&page=2", request.target);
    try testing.expectEqualStrings("/search", request.path);
    try testing.expectEqualStrings("q=zig&page=2", request.query);
    try testing.expectEqual(Version.@"HTTP/1.1", request.version);
    try testing.expectEqual(@as(usize, 3), request.headers.len);
    try testing.expectEqualStrings("curl/8", request.header("user-agent").?);
    try testing.expectEqualStrings("example.com:8080", request.host().?);
    try testing.expectEqualStrings("", request.body);
    try testing.expect(request.keep_alive);
}

test "parse: a POST body by Content-Length, and a pipelined request after it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const first = "POST /users HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 13\r\n\r\nname=Ada&id=1";
    const bytes = first ++ "GET / HTTP/1.1\r\nHost: x\r\n\r\n";
    const parsed = try parse(arena.allocator(), bytes, .{});
    try testing.expectEqual(first.len, parsed.complete.consumed);
    try testing.expectEqualStrings("name=Ada&id=1", parsed.complete.request.body);
    const second = try parseComplete(arena.allocator(), bytes[parsed.complete.consumed..]);
    try testing.expectEqualStrings("GET", second.method);
}

test "parse: a chunked body is decoded, with extensions and trailers dropped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const request = try parseComplete(arena.allocator(), "POST /up HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: Chunked\r\n\r\n5;name=v\r\nhello\r\n6\r\n world\r\n0\r\nX-Checksum: 1\r\n\r\n");
    try testing.expectEqualStrings("hello world", request.body);
}

test "parse: incomplete input at every cut point is reported as incomplete" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const messages = [_][]const u8{
        "POST /a?b=c HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\nbody",
        "PUT /a HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nbody\r\n0\r\n\r\n",
    };
    for (messages) |message| {
        for (0..message.len) |cut| {
            const parsed = try parse(arena.allocator(), message[0..cut], .{});
            try testing.expect(parsed == .incomplete);
        }
        try testing.expect((try parse(arena.allocator(), message, .{})) == .complete);
    }
}

test "parse: bare LF line ends, leading blank lines, and HTTP/1.0 keep-alive" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const lf = try parseComplete(arena.allocator(), "\r\n\nGET / HTTP/1.0\nConnection: Keep-Alive\n\n");
    try testing.expectEqual(Version.@"HTTP/1.0", lf.version);
    try testing.expect(lf.keep_alive);
    const plain = try parseComplete(arena.allocator(), "GET / HTTP/1.0\r\n\r\n");
    try testing.expect(!plain.keep_alive);
    const closing = try parseComplete(arena.allocator(), "GET / HTTP/1.1\r\nHost: x\r\nConnection: keep-alive, close\r\n\r\n");
    try testing.expect(!closing.keep_alive);
}

test "parse: absolute-form, asterisk-form, and authority-form targets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const absolute = try parseComplete(arena.allocator(), "GET http://example.com:81/a/b?x=1#frag HTTP/1.1\r\nHost: ignored\r\n\r\n");
    try testing.expectEqualStrings("example.com:81", absolute.host().?);
    try testing.expectEqualStrings("/a/b", absolute.path);
    try testing.expectEqualStrings("x=1", absolute.query);
    const bare = try parseComplete(arena.allocator(), "GET http://example.com HTTP/1.1\r\nHost: example.com\r\n\r\n");
    try testing.expectEqualStrings("/", bare.path);
    const star = try parseComplete(arena.allocator(), "OPTIONS * HTTP/1.1\r\nHost: x\r\n\r\n");
    try testing.expectEqualStrings("*", star.path);
    const connect = try parseComplete(arena.allocator(), "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n");
    try testing.expectEqualStrings("example.com:443", connect.authority.?);
    try testing.expectError(error.InvalidTarget, parse(arena.allocator(), "GET * HTTP/1.1\r\nHost: x\r\n\r\n", .{}));
}

test "parse: malformed requests are rejected with the right error and status" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { bytes: []const u8, err: ParseError, status: u16 };
    const cases = [_]Case{
        .{ .bytes = "GET /\r\n\r\n", .err = error.InvalidRequestLine, .status = 400 },
        .{ .bytes = "GET  / HTTP/1.1\r\nHost: x\r\n\r\n", .err = error.InvalidTarget, .status = 400 },
        .{ .bytes = "G(T / HTTP/1.1\r\nHost: x\r\n\r\n", .err = error.InvalidMethod, .status = 400 },
        .{ .bytes = "GET / HTTP/2.0\r\nHost: x\r\n\r\n", .err = error.UnsupportedVersion, .status = 505 },
        .{ .bytes = "GET / HTTX/1.1\r\nHost: x\r\n\r\n", .err = error.InvalidRequestLine, .status = 400 },
        .{ .bytes = "GET foo HTTP/1.1\r\nHost: x\r\n\r\n", .err = error.InvalidTarget, .status = 400 },
        .{ .bytes = "GET / HTTP/1.1\r\nHost : x\r\n\r\n", .err = error.InvalidHeader, .status = 400 },
        .{ .bytes = "GET / HTTP/1.1\r\nHost: x\r\nX-A: 1\r\n  folded\r\n\r\n", .err = error.InvalidHeader, .status = 400 },
        .{ .bytes = "GET / HTTP/1.1\r\nHost: x\r\nX-A: a\x00b\r\n\r\n", .err = error.InvalidHeader, .status = 400 },
        .{ .bytes = "GET / HTTP/1.1\r\nHost: x\rX-A: 1\r\n\r\n", .err = error.InvalidHeader, .status = 400 },
        .{ .bytes = "GET / HTTP/1.1\r\nNoColon\r\n\r\n", .err = error.InvalidHeader, .status = 400 },
        .{ .bytes = "GET / HTTP/1.1\r\n\r\n", .err = error.MissingHost, .status = 400 },
        .{ .bytes = "GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", .err = error.MissingHost, .status = 400 },
        .{ .bytes = "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: -1\r\n\r\n", .err = error.InvalidContentLength, .status = 400 },
        .{ .bytes = "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nab", .err = error.InvalidContentLength, .status = 400 },
        .{ .bytes = "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", .err = error.ConflictingLength, .status = 400 },
        .{ .bytes = "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n", .err = error.UnsupportedTransferEncoding, .status = 501 },
        .{ .bytes = "POST / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", .err = error.UnsupportedTransferEncoding, .status = 501 },
        .{ .bytes = "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n", .err = error.InvalidChunk, .status = 400 },
        .{ .bytes = "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nabcd\r\n0\r\n\r\n", .err = error.InvalidChunk, .status = 400 },
    };
    for (cases) |case| {
        try testing.expectError(case.err, parse(a, case.bytes, .{}));
        try testing.expectEqual(case.status, errorStatus(case.err));
    }
    // Repeated identical lengths are one length.
    const same = try parseComplete(a, "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 2, 2\r\n\r\nab");
    try testing.expectEqualStrings("ab", same.body);
}

test "parse: head, header-count, and body limits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const limits: Limits = .{ .max_head_bytes = 64, .max_headers = 2, .max_body_bytes = 4 };
    try testing.expectError(error.HeadersTooLarge, parse(a, "GET /" ++ "a" ** 80 ++ " HTTP/1.1\r\n", limits));
    // Too large even before the head ends.
    try testing.expectError(error.HeadersTooLarge, parse(a, "GET /" ++ "a" ** 80, limits));
    try testing.expectError(error.TooManyHeaders, parse(a, "GET / HTTP/1.1\r\nHost: x\r\nA: 1\r\nB: 2\r\n\r\n", limits));
    try testing.expectError(error.BodyTooLarge, parse(a, "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\n", limits));
    try testing.expectError(error.BodyTooLarge, parse(a, "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n3\r\ndef\r\n0\r\n\r\n", limits));
}

test "parse: no leaks on success, incomplete input, or errors" {
    const a = testing.allocator;
    const ok = try parse(a, "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n0\r\n\r\n", .{});
    a.free(ok.complete.request.headers);
    a.free(ok.complete.request.body);
    _ = try parse(a, "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na", .{});
    _ = try parse(a, "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 9\r\n\r\nab", .{});
    try testing.expectError(error.InvalidChunk, parse(a, "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1\r\naXX", .{}));
    try testing.expectError(error.InvalidHeader, parse(a, "GET / HTTP/1.1\r\nHost: x\r\nBad Name: 1\r\n\r\n", .{}));
}

test "envKey and headerName map header names to env keys and back" {
    const a = testing.allocator;
    const key = try envKey(a, "X-Request-Id");
    defer a.free(key);
    try testing.expectEqualStrings("HTTP_X_REQUEST_ID", key);
    const ct = try envKey(a, "content-type");
    defer a.free(ct);
    try testing.expectEqualStrings("CONTENT_TYPE", ct);
    const name = (try headerName(a, "HTTP_X_REQUEST_ID")).?;
    defer a.free(name);
    try testing.expectEqualStrings("X-Request-Id", name);
    const cl = (try headerName(a, "CONTENT_LENGTH")).?;
    defer a.free(cl);
    try testing.expectEqualStrings("Content-Length", cl);
    try testing.expectEqual(@as(?[]u8, null), try headerName(a, "REQUEST_METHOD"));
    try testing.expectEqualStrings("; ", headerJoiner("Cookie"));
}

test "splitHost: names, ports, and IPv6 literals" {
    try testing.expectEqualStrings("example.com", splitHost("example.com:8080").name);
    try testing.expectEqual(@as(?u16, 8080), splitHost("example.com:8080").port);
    try testing.expectEqual(@as(?u16, null), splitHost("example.com").port);
    try testing.expectEqualStrings("[::1]", splitHost("[::1]:3000").name);
    try testing.expectEqual(@as(?u16, 3000), splitHost("[::1]:3000").port);
    try testing.expectEqual(@as(?u16, null), splitHost("[::1]").port);
    try testing.expectEqualStrings("host:http", splitHost("host:http").name);
}

test "unescape and escape" {
    const a = testing.allocator;
    const decoded = try unescape(a, "a%20b+c%2Bd%zz%4", true);
    defer a.free(decoded);
    try testing.expectEqualStrings("a b c+d%zz%4", decoded);
    const path = try unescape(a, "/a+b%2F", false);
    defer a.free(path);
    try testing.expectEqualStrings("/a+b/", path);
    const encoded = try escape(a, "a b&c=d/é");
    defer a.free(encoded);
    try testing.expectEqualStrings("a+b%26c%3Dd%2F%C3%A9", encoded);
}

test "QueryIterator splits pairs on & and ;" {
    var it = QueryIterator.init("a=1&&b&c=x=y;d=");
    const p1 = it.next().?;
    try testing.expectEqualStrings("a", p1.key);
    try testing.expectEqualStrings("1", p1.value.?);
    const p2 = it.next().?;
    try testing.expectEqualStrings("b", p2.key);
    try testing.expectEqual(@as(?[]const u8, null), p2.value);
    try testing.expectEqualStrings("x=y", it.next().?.value.?);
    try testing.expectEqualStrings("", it.next().?.value.?);
    try testing.expectEqual(@as(?QueryIterator.Pair, null), it.next());
}

test "ParamKeyIterator splits nested parameter names" {
    const expectParts = struct {
        fn f(key: []const u8, expected: []const []const u8) !void {
            var it = ParamKeyIterator.init(key);
            for (expected) |part| try testing.expectEqualStrings(part, it.next().?);
            try testing.expectEqual(@as(?[]const u8, null), it.next());
        }
    }.f;
    try expectParts("name", &.{"name"});
    try expectParts("user[name]", &.{ "user", "name" });
    try expectParts("user[address][city]", &.{ "user", "address", "city" });
    try expectParts("tags[]", &.{ "tags", "" });
    try expectParts("a[b", &.{"a[b"});
    try expectParts("[x]", &.{"[x]"});
    try expectParts("a[b]c", &.{"a[b]c"});
}

test "CookieIterator reads name=value pairs" {
    var it = CookieIterator.init("session=abc; theme=\"dark\";bad; =x; empty=");
    const c1 = it.next().?;
    try testing.expectEqualStrings("session", c1.name);
    try testing.expectEqualStrings("abc", c1.value);
    try testing.expectEqualStrings("dark", it.next().?.value);
    const c3 = it.next().?;
    try testing.expectEqualStrings("empty", c3.name);
    try testing.expectEqualStrings("", c3.value);
    try testing.expectEqual(@as(?CookieIterator.Cookie, null), it.next());
}

test "writeResponse: status line, Content-Length, HEAD, and bodiless statuses" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeResponse(&w, 200, &.{.{ .name = "Content-Type", .value = "text/plain" }}, "hello", .{});
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello", w.buffered());

    w = .fixed(&buf);
    try writeResponse(&w, 200, &.{}, "hello", .{ .head = true });
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n", w.buffered());

    w = .fixed(&buf);
    try writeResponse(&w, 304, &.{.{ .name = "Content-Length", .value = "5" }}, "hello", .{});
    try testing.expectEqualStrings("HTTP/1.1 304 Not Modified\r\n\r\n", w.buffered());

    w = .fixed(&buf);
    try writeResponse(&w, 599, &.{.{ .name = "Content-Length", .value = "2" }}, "ok", .{ .version = .@"HTTP/1.0" });
    try testing.expectEqualStrings("HTTP/1.0 599 \r\nContent-Length: 2\r\n\r\nok", w.buffered());

    w = .fixed(&buf);
    try testing.expectError(error.InvalidHeader, writeResponse(&w, 200, &.{.{ .name = "X", .value = "a\r\nb: c" }}, "", .{}));
    try testing.expectError(error.InvalidStatus, writeResponse(&w, 42, &.{}, "", .{}));
}

fn expectRoute(pattern: []const u8, path: []const u8, expected: ?[]const []const u8) !void {
    try validateRoute(pattern);
    var out: std.ArrayList(Capture) = .empty;
    defer out.deinit(testing.allocator);
    const matched = try matchRoute(testing.allocator, pattern, path, &out);
    const want = expected orelse {
        try testing.expect(!matched);
        try testing.expectEqual(@as(usize, 0), out.items.len);
        return;
    };
    try testing.expect(matched);
    try testing.expectEqual(want.len, out.items.len * 2);
    for (out.items, 0..) |c, i| {
        try testing.expectEqualStrings(want[i * 2], c.name);
        try testing.expectEqualStrings(want[i * 2 + 1], c.value);
    }
}

test "matchRoute: literal paths match exactly" {
    try expectRoute("/", "/", &.{});
    try expectRoute("/", "/x", null);
    try expectRoute("/users", "/users", &.{});
    try expectRoute("/users", "/users/", null);
    try expectRoute("/users/", "/users", null);
    try expectRoute("/users", "/user", null);
    try expectRoute("/users", "", null);
    try expectRoute("/a/b", "/a/b", &.{});
    try expectRoute("/a/b", "/a/c", null);
}

test "matchRoute: named parameters" {
    try expectRoute("/users/:id", "/users/42", &.{ "id", "42" });
    try expectRoute("/users/:id", "/users/", null);
    try expectRoute("/users/:id", "/users/42/edit", null);
    try expectRoute("/users/:user_id/posts/:id", "/users/7/posts/a%20b", &.{ "user_id", "7", "id", "a%20b" });
    try expectRoute("/files/:name.:ext", "/files/archive.tar.gz", &.{ "name", "archive.tar", "ext", "gz" });
    try expectRoute("/files/:name.json", "/files/a.b.json", &.{ "name", "a.b" });
    try expectRoute("/files/:name.json", "/files/.json", null);
    try expectRoute("/v:version/x", "/v2/x", &.{ "version", "2" });
}

test "matchRoute: splats take the rest of the path" {
    try expectRoute("/files/*", "/files/a/b.txt", &.{ "splat", "a/b.txt" });
    try expectRoute("/files/*path", "/files/a/b.txt", &.{ "path", "a/b.txt" });
    try expectRoute("/files/*path", "/files/", &.{ "path", "" });
    try expectRoute("/files/*path", "/files", null);
    try expectRoute("/:kind/*rest", "/docs/a/b", &.{ "kind", "docs", "rest", "a/b" });
    try expectRoute("/*", "/", &.{ "splat", "" });
}

test "validateRoute: rejects malformed patterns" {
    for ([_][]const u8{ "", "users", "/users/:", "/:a:b", "/*/x", "/a*", "/x/*a/b", "/*a-b", "/a?b", "/a#b" }) |pattern| {
        try testing.expectError(error.InvalidRoute, validateRoute(pattern));
    }
    for ([_][]const u8{ "/", "/a/:b", "/:a.:b", "/:a-:b", "/x/*", "/x/*rest" }) |pattern| try validateRoute(pattern);
}

test "matchRoute: no leaks when appending fails" {
    var out: std.ArrayList(Capture) = .empty;
    defer out.deinit(testing.allocator);
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, matchRoute(failing.allocator(), "/:a/:b", "/1/2", &out));
    try testing.expectEqual(@as(usize, 0), out.items.len);
}

test "pathUnder: prefixes match on segment boundaries" {
    try testing.expect(pathUnder("/assets/app.css", "/assets"));
    try testing.expect(pathUnder("/assets", "/assets"));
    try testing.expect(pathUnder("/assets/x", "/assets/"));
    try testing.expect(pathUnder("/anything", "/"));
    try testing.expect(!pathUnder("/assetsx", "/assets"));
    try testing.expect(!pathUnder("/asset", "/assets"));
}

test "staticPath: maps request paths under the root and refuses traversal" {
    const a = testing.allocator;
    const cases = [_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "public", "/app.css", "public/app.css" },
        .{ "public/", "/css/a%20b.css", "public/css/a b.css" },
        .{ "public", "/", "public/index.html" },
        .{ "public", "/docs/", "public/docs/index.html" },
        .{ "/", "/x", "/x" },
        .{ "public", "/../secret", null },
        .{ "public", "/a/%2e%2e/%2E%2E/secret", null },
        .{ "public", "/./x", null },
        .{ "public", "/a%00b", null },
        .{ "public", "/a%5cb", null },
        .{ "public", "relative", null },
    };
    for (cases) |c| {
        const got = try staticPath(a, c[0], c[1], "index.html");
        defer if (got) |g| a.free(g);
        if (c[2]) |want| try testing.expectEqualStrings(want, got.?) else try testing.expect(got == null);
    }
}

test "mimeType: by extension, case-insensitively" {
    try testing.expectEqualStrings("text/html; charset=utf-8", mimeType("public/index.html"));
    try testing.expectEqualStrings("text/css; charset=utf-8", mimeType("a/B.CSS"));
    try testing.expectEqualStrings("image/png", mimeType("x.png"));
    try testing.expectEqualStrings("application/octet-stream", mimeType("README"));
    try testing.expectEqualStrings("application/octet-stream", mimeType("dir.d/file"));
    try testing.expectEqualStrings("application/octet-stream", mimeType("x.unknown"));
}

test "compileTemplate: text, escaped and raw output, and locals" {
    const a = testing.allocator;
    const src = try compileTemplate(a, "Hi <%= name %>, <%== html %>!\nit's \\ fine", &.{ "name", "html" }, null);
    defer a.free(src);
    try testing.expectEqualStrings("name = __fola_locals[:name]; html = __fola_locals[:html]; __fola_out = []; " ++
        "__fola_out << 'Hi '; __fola_out << Fola::Web.escape_html(( name )); __fola_out << ', '; __fola_out << (( html )).to_s; " ++
        "__fola_out << '!\nit\\'s \\\\ fine'; __fola_out.join\n", src);
}

test "compileTemplate: a code tag alone on its line takes the line" {
    const a = testing.allocator;
    const template = "<ul>\n  <% items.each do |i| %>\n  <li><%= i %></li>\n  <% end %>\n</ul>\n";
    const src = try compileTemplate(a, template, &.{}, null);
    defer a.free(src);
    try testing.expectEqualStrings("__fola_out = []; __fola_out << '<ul>\n';  items.each do |i| ; \n" ++
        "__fola_out << '  <li>'; __fola_out << Fola::Web.escape_html(( i )); __fola_out << '</li>\n';  end ; \n" ++
        "__fola_out << '</ul>\n'; __fola_out.join\n", src);
    // Template line N is source line N.
    try testing.expectEqual(std.mem.count(u8, template, "\n") + 1, std.mem.count(u8, src, "\n"));
}

test "compileTemplate: trim markers, comments, and literal delimiters" {
    const a = testing.allocator;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "a <% x = 1 -%>\nb", "__fola_out = []; __fola_out << 'a ';  x = 1 ; \n__fola_out << 'b'; __fola_out.join\n" },
        .{ "a  <%- x %>b", "__fola_out = []; __fola_out << 'a';  x ; __fola_out << 'b'; __fola_out.join\n" },
        .{ "<%# a\nnote %>x", "__fola_out = []; \n__fola_out << 'x'; __fola_out.join\n" },
        .{ "  <%# note %>\nx", "__fola_out = []; \n__fola_out << 'x'; __fola_out.join\n" },
        .{ "<%% raw %%> <%= 1 %>", "__fola_out = []; __fola_out << '<% raw %> '; __fola_out << Fola::Web.escape_html(( 1 )); __fola_out.join\n" },
        .{ "x <% y %> z\n", "__fola_out = []; __fola_out << 'x ';  y ; __fola_out << ' z\n'; __fola_out.join\n" },
        .{ "<% y %>", "__fola_out = [];  y ; __fola_out.join\n" },
        .{ "a\r\n<% y %>\r\nb", "__fola_out = []; __fola_out << 'a\r\n';  y ; \n__fola_out << 'b'; __fola_out.join\n" },
        .{ "", "__fola_out = []; __fola_out.join\n" },
    };
    for (cases) |c| {
        const src = try compileTemplate(a, c[0], &.{}, null);
        defer a.free(src);
        try testing.expectEqualStrings(c[1], src);
    }
}

test "compileTemplate: unterminated tags and bad local names" {
    const a = testing.allocator;
    var diagnostic: TemplateDiagnostic = .{};
    try testing.expectError(error.UnterminatedTag, compileTemplate(a, "ok\nfine\n<%= oops", &.{}, &diagnostic));
    try testing.expectEqual(3, diagnostic.line);
    try testing.expectError(error.InvalidLocal, compileTemplate(a, "", &.{"Name"}, null));
    try testing.expectError(error.InvalidLocal, compileTemplate(a, "", &.{"end"}, null));
    try testing.expectError(error.InvalidLocal, compileTemplate(a, "", &.{"a-b"}, null));
    try testing.expect(isLocalName("_user2"));
}

test "escapeHtml" {
    const a = testing.allocator;
    const got = try escapeHtml(a, "<a href=\"x\">Tom & 'Jerry'</a>");
    defer a.free(got);
    try testing.expectEqualStrings("&lt;a href=&quot;x&quot;&gt;Tom &amp; &#39;Jerry&#39;&lt;/a&gt;", got);
}

test "acceptKey and validWebSocketKey follow RFC 6455" {
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &acceptKey("dGhlIHNhbXBsZSBub25jZQ=="));
    try testing.expect(validWebSocketKey("dGhlIHNhbXBsZSBub25jZQ=="));
    try testing.expect(validWebSocketKey(" dGhlIHNhbXBsZSBub25jZQ== "));
    try testing.expect(!validWebSocketKey("dGhlIHNhbXBsZSBub25jZQ"));
    try testing.expect(!validWebSocketKey("dGhlIHNhbXBsZSBub25jZQ=!"));
    try testing.expect(!validWebSocketKey("aGVsbG8="));
    try testing.expect(headerListHas("keep-alive, Upgrade", "upgrade"));
    try testing.expect(!headerListHas("keep-alive", "upgrade"));
}

fn expectFrame(bytes: []const u8, fin: bool, opcode: Opcode, payload: []const u8, limits: FrameLimits) !void {
    const parsed = try parseFrame(testing.allocator, bytes, limits);
    try testing.expect(parsed == .complete);
    defer testing.allocator.free(parsed.complete.frame.payload);
    try testing.expectEqual(bytes.len, parsed.complete.consumed);
    try testing.expectEqual(fin, parsed.complete.frame.fin);
    try testing.expectEqual(opcode, parsed.complete.frame.opcode);
    try testing.expectEqualStrings(payload, parsed.complete.frame.payload);
}

test "parseFrame: the RFC 6455 examples" {
    try expectFrame(&.{ 0x81, 0x05, 'H', 'e', 'l', 'l', 'o' }, true, .text, "Hello", .{});
    try expectFrame(&.{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 }, true, .text, "Hello", .{ .require_mask = true });
    try expectFrame(&.{ 0x01, 0x03, 'H', 'e', 'l' }, false, .text, "Hel", .{});
    try expectFrame(&.{ 0x80, 0x02, 'l', 'o' }, true, .continuation, "lo", .{});
    try expectFrame(&.{ 0x89, 0x05, 'H', 'e', 'l', 'l', 'o' }, true, .ping, "Hello", .{});

    var big: [10 + 70000]u8 = undefined;
    @memset(&big, 'z');
    big[0..10].* = .{ 0x82, 0x7F, 0, 0, 0, 0, 0, 0x01, 0x11, 0x70 };
    try expectFrame(&big, true, .binary, big[10..], .{});
    big[0..4].* = .{ 0x82, 0x7E, 0x01, 0x00 };
    try expectFrame(big[0 .. 4 + 256], true, .binary, big[4 .. 4 + 256], .{});
}

test "parseFrame: incomplete input at every cut point" {
    const frame = [_]u8{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 };
    for (0..frame.len) |cut| try testing.expect(try parseFrame(testing.allocator, frame[0..cut], .{}) == .incomplete);
}

test "parseFrame: protocol violations" {
    const a = testing.allocator;
    try testing.expectError(error.ReservedBits, parseFrame(a, &.{ 0xC1, 0x00 }, .{}));
    try testing.expectError(error.UnknownOpcode, parseFrame(a, &.{ 0x83, 0x00 }, .{}));
    try testing.expectError(error.FragmentedControlFrame, parseFrame(a, &.{ 0x09, 0x00 }, .{}));
    try testing.expectError(error.ControlFrameTooLong, parseFrame(a, &.{ 0x89, 0x7E, 0x00, 0x80 }, .{}));
    try testing.expectError(error.NonMinimalLength, parseFrame(a, &.{ 0x82, 0x7E, 0x00, 0x05 }, .{}));
    try testing.expectError(error.NonMinimalLength, parseFrame(a, &.{ 0x82, 0x7F, 0, 0, 0, 0, 0, 0, 0x01, 0x00 }, .{}));
    try testing.expectError(error.FrameTooLarge, parseFrame(a, &.{ 0x82, 0x7F, 0x80, 0, 0, 0, 0, 0, 0, 0 }, .{}));
    try testing.expectError(error.FrameTooLarge, parseFrame(a, &.{ 0x82, 0x7E, 0x01, 0x00 }, .{ .max_payload = 255 }));
    try testing.expectError(error.UnmaskedFrame, parseFrame(a, &.{ 0x81, 0x00 }, .{ .require_mask = true }));
    try testing.expectError(error.MaskedFrame, parseFrame(a, &.{ 0x81, 0x80, 1, 2, 3, 4 }, .{ .require_mask = false }));
}

test "writeFrame: lengths and masking round-trip through parseFrame" {
    const a = testing.allocator;
    for ([_]usize{ 0, 5, 125, 126, 65535, 65536 }) |len| {
        const payload = try a.alloc(u8, len);
        defer a.free(payload);
        for (payload, 0..) |*b, i| b.* = @truncate(i);
        for ([_]?[4]u8{ null, .{ 9, 8, 7, 6 } }) |mask| {
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            try writeFrame(&out.writer, true, .binary, payload, mask);
            const length_len: usize = if (len < 126) 2 else if (len <= 0xFFFF) 4 else 10;
            const header_len = length_len + @as(usize, if (mask != null) 4 else 0);
            try testing.expectEqual(header_len + len, out.written().len);
            try expectFrame(out.written(), true, .binary, payload, .{ .require_mask = mask != null });
        }
    }
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try writeFrame(&out.writer, true, .text, "Hello", .{ 0x37, 0xfa, 0x21, 0x3d });
    try testing.expectEqualSlices(u8, &.{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 }, out.written());
}

fn feedFrame(assembler: *Assembler, fin: bool, opcode: Opcode, payload: []const u8) !?Message {
    return assembler.feed(testing.allocator, .{ .fin = fin, .opcode = opcode, .masked = false, .payload = @constCast(payload) });
}

test "Assembler: joins fragments, passes control frames through, and checks messages" {
    const a = testing.allocator;
    var assembler: Assembler = .{};
    defer assembler.deinit(a);
    try testing.expect(try feedFrame(&assembler, false, .text, "Hel") == null);
    const ping = (try feedFrame(&assembler, true, .ping, "p")).?;
    defer a.free(ping.data);
    try testing.expectEqual(MessageKind.ping, ping.kind);
    try testing.expectError(error.ExpectedContinuation, feedFrame(&assembler, true, .binary, "x"));
    try testing.expect(try feedFrame(&assembler, false, .continuation, "l") == null);
    const text = (try feedFrame(&assembler, true, .continuation, "o")).?;
    defer a.free(text.data);
    try testing.expectEqual(MessageKind.text, text.kind);
    try testing.expectEqualStrings("Hello", text.data);

    try testing.expectError(error.UnexpectedContinuation, feedFrame(&assembler, true, .continuation, "x"));
    try testing.expectError(error.InvalidUtf8, feedFrame(&assembler, true, .text, "\xff"));
    const bin = (try feedFrame(&assembler, true, .binary, "\xff")).?;
    defer a.free(bin.data);
    try testing.expectEqual(MessageKind.binary, bin.kind);

    const close = (try feedFrame(&assembler, true, .close, "\x03\xe8bye")).?;
    defer a.free(close.data);
    try testing.expectEqual(1000, close.code);
    try testing.expectEqualStrings("bye", close.data);
    try testing.expectEqual(1005, (try feedFrame(&assembler, true, .close, "")).?.code);
    try testing.expectError(error.InvalidClosePayload, feedFrame(&assembler, true, .close, "\x03"));
    try testing.expectError(error.InvalidClosePayload, feedFrame(&assembler, true, .close, "\x03\xed"));
    try testing.expectError(error.InvalidUtf8, feedFrame(&assembler, true, .close, "\x03\xe8\xff"));

    var small: Assembler = .{ .max_message = 4 };
    defer small.deinit(a);
    try testing.expect(try feedFrame(&small, false, .binary, "abc") == null);
    try testing.expectError(error.MessageTooLarge, feedFrame(&small, true, .continuation, "de"));
    try testing.expectEqual(1009, closeCodeFor(error.MessageTooLarge));
    try testing.expectEqual(1007, closeCodeFor(error.InvalidUtf8));
    try testing.expectEqual(1002, closeCodeFor(error.ReservedBits));
}
