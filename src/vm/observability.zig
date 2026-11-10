//! The value-independent parts of `require 'fola/logger'`: log levels,
//! Prometheus text formatting, OpenTelemetry identifiers, and size-based
//! log rotation. The interpreter glue for `Fola::Logger`, `Fola::Telemetry`,
//! `Fola::Metrics`, and `Fola::Health` lives in `eval.zig`.

const std = @import("std");
const file = @import("file.zig");

//------------------------------------------------------------------------------
// Log levels
//------------------------------------------------------------------------------

/// A log severity, lowest first (`Fola::Logger` levels).
pub const Level = enum(u3) {
    debug,
    info,
    warn,
    @"error",
    fatal,

    /// `"DEBUG"`, `"INFO"`, ...: the `level` field of a log entry.
    pub fn label(level: Level) []const u8 {
        return switch (level) {
            .debug => "DEBUG",
            .info => "INFO",
            .warn => "WARN",
            .@"error" => "ERROR",
            .fatal => "FATAL",
        };
    }

    /// A level from its name in any case (`"warn"`, `:WARN`), with
    /// `"warning"` accepted for `warn`.
    pub fn parse(name: []const u8) ?Level {
        var buf: [8]u8 = undefined;
        if (name.len > buf.len) return null;
        const lower = std.ascii.lowerString(&buf, name);
        if (std.mem.eql(u8, lower, "warning")) return .warn;
        return std.meta.stringToEnum(Level, lower);
    }

    /// A level from Ruby `Logger`'s numbering: 0 is `debug`, 4 is `fatal`.
    pub fn fromInt(n: i64) ?Level {
        if (n < 0 or n > @intFromEnum(Level.fatal)) return null;
        return @enumFromInt(n);
    }
};

//------------------------------------------------------------------------------
// Log rotation
//------------------------------------------------------------------------------

/// Whether a log file of `current` bytes needs rotating before `incoming`
/// more are written to it. An empty file is never rotated, so an entry
/// larger than `max_size` still gets written.
pub fn needsRotation(current: u64, incoming: usize, max_size: u64) bool {
    return current > 0 and current + incoming > max_size;
}

/// Rotate `path`: drop `path.<keep>`, shift `path.<n>` to `path.<n+1>`, and
/// move `path` to `path.1`. With `keep` 0 the file is just removed.
pub fn rotate(io: std.Io, allocator: std.mem.Allocator, path: []const u8, keep: usize) !void {
    if (keep == 0) {
        file.delete(io, path) catch |err| if (err != error.FileNotFound) return err;
        return;
    }
    const oldest = try std.fmt.allocPrint(allocator, "{s}.{d}", .{ path, keep });
    defer allocator.free(oldest);
    file.delete(io, oldest) catch |err| if (err != error.FileNotFound) return err;
    var n = keep;
    while (n > 1) : (n -= 1) {
        const from = try std.fmt.allocPrint(allocator, "{s}.{d}", .{ path, n - 1 });
        defer allocator.free(from);
        const to = try std.fmt.allocPrint(allocator, "{s}.{d}", .{ path, n });
        defer allocator.free(to);
        file.rename(io, from, to) catch |err| if (err != error.FileNotFound) return err;
    }
    const first = try std.fmt.allocPrint(allocator, "{s}.1", .{path});
    defer allocator.free(first);
    file.rename(io, path, first) catch |err| if (err != error.FileNotFound) return err;
}

//------------------------------------------------------------------------------
// Prometheus text exposition (format 0.0.4)
//------------------------------------------------------------------------------

/// Whether `name` is a valid metric name: `[a-zA-Z_:][a-zA-Z0-9_:]*`.
pub fn validMetricName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != ':') return false;
    return true;
}

/// Whether `name` is a valid label name: `[a-zA-Z_][a-zA-Z0-9_]*`, not
/// starting with the reserved `__`.
pub fn validLabelName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0]) or std.mem.startsWith(u8, name, "__")) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

