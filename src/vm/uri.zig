//! URI parsing, formatting, reference resolution, and percent-encoding
//! backing the `URI` builtin module and its `URI::Generic`/`URI::HTTP`/
//! `URI::HTTPS` classes.
//!
//! Everything here is pure (no I/O) and unit-tested directly from this
//! file; `eval.zig` converts between `Uri` and the ivars of a URI object.
//! Components follow Ruby's RFC 3986 parser: the scheme is downcased, the
//! port falls back to the scheme's default, an absent path is `""`, and a
//! URI whose scheme isn't followed by `/` (`mailto:a@b`) keeps everything
//! after the colon as its `opaque` part.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// A parsed URI reference (RFC 3986). Components are null when absent, and
/// are kept percent-encoded as written.
pub const Uri = struct {
    scheme: ?[]const u8 = null,
    userinfo: ?[]const u8 = null,
    /// The host as written, so an IPv6 literal keeps its brackets.
    host: ?[]const u8 = null,
    port: ?u16 = null,
    /// `null` only for an opaque URI.
    path: ?[]const u8 = "",
    query: ?[]const u8 = null,
    fragment: ?[]const u8 = null,
    @"opaque": ?[]const u8 = null,

    /// `host` without the brackets of an IPv6 literal (`URI#hostname`).
    pub fn hostname(u: Uri) ?[]const u8 {
        const h = u.host orelse return null;
        if (h.len >= 2 and h[0] == '[' and h[h.len - 1] == ']') return h[1 .. h.len - 1];
        return h;
    }

    /// `URI#absolute?`: whether the URI has a scheme.
    pub fn isAbsolute(u: Uri) bool {
        return u.scheme != null;
    }
};

/// Which builtin class a parsed URI becomes.
pub const Kind = enum {
    generic,
    http,
    https,

    /// The Fola class name for this kind (`URI::HTTP`, ...).
    pub fn className(k: Kind) []const u8 {
        return switch (k) {
            .generic => "URI::Generic",
            .http => "URI::HTTP",
            .https => "URI::HTTPS",
        };
    }

    /// `URI::HTTP#default_port` and friends; `null` for `URI::Generic`.
    pub fn defaultPort(k: Kind) ?u16 {
        return switch (k) {
            .generic => null,
            .http => 80,
            .https => 443,
        };
    }

    /// The kind whose class is named `name`, or null.
    pub fn fromClassName(name: []const u8) ?Kind {
        inline for (@typeInfo(Kind).@"enum".fields) |field| {
            const k: Kind = @enumFromInt(field.value);
            if (std.mem.eql(u8, name, k.className())) return k;
        }
        return null;
    }
};

/// The class for a URI with `scheme` (case-insensitive); unknown schemes
/// are `URI::Generic`.
pub fn kindOf(scheme: ?[]const u8) Kind {
    const s = scheme orelse return .generic;
    if (std.ascii.eqlIgnoreCase(s, "http")) return .http;
    if (std.ascii.eqlIgnoreCase(s, "https")) return .https;
    return .generic;
}

/// The well-known port of `scheme`, as Ruby's scheme classes define it.
pub fn defaultPort(scheme: ?[]const u8) ?u16 {
    const s = scheme orelse return null;
    const table = [_]struct { []const u8, u16 }{
        .{ "http", 80 }, .{ "https", 443 }, .{ "ws", 80 },     .{ "wss", 443 },
        .{ "ftp", 21 },  .{ "ldap", 389 },  .{ "ldaps", 636 },
    };
    for (table) |entry| if (std.ascii.eqlIgnoreCase(s, entry[0])) return entry[1];
    return null;
}

//------------------------------------------------------------------------------
// Parsing
//------------------------------------------------------------------------------

/// `InvalidUri` is `URI::InvalidURIError`.
pub const ParseError = error{ InvalidUri, OutOfMemory };

/// Parse `text` as an absolute URI or a relative reference. The result's
/// strings are slices of `text` except the downcased scheme, which is
/// allocated.
pub fn parse(allocator: Allocator, text: []const u8) ParseError!Uri {
    try validate(text);
    var result: Uri = .{};
    var rest = text;

    if (std.mem.indexOfScalar(u8, rest, '#')) |i| {
        result.fragment = rest[i + 1 ..];
        rest = rest[0..i];
    }

    // `scheme:` — only when the colon comes before any `/`, `?`, or `#`.
    if (std.mem.indexOfAny(u8, rest, ":/?")) |i| if (rest[i] == ':') {
        const scheme = rest[0..i];
        if (!isScheme(scheme)) return error.InvalidUri;
        result.scheme = try std.ascii.allocLowerString(allocator, scheme);
        rest = rest[i + 1 ..];
        if (!std.mem.startsWith(u8, rest, "/")) {
            // An opaque URI (`mailto:a@b?subject=hi`) keeps its query.
            result.@"opaque" = rest;
            result.path = null;
            return result;
        }
    };

    if (std.mem.indexOfScalar(u8, rest, '?')) |i| {
        result.query = rest[i + 1 ..];
        rest = rest[0..i];
    }

    if (std.mem.startsWith(u8, rest, "//")) {
        rest = rest[2..];
        const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        try parseAuthority(&result, rest[0..end]);
        rest = rest[end..];
    }
    result.path = rest;
    if (result.port == null) result.port = defaultPort(result.scheme);
    return result;
}

fn parseAuthority(result: *Uri, authority: []const u8) ParseError!void {
    var host_port = authority;
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |i| {
        result.userinfo = authority[0..i];
        host_port = authority[i + 1 ..];
    }
    var port_text: ?[]const u8 = null;
    if (std.mem.startsWith(u8, host_port, "[")) {
        const close = std.mem.indexOfScalar(u8, host_port, ']') orelse return error.InvalidUri;
        result.host = host_port[0 .. close + 1];
        const after = host_port[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return error.InvalidUri;
            port_text = after[1..];
        }
    } else if (std.mem.lastIndexOfScalar(u8, host_port, ':')) |i| {
        result.host = host_port[0..i];
        port_text = host_port[i + 1 ..];
    } else {
        result.host = host_port;
    }
    if (std.mem.indexOfAny(u8, result.host.?, "[]") != null and result.host.?[0] != '[') return error.InvalidUri;
    if (port_text) |p| if (p.len > 0) {
        for (p) |c| if (!std.ascii.isDigit(c)) return error.InvalidUri;
        result.port = std.fmt.parseInt(u16, p, 10) catch return error.InvalidUri;
    };
}

fn isScheme(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return false;
    }
    return true;
}

/// Reject characters RFC 3986 never allows unescaped (spaces, `<`, `"`,
/// non-ASCII, ...) and malformed `%` escapes.
fn validate(text: []const u8) ParseError!void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '%') {
            if (i + 2 >= text.len or !std.ascii.isHex(text[i + 1]) or !std.ascii.isHex(text[i + 2])) return error.InvalidUri;
            i += 2;
            continue;
        }
        if (!isUnreserved(c) and !isReserved(c)) return error.InvalidUri;
    }
}

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}

fn isReserved(c: u8) bool {
    return std.mem.indexOfScalar(u8, ":/?#[]@!$&'()*+,;=", c) != null;
}

//------------------------------------------------------------------------------
// Formatting
//------------------------------------------------------------------------------

/// `URI#to_s`: the port is omitted when it equals `default_port`.
pub fn format(u: Uri, default_port: ?u16, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (u.scheme) |s| try writer.print("{s}:", .{s});
    if (u.@"opaque") |o| {
        try writer.writeAll(o);
    } else {
        if (u.host != null) try writer.writeAll("//");
        if (u.userinfo) |info| try writer.print("{s}@", .{info});
        if (u.host) |h| try writer.writeAll(h);
        if (u.port) |p| if (p != default_port) try writer.print(":{d}", .{p});
        if (u.path) |p| try writer.writeAll(p);
        if (u.query) |q| try writer.print("?{s}", .{q});
    }
    if (u.fragment) |f| try writer.print("#{s}", .{f});
}