/// Append `text` as a label value: `\`, `"`, and newlines escaped.
pub fn appendLabelValue(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    for (text) |c| switch (c) {
        '\\' => try out.appendSlice(allocator, "\\\\"),
        '"' => try out.appendSlice(allocator, "\\\""),
        '\n' => try out.appendSlice(allocator, "\\n"),
        else => try out.append(allocator, c),
    };
}

/// Append `text` as `# HELP` text: `\` and newlines escaped.
pub fn appendHelp(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    for (text) |c| switch (c) {
        '\\' => try out.appendSlice(allocator, "\\\\"),
        '\n' => try out.appendSlice(allocator, "\\n"),
        else => try out.append(allocator, c),
    };
}

/// Append a sample value: integral values without a fraction, and
/// `+Inf`, `-Inf`, `NaN` as Prometheus spells them.
pub fn appendNumber(out: *std.ArrayList(u8), allocator: std.mem.Allocator, x: f64) !void {
    if (std.math.isNan(x)) return out.appendSlice(allocator, "NaN");
    if (std.math.isInf(x)) return out.appendSlice(allocator, if (x > 0) "+Inf" else "-Inf");
    if (x == @trunc(x) and @abs(x) < 1e15) {
        return out.print(allocator, "{d}", .{@as(i64, @intFromFloat(x))});
    }
    return out.print(allocator, "{d}", .{x});
}

/// The bucket bounds a histogram gets without `buckets:`, the Prometheus
/// client defaults (in seconds).
pub const default_buckets = [_]f64{ 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10 };

//------------------------------------------------------------------------------
// OpenTelemetry identifiers
//------------------------------------------------------------------------------

/// `bytes` as lowercase hex.
pub fn hexId(allocator: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const out = try allocator.alloc(u8, bytes.len * 2);
    const digits = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0xf];
    }
    return out;
}

/// Whether `id` is `len` lowercase hex digits and not all zeros, as a
/// W3C trace (32) or span (16) id must be.
pub fn validId(id: []const u8, len: usize) bool {
    if (id.len != len) return false;
    var nonzero = false;
    for (id) |c| {
        if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
        if (c != '0') nonzero = true;
    }
    return nonzero;
}

/// The parts of a W3C `traceparent` header.
pub const TraceParent = struct { trace_id: []const u8, span_id: []const u8, sampled: bool };

/// Parse a W3C `traceparent` header: `00-<trace id>-<span id>-<flags>`.
pub fn parseTraceParent(header: []const u8) ?TraceParent {
    const text = std.mem.trim(u8, header, " \t");
    if (text.len != 55 or text[2] != '-' or text[35] != '-' or text[52] != '-') return null;
    const version = text[0..2];
    if (!validHex(version) or std.mem.eql(u8, version, "ff")) return null;
    const trace_id = text[3..35];
    const span_id = text[36..52];
    const flags = text[53..55];
    if (!validId(trace_id, 32) or !validId(span_id, 16) or !validHex(flags)) return null;
    const flag_bits = std.fmt.parseInt(u8, flags, 16) catch return null;
    return .{ .trace_id = trace_id, .span_id = span_id, .sampled = flag_bits & 1 == 1 };
}