/// `URI#to_s`: `format` into a new caller-owned string.
pub fn toString(allocator: Allocator, u: Uri, default_port: ?u16) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    format(u, default_port, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// `URI::HTTP#request_uri`: the path (at least `/`) plus any query.
pub fn requestUri(allocator: Allocator, u: Uri) error{OutOfMemory}![]const u8 {
    const path = if (u.path) |p| (if (p.len == 0) "/" else p) else "/";
    if (u.query) |q| return std.fmt.allocPrint(allocator, "{s}?{s}", .{ path, q });
    return allocator.dupe(u8, path);
}

//------------------------------------------------------------------------------
// Reference resolution (RFC 3986 section 5.2)
//------------------------------------------------------------------------------

/// `base.merge(ref)` / `URI.join(base, ref)`: resolve `ref` against the
/// absolute URI `base`.
pub fn resolve(allocator: Allocator, base: Uri, ref: Uri) error{ OutOfMemory, RelativeBase }!Uri {
    if (base.scheme == null) return error.RelativeBase;
    var target: Uri = .{ .fragment = ref.fragment };
    if (ref.scheme != null) {
        target.scheme = ref.scheme;
        target.userinfo = ref.userinfo;
        target.host = ref.host;
        target.port = ref.port;
        target.@"opaque" = ref.@"opaque";
        target.path = if (ref.path) |p| try removeDotSegments(allocator, p) else null;
        target.query = ref.query;
        return target;
    }
    target.scheme = base.scheme;
    if (ref.host != null) {
        target.userinfo = ref.userinfo;
        target.host = ref.host;
        target.port = ref.port orelse defaultPort(base.scheme);
        target.path = try removeDotSegments(allocator, ref.path orelse "");
        target.query = ref.query;
        return target;
    }
    target.userinfo = base.userinfo;
    target.host = base.host;
    target.port = base.port;
    const ref_path = ref.path orelse "";
    if (ref_path.len == 0) {
        target.path = base.path;
        target.query = ref.query orelse base.query;
    } else {
        target.query = ref.query;
        if (ref_path[0] == '/') {
            target.path = try removeDotSegments(allocator, ref_path);
        } else {
            const merged = try mergePaths(allocator, base, ref_path);
            defer allocator.free(merged);
            target.path = try removeDotSegments(allocator, merged);
        }
    }
    return target;
}

fn mergePaths(allocator: Allocator, base: Uri, ref_path: []const u8) error{OutOfMemory}![]const u8 {
    const base_path = base.path orelse "";
    if (base.host != null and base_path.len == 0) return std.fmt.allocPrint(allocator, "/{s}", .{ref_path});
    const dir_end = if (std.mem.lastIndexOfScalar(u8, base_path, '/')) |i| i + 1 else 0;
    return std.mem.concat(allocator, u8, &.{ base_path[0..dir_end], ref_path });
}

/// Collapse `.` and `..` segments in `path`.
pub fn removeDotSegments(allocator: Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var input = path;
    while (input.len > 0) {
        if (std.mem.startsWith(u8, input, "../")) {
            input = input[3..];
        } else if (std.mem.startsWith(u8, input, "./")) {
            input = input[2..];
        } else if (std.mem.startsWith(u8, input, "/./")) {
            input = input[2..];
        } else if (std.mem.eql(u8, input, "/.")) {
            input = "/";
        } else if (std.mem.startsWith(u8, input, "/../") or std.mem.eql(u8, input, "/..")) {
            input = if (input.len == 3) "/" else input[3..];
            const cut = std.mem.lastIndexOfScalar(u8, out.items, '/') orelse 0;
            out.shrinkRetainingCapacity(cut);
        } else if (std.mem.eql(u8, input, ".") or std.mem.eql(u8, input, "..")) {
            input = "";
        } else {
            const start: usize = if (input[0] == '/') 1 else 0;
            const end = if (std.mem.indexOfScalarPos(u8, input, start, '/')) |i| i else input.len;
            try out.appendSlice(allocator, input[0..end]);
            input = input[end..];
        }
    }
    return out.toOwnedSlice(allocator);
}

//------------------------------------------------------------------------------
// Percent-encoding
//------------------------------------------------------------------------------

/// Which characters `encode` leaves unescaped.
pub const Encoding = enum {
    /// `URI.encode_www_form_component`: `*-._` and alphanumerics are kept,
    /// a space becomes `+`.
    www_form,
    /// `URI.encode_uri_component`: as `www_form`, but a space is `%20`.
    uri_component,
    /// `URI.encode` (the old `URI.escape`): only characters that are never
    /// valid in a URI are escaped, so a whole URI can be passed.
    uri,
};

fn keeps(encoding: Encoding, c: u8) bool {
    return switch (encoding) {
        .www_form, .uri_component => std.ascii.isAlphanumeric(c) or c == '*' or c == '-' or c == '.' or c == '_',
        .uri => std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.!~*'();/?:@&=+$,[]", c) != null,
    };
}

/// Percent-encode `text` under `encoding` (uppercase hex), into a new
/// caller-owned string.
pub fn encode(allocator: Allocator, text: []const u8, encoding: Encoding) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (text) |c| {
        if (keeps(encoding, c)) {
            try out.append(allocator, c);
        } else if (c == ' ' and encoding == .www_form) {
            try out.append(allocator, '+');
        } else {
            try out.print(allocator, "%{X:0>2}", .{c});
        }
    }
    return out.toOwnedSlice(allocator);
}

/// `InvalidEncoding` is a malformed `%` escape where `decoding` rejects one.
pub const DecodeError = error{ InvalidEncoding, OutOfMemory };

/// How `decode` treats `+` and malformed escapes.
pub const Decoding = enum {
    /// `URI.decode_www_form_component`: `+` is a space, and a malformed `%`
    /// escape is an error.
    www_form,
    /// `URI.decode_uri_component`: `+` stays, malformed escapes are errors.
    uri_component,
    /// `URI.decode` (the old `URI.unescape`): malformed escapes are kept.
    uri,
};

/// Decode `%XX` escapes in `text` under `decoding`, into a new caller-owned
/// string.
pub fn decode(allocator: Allocator, text: []const u8, decoding: Decoding) DecodeError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '%') {
            if (i + 2 < text.len and std.ascii.isHex(text[i + 1]) and std.ascii.isHex(text[i + 2])) {
                try out.append(allocator, std.fmt.parseInt(u8, text[i + 1 .. i + 3], 16) catch unreachable);
                i += 2;
                continue;
            }
            if (decoding != .uri) return error.InvalidEncoding;
            try out.append(allocator, c);
        } else if (c == '+' and decoding == .www_form) {
            try out.append(allocator, ' ');
        } else {
            try out.append(allocator, c);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// One form pair; a null value has no `=`.
pub const Pair = struct { key: []const u8, value: ?[]const u8 };

/// `URI.encode_www_form`: `k=v` pairs joined by `&`; a `null` value is just
/// the key.
pub fn encodeWwwForm(allocator: Allocator, pairs: []const Pair) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (pairs, 0..) |pair, i| {
        if (i > 0) try out.append(allocator, '&');
        const key = try encode(allocator, pair.key, .www_form);
        defer allocator.free(key);
        try out.appendSlice(allocator, key);
        if (pair.value) |v| {
            const encoded = try encode(allocator, v, .www_form);
            defer allocator.free(encoded);
            try out.append(allocator, '=');
            try out.appendSlice(allocator, encoded);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// `URI.decode_www_form`: split on `&`, then on the first `=` of each
/// field (a field without one has the value `""`).
pub fn decodeWwwForm(allocator: Allocator, text: []const u8) DecodeError![]Pair {
    var pairs: std.ArrayList(Pair) = .empty;
    errdefer pairs.deinit(allocator);
    if (text.len == 0) return pairs.toOwnedSlice(allocator);
    var fields = std.mem.splitScalar(u8, text, '&');
    while (fields.next()) |field| {
        if (field.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, field, '=');
        const key = try decode(allocator, field[0 .. eq orelse field.len], .www_form);
        const val = if (eq) |i| try decode(allocator, field[i + 1 ..], .www_form) else "";
        try pairs.append(allocator, .{ .key = key, .value = val });
    }
    return pairs.toOwnedSlice(allocator);
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "parse: acceptance URI splits into its components" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const u = try parse(arena.allocator(), "https://example.com/path?q=1");
    try testing.expectEqualStrings("https", u.scheme.?);
    try testing.expectEqualStrings("example.com", u.host.?);
    try testing.expectEqual(@as(?u16, 443), u.port);
    try testing.expectEqualStrings("/path", u.path.?);
    try testing.expectEqualStrings("q=1", u.query.?);
    try testing.expectEqual(@as(?[]const u8, null), u.fragment);
    try testing.expectEqual(Kind.https, kindOf(u.scheme));
}

test "parse: userinfo, explicit port, fragment, IPv6, and case" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const u = try parse(a, "HTTP://user:pw@Example.com:8080/a/b?x=1&y=2#top");
    try testing.expectEqualStrings("http", u.scheme.?);
    try testing.expectEqualStrings("user:pw", u.userinfo.?);
    try testing.expectEqualStrings("Example.com", u.host.?);
    try testing.expectEqual(@as(?u16, 8080), u.port);
    try testing.expectEqualStrings("top", u.fragment.?);

    const v6 = try parse(a, "http://[::1]:3000/");
    try testing.expectEqualStrings("[::1]", v6.host.?);
    try testing.expectEqualStrings("::1", v6.hostname().?);
    try testing.expectEqual(@as(?u16, 3000), v6.port);

    const bare = try parse(a, "http://example.com");
    try testing.expectEqualStrings("", bare.path.?);
    try testing.expectEqual(@as(?u16, 80), bare.port);
}

test "parse: opaque, relative, and invalid URIs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mail = try parse(a, "mailto:someone@example.com?subject=hi");
    try testing.expectEqualStrings("mailto", mail.scheme.?);
    try testing.expectEqualStrings("someone@example.com?subject=hi", mail.@"opaque".?);
    try testing.expectEqual(@as(?[]const u8, null), mail.path);

    const rel = try parse(a, "../x/y?z#f");
    try testing.expectEqual(@as(?[]const u8, null), rel.scheme);
    try testing.expectEqual(@as(?[]const u8, null), rel.host);
    try testing.expectEqualStrings("../x/y", rel.path.?);
    try testing.expectEqual(@as(?u16, null), rel.port);

    for ([_][]const u8{ "http://exa mple.com", "http://a.com/%zz", "http://a.com:port/", "1http://a", "http://a.com/\"", "http://a.com:99999/" }) |bad| {
        try testing.expectError(error.InvalidUri, parse(a, bad));
    }
}

test "format: round-trips and omits the default port" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "https://example.com/path?q=1",
        "http://user:pw@example.com:8080/a/b?x=1#top",
        "mailto:someone@example.com",
        "http://[::1]:3000/",
        "/relative/path?x",
        "http://example.com",
    }) |text| {
        const u = try parse(a, text);
        try testing.expectEqualStrings(text, try toString(a, u, kindOf(u.scheme).defaultPort()));
    }
    const explicit = try parse(a, "http://example.com:80/x");
    try testing.expectEqualStrings("http://example.com/x", try toString(a, explicit, 80));
    try testing.expectEqualStrings("/", try requestUri(a, try parse(a, "http://example.com")));
    try testing.expectEqualStrings("/p?q=1", try requestUri(a, try parse(a, "http://example.com/p?q=1")));
}