fn validHex(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// The OTLP `SpanKind` number for a span kind name.
pub fn spanKind(name: []const u8) ?u8 {
    const kinds = [_][]const u8{ "internal", "server", "client", "producer", "consumer" };
    for (kinds, 1..) |k, i| if (std.mem.eql(u8, name, k)) return @intCast(i);
    return null;
}

/// The OTLP `StatusCode` number for a status name.
pub fn statusCode(name: []const u8) ?u8 {
    if (std.mem.eql(u8, name, "unset")) return 0;
    if (std.mem.eql(u8, name, "ok")) return 1;
    if (std.mem.eql(u8, name, "error")) return 2;
    return null;
}

/// `endpoint` with the OTLP/HTTP traces path, unless it already ends in it.
pub fn tracesUrl(allocator: std.mem.Allocator, endpoint: []const u8) ![]const u8 {
    const trimmed = std.mem.trimEnd(u8, endpoint, "/");
    if (std.mem.endsWith(u8, trimmed, "/v1/traces")) return allocator.dupe(u8, trimmed);
    return std.fmt.allocPrint(allocator, "{s}/v1/traces", .{trimmed});
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

test "observability: levels parse by name and number" {
    try std.testing.expectEqual(Level.warn, Level.parse("WARN").?);
    try std.testing.expectEqual(Level.warn, Level.parse("warning").?);
    try std.testing.expectEqual(Level.@"error", Level.parse("error").?);
    try std.testing.expectEqual(@as(?Level, null), Level.parse("verbose"));
    try std.testing.expectEqual(Level.fatal, Level.fromInt(4).?);
    try std.testing.expectEqual(@as(?Level, null), Level.fromInt(5));
    try std.testing.expectEqualStrings("ERROR", Level.@"error".label());
}

test "observability: rotation thresholds" {
    try std.testing.expect(!needsRotation(0, 500, 100));
    try std.testing.expect(!needsRotation(50, 50, 100));
    try std.testing.expect(needsRotation(51, 50, 100));
}

test "observability: Prometheus names, escaping, and numbers" {
    try std.testing.expect(validMetricName("http_requests_total"));
    try std.testing.expect(validMetricName("ns:metric"));
    try std.testing.expect(!validMetricName("1bad"));
    try std.testing.expect(!validMetricName("has-dash"));
    try std.testing.expect(validLabelName("method"));
    try std.testing.expect(!validLabelName("__reserved"));
    try std.testing.expect(!validLabelName("a:b"));
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try appendLabelValue(&out, a, "a\"b\\c\nd");
    try std.testing.expectEqualStrings("a\\\"b\\\\c\\nd", out.items);
    out.clearRetainingCapacity();
    try appendNumber(&out, a, 3);
    try out.append(a, ' ');
    try appendNumber(&out, a, 0.25);
    try out.append(a, ' ');
    try appendNumber(&out, a, std.math.inf(f64));
    try std.testing.expectEqualStrings("3 0.25 +Inf", out.items);
}

test "observability: W3C traceparent headers" {
    const parsed = parseTraceParent("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01").?;
    try std.testing.expectEqualStrings("4bf92f3577b34da6a3ce929d0e0e4736", parsed.trace_id);
    try std.testing.expectEqualStrings("00f067aa0ba902b7", parsed.span_id);
    try std.testing.expect(parsed.sampled);
    try std.testing.expect(parseTraceParent("00-00000000000000000000000000000000-00f067aa0ba902b7-01") == null);
    try std.testing.expect(parseTraceParent("ff-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01") == null);
    try std.testing.expect(parseTraceParent("00-4BF92F3577B34DA6A3CE929D0E0E4736-00f067aa0ba902b7-01") == null);
    try std.testing.expect(parseTraceParent("garbage") == null);
}

test "observability: OTLP helpers" {
    const a = std.testing.allocator;
    const id = try hexId(a, &.{ 0x00, 0xab, 0xff });
    defer a.free(id);
    try std.testing.expectEqualStrings("00abff", id);
    try std.testing.expectEqual(@as(?u8, 2), spanKind("server"));
    try std.testing.expectEqual(@as(?u8, 2), statusCode("error"));
    const url = try tracesUrl(a, "http://localhost:4318/");
    defer a.free(url);
    try std.testing.expectEqualStrings("http://localhost:4318/v1/traces", url);
    const kept = try tracesUrl(a, "http://collector/v1/traces");
    defer a.free(kept);
    try std.testing.expectEqualStrings("http://collector/v1/traces", kept);
}