test "resolve: RFC 3986 section 5.4 reference resolution examples" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parse(a, "http://a/b/c/d;p?q");
    const cases = [_][2][]const u8{
        .{ "g", "http://a/b/c/g" },
        .{ "./g", "http://a/b/c/g" },
        .{ "g/", "http://a/b/c/g/" },
        .{ "/g", "http://a/g" },
        .{ "//g", "http://g" },
        .{ "?y", "http://a/b/c/d;p?y" },
        .{ "g?y", "http://a/b/c/g?y" },
        .{ "#s", "http://a/b/c/d;p?q#s" },
        .{ "", "http://a/b/c/d;p?q" },
        .{ ".", "http://a/b/c/" },
        .{ "..", "http://a/b/" },
        .{ "../g", "http://a/b/g" },
        .{ "../..", "http://a/" },
        .{ "../../../g", "http://a/g" },
        .{ "https://other.example/x", "https://other.example/x" },
    };
    for (cases) |case| {
        const target = try resolve(a, base, try parse(a, case[0]));
        try testing.expectEqualStrings(case[1], try toString(a, target, kindOf(target.scheme).defaultPort()));
    }
    try testing.expectError(error.RelativeBase, resolve(a, try parse(a, "/x"), try parse(a, "y")));
}

test "encode/decode: www-form, URI-component, and whole-URI escaping" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("a+b%26c%3Dd*-._%2F%7E", try encode(a, "a b&c=d*-._/~", .www_form));
    try testing.expectEqualStrings("a%20b", try encode(a, "a b", .uri_component));
    try testing.expectEqualStrings("http://a.com/a%20b?x=%22y%22", try encode(a, "http://a.com/a b?x=\"y\"", .uri));
    try testing.expectEqualStrings("%C3%A9", try encode(a, "\xc3\xa9", .www_form));

    try testing.expectEqualStrings("a b&c", try decode(a, "a+b%26c", .www_form));
    try testing.expectEqualStrings("a+b c", try decode(a, "a+b%20c", .uri_component));
    try testing.expectEqualStrings("100% sure", try decode(a, "100% sure", .uri));
    try testing.expectError(error.InvalidEncoding, decode(a, "100%", .www_form));
    try testing.expectError(error.InvalidEncoding, decode(a, "%g1", .uri_component));
}

test "encodeWwwForm/decodeWwwForm: pairs round-trip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pairs = [_]Pair{ .{ .key = "q", .value = "ruby zig" }, .{ .key = "lang", .value = "en&fr" }, .{ .key = "flag", .value = null } };
    const text = try encodeWwwForm(a, &pairs);
    try testing.expectEqualStrings("q=ruby+zig&lang=en%26fr&flag", text);
    const back = try decodeWwwForm(a, text);
    try testing.expectEqual(@as(usize, 3), back.len);
    try testing.expectEqualStrings("ruby zig", back[0].value.?);
    try testing.expectEqualStrings("en&fr", back[1].value.?);
    try testing.expectEqualStrings("", back[2].value.?);
    try testing.expectEqual(@as(usize, 0), (try decodeWwwForm(a, "")).len);
}
