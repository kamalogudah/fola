//! Pure String operations for the Fola runtime.
//!
//! A String value is an immutable `[]const u8` slice, so every transforming
//! method (`upcase`, `gsub`, `*`, `<<`, `[]=`, …) allocates a fresh buffer and
//! leaves the receiver untouched, mirroring the existing `Value.add` for `+`.
//! Pure view helpers (`strip`, `length`, `[]` reads) return sub-slices into
//! the original buffer or the caller's own value. The helpers here implement
//! the logic behind the String builtin methods and never touch AST nodes or
//! environments, so they are unit-tested directly from this file.

const std = @import("std");
const value = @import("value");
const array = @import("array.zig");

const Value = value.Value;
const List = value.Array;

/// Errors the String helpers return; `eval.zig` maps each to the Ruby
/// exception of the same name (`TypeMismatch` is `TypeError`).
pub const Error = error{ OutOfMemory, TypeMismatch, ArgumentError, IndexError };

/// ASCII whitespace (space, tabs, newlines, and other vertical/format
/// controls), matching Ruby's default `strip`/`split` character set.
fn isWhitespace(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', 0x0b, 0x0c, 0x00 => true,
        else => false,
    };
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// `"ab" * count`: `count` copies of `s`. A negative count is an
/// `ArgumentError` (Ruby raises); `0` yields the empty string.
pub fn repeat(allocator: std.mem.Allocator, s: []const u8, count: i64) Error![]const u8 {
    if (count < 0) return error.ArgumentError;
    const n: usize = @intCast(count);
    const total = std.math.mul(usize, s.len, n) catch return error.OutOfMemory;
    const buf = try allocator.alloc(u8, total);
    var i: usize = 0;
    while (i < n) : (i += 1) @memcpy(buf[i * s.len ..][0..s.len], s);
    return buf;
}

/// `s << other`: concatenation returning a fresh buffer (immutable strings).
pub fn concat(allocator: std.mem.Allocator, a: []const u8, b: []const u8) Error![]const u8 {
    const buf = try allocator.alloc(u8, a.len + b.len);
    @memcpy(buf[0..a.len], a);
    @memcpy(buf[a.len..], b);
    return buf;
}

/// `s.length` / `s.size`: the byte length.
pub fn length(s: []const u8) usize {
    return s.len;
}

/// `s.empty?`.
pub fn isEmpty(s: []const u8) bool {
    return s.len == 0;
}

/// `s.bytes`: the string's bytes as integer values.
pub fn bytes(allocator: std.mem.Allocator, s: []const u8) Error!*List {
    const result = try array.create(allocator);
    for (s) |c| {
        result.append(allocator, .{ .integer = c }) catch return error.OutOfMemory;
    }
    return result;
}

/// `s.bytesize`: the number of bytes in the string.
pub fn bytesize(s: []const u8) usize {
    return s.len;
}

/// `s[i]`: the single byte at Ruby-style index `i` (negative wraps from the
/// end), or null (→ `nil`) when out of bounds.
pub fn charAt(s: []const u8, index: i64) ?[]const u8 {
    const i = array.normalizeIndex(s.len, index) orelse return null;
    return s[i .. i + 1];
}

/// `s[start, count]`: a substring with Ruby's clamping rules — a negative
/// `start` counts from the end, `count` is clamped to the string, a negative
/// `count` is null (→ `nil`), and a positive `start` past the end (or equal
/// to it with a non-zero `count`) is null.
pub fn slice(s: []const u8, start: i64, count: i64) ?[]const u8 {
    if (count < 0) return null;
    const n: i64 = @intCast(s.len);
    const from = if (start < 0) start + n else start;
    if (from < 0 or from > n) return null;
    if (from == n and count > 0) return null;
    const kept: i64 = @min(count, n - from);
    const a: usize = @intCast(from);
    return s[a .. a + @as(usize, @intCast(kept))];
}

/// `s[start, count] = replacement`: a fresh buffer with the indexed region
/// replaced by `replacement`. The receiver is immutable, so the assignment
/// evaluates to the newly built string. An out-of-bounds region is an
/// `IndexError`.
pub fn sliceSet(allocator: std.mem.Allocator, s: []const u8, start: i64, count: i64, replacement: []const u8) Error![]const u8 {
    if (count < 0) return error.IndexError;
    const n: i64 = @intCast(s.len);
    const from = if (start < 0) start + n else start;
    if (from < 0 or from > n) return error.IndexError;
    if (from == n and count > 0) return error.IndexError;
    const kept: i64 = @min(count, n - from);
    const a: usize = @intCast(from);
    const k: usize = @intCast(kept);
    const buf_len = s.len - k + replacement.len;
    const buf = try allocator.alloc(u8, buf_len);
    @memcpy(buf[0..a], s[0..a]);
    @memcpy(buf[a .. a + replacement.len], replacement);
    @memcpy(buf[a + replacement.len ..], s[a + k ..]);
    return buf;
}

/// ASCII `upcase`; non-ASCII bytes are passed through unchanged.
pub fn upcase(allocator: std.mem.Allocator, s: []const u8) Error![]const u8 {
    const buf = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| buf[i] = if (c >= 'a' and c <= 'z') c - 32 else c;
    return buf;
}

/// ASCII `downcase`; non-ASCII bytes are passed through unchanged.
pub fn downcase(allocator: std.mem.Allocator, s: []const u8) Error![]const u8 {
    const buf = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| buf[i] = if (c >= 'A' and c <= 'Z') c + 32 else c;
    return buf;
}

/// `capitalize`: first ASCII letter upcased, every remaining byte downcased
/// (matching Ruby, e.g. `"hELLO"` → `"Hello"`).
pub fn capitalize(allocator: std.mem.Allocator, s: []const u8) Error![]const u8 {
    const buf = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| {
        buf[i] = if (i == 0)
            (if (c >= 'a' and c <= 'z') c - 32 else c)
        else
            (if (c >= 'A' and c <= 'Z') c + 32 else c);
    }
    return buf;
}

/// `strip`: remove leading and trailing ASCII whitespace (a sub-slice).
pub fn strip(s: []const u8) []const u8 {
    var start: usize = 0;
    var end = s.len;
    while (start < end and isWhitespace(s[start])) start += 1;
    while (end > start and isWhitespace(s[end - 1])) end -= 1;
    return s[start..end];
}

/// `lstrip`: remove leading ASCII whitespace (a sub-slice).
pub fn lstrip(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len and isWhitespace(s[start])) start += 1;
    return s[start..];
}

/// `rstrip`: remove trailing ASCII whitespace (a sub-slice).
pub fn rstrip(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0 and isWhitespace(s[end - 1])) end -= 1;
    return s[0..end];
}

/// `s.split`: split into an `Array` of string `Value`s.
///
/// * `separator == null` (no argument or explicit `nil`) splits on ASCII
///   whitespace, dropping empty fields like Ruby's default `split`.
/// * A string `separator` splits on each literal occurrence; trailing empty
///   fields are dropped with `limit == 0`, kept with `limit < 0`, and a
///   positive `limit` caps the number of fields (the remainder stays whole).
pub fn split(allocator: std.mem.Allocator, s: []const u8, separator: ?[]const u8, limit: i64) Error!*List {
    const result = try array.create(allocator);

    if (separator) |sep| {
        if (sep.len == 0) return error.ArgumentError;
        var start: usize = 0;
        var fields: i64 = 0;
        while (start < s.len and (limit <= 0 or fields < limit - 1)) {
            const found = std.mem.indexOfPos(u8, s, start, sep) orelse break;
            result.append(allocator, .{ .string = s[start..found] }) catch return error.OutOfMemory;
            fields += 1;
            start = found + sep.len;
        }
        result.append(allocator, .{ .string = s[start..] }) catch return error.OutOfMemory;
        if (limit == 0) {
            while (result.items.len > 0 and result.items[result.items.len - 1].string.len == 0) {
                _ = result.pop();
            }
        }
        return result;
    }

    // Whitespace split: skip runs of whitespace between fields. A positive
    // `limit` caps the field count; the rest of the string stays whole.
    var start: usize = 0;
    while (start < s.len) {
        while (start < s.len and isWhitespace(s[start])) start += 1;
        if (start >= s.len) break;
        if (limit > 0 and result.items.len == @as(usize, @intCast(limit - 1))) {
            result.append(allocator, .{ .string = s[start..] }) catch return error.OutOfMemory;
            break;
        }
        var end = start;
        while (end < s.len and !isWhitespace(s[end])) end += 1;
        result.append(allocator, .{ .string = s[start..end] }) catch return error.OutOfMemory;
        start = end;
    }
    return result;
}

/// `s.include?(needle)`: substring membership.
pub fn includes(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

/// `s.start_with?(prefix)`.
pub fn startsWith(s: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, s, prefix);
}

/// `s.end_with?(suffix)`.
pub fn endsWith(s: []const u8, suffix: []const u8) bool {
    return std.mem.endsWith(u8, s, suffix);
}

/// `gsub(pattern, replacement)`: a fresh buffer replacing every occurrence of
/// the literal `pattern` with `replacement`. An empty pattern inserts
/// `replacement` at every character boundary (including both ends), matching
/// Ruby.
pub fn gsub(allocator: std.mem.Allocator, s: []const u8, pattern: []const u8, replacement: []const u8) Error![]const u8 {
    if (pattern.len == 0) {
        const total = std.math.mul(usize, s.len + 1, replacement.len) catch return error.OutOfMemory;
        const buf = try allocator.alloc(u8, s.len + total);
        var o: usize = 0;
        for (s) |c| {
            @memcpy(buf[o .. o + replacement.len], replacement);
            o += replacement.len;
            buf[o] = c;
            o += 1;
        }
        @memcpy(buf[o .. o + replacement.len], replacement);
        return buf;
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, s, start, pattern)) |found| {
        out.writer.writeAll(s[start..found]) catch return error.OutOfMemory;
        out.writer.writeAll(replacement) catch return error.OutOfMemory;
        start = found + pattern.len;
    }
    out.writer.writeAll(s[start..]) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

/// `sub(pattern, replacement)`: a fresh buffer with only the first occurrence
/// of the literal `pattern` replaced. Returns `s` itself when there is no
/// match.
pub fn sub(allocator: std.mem.Allocator, s: []const u8, pattern: []const u8, replacement: []const u8) Error![]const u8 {
    if (pattern.len == 0) {
        const buf = try allocator.alloc(u8, s.len + replacement.len);
        @memcpy(buf[0..replacement.len], replacement);
        @memcpy(buf[replacement.len..], s);
        return buf;
    }
    const found = std.mem.indexOf(u8, s, pattern) orelse return s;
    const buf = try allocator.alloc(u8, s.len - pattern.len + replacement.len);
    @memcpy(buf[0..found], s[0..found]);
    @memcpy(buf[found .. found + replacement.len], replacement);
    @memcpy(buf[found + replacement.len ..], s[found + pattern.len ..]);
    return buf;
}

/// `scan(pattern)`: return every non-overlapping literal match as strings.
pub fn scan(allocator: std.mem.Allocator, s: []const u8, pattern: []const u8) Error!*List {
    const result = try array.create(allocator);
    if (pattern.len == 0) { for (s, 0..) |_, i| result.append(allocator, .{ .string = s[i .. i + 1] }) catch return error.OutOfMemory; return result; }
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, s, start, pattern)) |found| { result.append(allocator, .{ .string = s[found .. found + pattern.len] }) catch return error.OutOfMemory; start = found + pattern.len; }
    return result;
}
/// The first occurrence of the literal `pattern` in `s` (an empty pattern
/// matches at the start), or null. Regexp patterns go through `regexp.zig`.
pub fn match(s: []const u8, pattern: []const u8) ?[]const u8 { if (pattern.len == 0) return s[0..0]; const found = std.mem.indexOf(u8, s, pattern) orelse return null; return s[found .. found + pattern.len]; }
/// Whether `s` contains the literal `pattern`.
pub fn matches(s: []const u8, pattern: []const u8) bool { return match(s, pattern) != null; }
fn trContains(spec: []const u8, c: u8) bool { var i: usize = 0; while (i < spec.len) : (i += 1) { if (i + 2 < spec.len and spec[i + 1] == 45) { if (c >= spec[i] and c <= spec[i + 2]) return true; i += 2; } else if (spec[i] == c) return true; } return false; }
fn trAt(spec: []const u8, index: usize) u8 { var i: usize = 0; var n: usize = 0; var last: u8 = 0; while (i < spec.len) : (i += 1) { if (i + 2 < spec.len and spec[i + 1] == 45 and spec[i + 2] >= spec[i]) { var c = spec[i]; while (true) : (c += 1) { if (n == index) return c; last = c; n += 1; if (c == spec[i + 2]) break; } i += 2; } else { if (n == index) return spec[i]; last = spec[i]; n += 1; } } return last; }
/// `String#tr`: map each byte of `s` found in `from` to the byte at the same
/// position in `to` (repeating `to`'s last byte when it is shorter). Both
/// sets accept `a-z` style ranges. Returns a new caller-owned string.
pub fn tr(allocator: std.mem.Allocator, s: []const u8, from: []const u8, to: []const u8) Error![]const u8 { const buf = try allocator.alloc(u8, s.len); for (s, 0..) |c, i| { var pos: usize = 0; var found = false; var j: usize = 0; while (j < from.len) : (j += 1) { if (j + 2 < from.len and from[j + 1] == 45 and from[j + 2] >= from[j]) { if (c >= from[j] and c <= from[j + 2]) { pos += c - from[j]; found = true; break; } pos += @as(usize, from[j + 2]) - from[j] + 1; j += 2; } else { if (c == from[j]) { found = true; break; } pos += 1; } } buf[i] = if (found and to.len > 0) trAt(to, pos) else c; } return buf; }
/// `String#squeeze`: collapse runs of a repeated byte to one, for bytes in
/// `chars` (with ranges), or for whitespace when `chars` is null. Returns a
/// new caller-owned string.
pub fn squeeze(allocator: std.mem.Allocator, s: []const u8, chars: ?[]const u8) Error![]const u8 { var out: std.Io.Writer.Allocating = .init(allocator); var previous: ?u8 = null; for (s) |c| { const selected = if (chars) |set| trContains(set, c) else isWhitespace(c); if (selected and previous == c) continue; out.writer.writeByte(c) catch return error.OutOfMemory; previous = c; } return out.toOwnedSlice() catch return error.OutOfMemory; }

test "scan, match, and match predicate" {
    const alloc = std.testing.allocator;
    const found = try scan(alloc, "banana", "ana");
    defer { found.deinit(alloc); alloc.destroy(found); }
    try std.testing.expectEqual(@as(usize, 1), found.items.len);
    try std.testing.expectEqualStrings("ana", found.items[0].string);
    try std.testing.expectEqualStrings("ban", match("banana", "ban").?);
    try std.testing.expect(match("banana", "xyz") == null);
    try std.testing.expect(matches("banana", "nan"));
}

test "tr and squeeze transform selected characters" {
    const alloc = std.testing.allocator;
    const translated = try tr(alloc, "hello", "a-z", "A-Z");
    defer alloc.free(translated);
    try std.testing.expectEqualStrings("HELLO", translated);
    const squeezed = try squeeze(alloc, "a  b   c", " ");
    defer alloc.free(squeezed);
    try std.testing.expectEqualStrings("a b c", squeezed);
}

/// `reverse`: a fresh buffer with the bytes in reverse order.
pub fn reverse(allocator: std.mem.Allocator, s: []const u8) Error![]const u8 {
    const buf = try allocator.alloc(u8, s.len);
    var i: usize = 0;
    while (i < s.len) : (i += 1) buf[i] = s[s.len - 1 - i];
    return buf;
}

/// `s.clear`: return an empty string. Strings are immutable in the runtime,
/// so clearing produces an empty view instead of mutating the receiver.
pub fn clear(s: []const u8) []const u8 {
    return s[0..0];
}

/// `s.replace(other)`: return `other`. Strings are immutable in the runtime,
/// so replacement is represented by the returned value rather than mutating
/// the receiver in place.
pub fn replace(s: []const u8, replacement: []const u8) []const u8 {
    _ = s;
    return replacement;
}

/// `to_i(base)`: parse the leading integer. Leading whitespace and an
/// optional sign are consumed; digits accumulate in the given base (0-36, the
/// caller rejects out-of-range bases), underscores between digits are
/// ignored, and parsing stops at the first invalid character — `0` when no
/// digits are found. Base `0` auto-detects `0x`/`0b`/`0o` (and leading-`0`
/// octal) prefixes, like Ruby.
pub fn toInt(s: []const u8, base_in: ?i64) i64 {
    var i: usize = 0;
    while (i < s.len and isWhitespace(s[i])) i += 1;
    if (i >= s.len) return 0;

    var negative = false;
    if (s[i] == '+' or s[i] == '-') {
        negative = s[i] == '-';
        i += 1;
    }

    var base: u8 = @intCast(base_in orelse 10);
    if (i + 1 < s.len and s[i] == '0') {
        const auto = base_in orelse 0;
        switch (s[i + 1]) {
            'x', 'X' => if (base == 16 or auto == 0) {
                base = 16;
                i += 2;
            },
            'b', 'B' => if (base == 2 or auto == 0) {
                base = 2;
                i += 2;
            },
            'o', 'O' => if (base == 8 or auto == 0) {
                base = 8;
                i += 2;
            },
            else => if (auto == 0 and isDigit(s[i + 1])) {
                base = 8;
                i += 1;
            },
        }
    }

    var result: i64 = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '_') continue;
        const d = std.fmt.charToDigit(s[i], base) catch break;
        result = (std.math.mul(i64, result, base) catch break) + d;
    }
    return if (negative) -result else result;
}

/// `to_f`: parse the leading float. Leading whitespace, an optional sign, a
/// decimal point, and an optional exponent are consumed; underscores between
/// digits are ignored; `0.0` when no digits are found.
pub fn toFloat(s: []const u8) f64 {
    var i: usize = 0;
    while (i < s.len and isWhitespace(s[i])) i += 1;
    if (i >= s.len) return 0.0;

    var negative = false;
    if (s[i] == '+' or s[i] == '-') {
        negative = s[i] == '-';
        i += 1;
    }

    const tok_start = i;
    var has_digit = false;
    while (i < s.len and isDigit(s[i])) : (i += 1) has_digit = true;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and isDigit(s[i])) : (i += 1) has_digit = true;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        if (j < s.len and isDigit(s[j])) {
            while (j < s.len and isDigit(s[j])) j += 1;
            i = j;
        }
    }
    if (!has_digit) return 0.0;

    // Rebuild the token into a stack buffer, dropping any leading dot (which
    // the parser rejects without a leading zero).
    var buf: [128]u8 = undefined;
    var n: usize = 0;
    if (tok_start < i and s[tok_start] == '.') {
        buf[n] = '0';
        n += 1;
    }
    var k = tok_start;
    while (k < i and n < buf.len) : (k += 1) {
        if (s[k] == '_') continue;
        buf[n] = s[k];
        n += 1;
    }
    const parsed = std.fmt.parseFloat(f64, buf[0..n]) catch return 0.0;
    return if (negative) -parsed else parsed;
}

/// `inspect`: a quoted, escaped rendering (`"..."`), matching Ruby's
/// `String#inspect` for the common escapes.
pub fn inspect(allocator: std.mem.Allocator, s: []const u8) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    out.writer.writeByte('"') catch return error.OutOfMemory;
    for (s) |c| {
        switch (c) {
            '"' => out.writer.writeAll("\\\"") catch return error.OutOfMemory,
            '\\' => out.writer.writeAll("\\\\") catch return error.OutOfMemory,
            '\n' => out.writer.writeAll("\\n") catch return error.OutOfMemory,
            '\t' => out.writer.writeAll("\\t") catch return error.OutOfMemory,
            '\r' => out.writer.writeAll("\\r") catch return error.OutOfMemory,
            else => out.writer.writeByte(c) catch return error.OutOfMemory,
        }
    }
    out.writer.writeByte('"') catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

test "repeat: builds count copies, 0 yields empty, negative is an error" {
    const alloc = std.testing.allocator;
    const twice = try repeat(alloc, "ab", 2);
    defer alloc.free(twice);
    try std.testing.expectEqualStrings("abab", twice);

    const zero = try repeat(alloc, "ab", 0);
    defer alloc.free(zero);
    try std.testing.expectEqualStrings("", zero);

    try std.testing.expectError(error.ArgumentError, repeat(alloc, "ab", -1));
}

test "concat: joins two slices into a fresh buffer" {
    const alloc = std.testing.allocator;
    const joined = try concat(alloc, "foo", "bar");
    defer alloc.free(joined);
    try std.testing.expectEqualStrings("foobar", joined);
}

test "length/charAt/slice: bounds, clamping, and negative wrap" {
    const s = "hello";
    try std.testing.expectEqual(@as(usize, 5), length(s));
    try std.testing.expect(isEmpty(""));
    try std.testing.expect(!isEmpty(s));

    try std.testing.expectEqualStrings("h", charAt(s, 0).?);
    try std.testing.expectEqualStrings("o", charAt(s, -1).?);
    try std.testing.expect(charAt(s, 5) == null);
    try std.testing.expect(charAt(s, -6) == null);

    try std.testing.expectEqualStrings("ell", slice(s, 1, 3).?);
    try std.testing.expectEqualStrings("lo", slice(s, -2, 2).?);
    try std.testing.expectEqualStrings("", slice(s, 5, 0).?);
    try std.testing.expect(slice(s, 9, 3) == null);
    try std.testing.expect(slice(s, 5, 3) == null);
    try std.testing.expect(slice(s, 1, -1) == null);
    try std.testing.expect(slice(s, -9, 99) == null);
    try std.testing.expectEqualStrings("", slice(s, 5, 0).?);
}

test "bytes and bytesize: expose the byte representation" {
    const alloc = std.testing.allocator;
    const result = try bytes(alloc, "A\xff");
    defer {
        result.deinit(alloc);
        alloc.destroy(result);
    }
    try std.testing.expectEqual(@as(usize, 2), bytesize("A\xff"));
    try std.testing.expectEqual(@as(usize, 2), result.items.len);
    try std.testing.expectEqual(@as(i64, 65), result.items[0].integer);
    try std.testing.expectEqual(@as(i64, 255), result.items[1].integer);
}

test "sliceSet: replaces a region in a fresh buffer; out-of-bounds is an error" {
    const alloc = std.testing.allocator;
    const replaced = try sliceSet(alloc, "hello", 1, 3, "x");
    defer alloc.free(replaced);
    try std.testing.expectEqualStrings("hxo", replaced);

    const inserted = try sliceSet(alloc, "abc", 3, 0, "!");
    defer alloc.free(inserted);
    try std.testing.expectEqualStrings("abc!", inserted);

    const neg = try sliceSet(alloc, "abc", -1, 1, "z");
    defer alloc.free(neg);
    try std.testing.expectEqualStrings("abz", neg);

    try std.testing.expectError(error.IndexError, sliceSet(alloc, "a", 9, 1, "x"));
    try std.testing.expectError(error.IndexError, sliceSet(alloc, "a", 0, -1, "x"));
}

test "upcase/downcase/capitalize: ASCII transform preserves other bytes" {
    const alloc = std.testing.allocator;
    const up = try upcase(alloc, "Hello, world!");
    defer alloc.free(up);
    try std.testing.expectEqualStrings("HELLO, WORLD!", up);

    const dn = try downcase(alloc, "HeLLo");
    defer alloc.free(dn);
    try std.testing.expectEqualStrings("hello", dn);

    const cap = try capitalize(alloc, "hELLO world");
    defer alloc.free(cap);
    try std.testing.expectEqualStrings("Hello world", cap);
}

test "strip/lstrip/rstrip: trim ASCII whitespace as sub-slices" {
    const s = "  \tfoo bar\n  ";
    try std.testing.expectEqualStrings("foo bar", strip(s));
    try std.testing.expectEqualStrings("foo bar\n  ", lstrip(s));
    try std.testing.expectEqualStrings("  \tfoo bar", rstrip(s));
    try std.testing.expectEqualStrings("", strip("   "));
}

test "split: whitespace default, literal separator, limits, and empties" {
    const alloc = std.testing.allocator;
    const ws = try split(alloc, "  a  b\tc  ", null, 0);
    defer {
        ws.deinit(alloc);
        alloc.destroy(ws);
    }
    try std.testing.expectEqual(@as(usize, 3), ws.items.len);
    try std.testing.expectEqualStrings("a", ws.items[0].string);
    try std.testing.expectEqualStrings("b", ws.items[1].string);
    try std.testing.expectEqualStrings("c", ws.items[2].string);

    const csv = try split(alloc, "a,b,,c,", ",", 0);
    defer {
        csv.deinit(alloc);
        alloc.destroy(csv);
    }
    try std.testing.expectEqual(@as(usize, 4), csv.items.len);
    try std.testing.expectEqualStrings("a", csv.items[0].string);
    try std.testing.expectEqualStrings("b", csv.items[1].string);
    try std.testing.expectEqualStrings("", csv.items[2].string);
    try std.testing.expectEqualStrings("c", csv.items[3].string);

    const kept = try split(alloc, "a,b,,c,", ",", -1);
    defer {
        kept.deinit(alloc);
        alloc.destroy(kept);
    }
    try std.testing.expectEqual(@as(usize, 5), kept.items.len);
    try std.testing.expectEqualStrings("c", kept.items[3].string);
    try std.testing.expectEqualStrings("", kept.items[4].string);

    const capped = try split(alloc, "a,b,c", ",", 2);
    defer {
        capped.deinit(alloc);
        alloc.destroy(capped);
    }
    try std.testing.expectEqual(@as(usize, 2), capped.items.len);
    try std.testing.expectEqualStrings("a", capped.items[0].string);
    try std.testing.expectEqualStrings("b,c", capped.items[1].string);

    const whitelimited = try split(alloc, " a b c ", null, 2);
    defer {
        whitelimited.deinit(alloc);
        alloc.destroy(whitelimited);
    }
    try std.testing.expectEqual(@as(usize, 2), whitelimited.items.len);
    try std.testing.expectEqualStrings("b c ", whitelimited.items[1].string);

    const empty = try split(alloc, "", ",", 0);
    defer {
        empty.deinit(alloc);
        alloc.destroy(empty);
    }
    try std.testing.expectEqual(@as(usize, 0), empty.items.len);
}

test "includes/startsWith/endsWith: membership and prefix checks" {
    try std.testing.expect(includes("hello world", "lo w"));
    try std.testing.expect(includes("abc", ""));
    try std.testing.expect(!includes("abc", "x"));
    try std.testing.expect(startsWith("hello", "he"));
    try std.testing.expect(!startsWith("hello", "llo"));
    try std.testing.expect(endsWith("hello", "llo"));
    try std.testing.expect(!endsWith("hello", "he"));
    try std.testing.expect(startsWith("", ""));
    try std.testing.expect(endsWith("", ""));
}

test "gsub: replaces all occurrences; empty pattern inserts at boundaries" {
    const alloc = std.testing.allocator;
    const all = try gsub(alloc, "bob and bob", "bob", "Rob");
    defer alloc.free(all);
    try std.testing.expectEqualStrings("Rob and Rob", all);

    const none = try gsub(alloc, "hello", "x", "-");
    defer alloc.free(none);
    try std.testing.expectEqualStrings("hello", none);

    const edges = try gsub(alloc, "abc", "", "-");
    defer alloc.free(edges);
    try std.testing.expectEqualStrings("-a-b-c-", edges);
}

test "sub: replaces only the first occurrence; no match returns the input" {
    const alloc = std.testing.allocator;
    const first = try sub(alloc, "bob and bob", "bob", "Rob");
    defer alloc.free(first);
    try std.testing.expectEqualStrings("Rob and bob", first);

    const no_match = try sub(alloc, "hello", "x", "-");
    try std.testing.expectEqualStrings("hello", no_match);

    const head = try sub(alloc, "abc", "", "!");
    defer alloc.free(head);
    try std.testing.expectEqualStrings("!abc", head);
}

test "reverse: reverses bytes" {
    const alloc = std.testing.allocator;
    const rev = try reverse(alloc, "hello");
    defer alloc.free(rev);
    try std.testing.expectEqualStrings("olleh", rev);
}

test "clear and replace: return immutable string results" {
    try std.testing.expectEqualStrings("", clear("hello"));
    try std.testing.expectEqualStrings("new", replace("old", "new"));
}

test "toInt: signs, bases, underscores, and parse limits" {
    try std.testing.expectEqual(@as(i64, 42), toInt("42", null));
    try std.testing.expectEqual(@as(i64, -42), toInt("  -42abc", null));
    try std.testing.expectEqual(@as(i64, 42), toInt("+42", null));
    try std.testing.expectEqual(@as(i64, 0), toInt("abc", null));
    try std.testing.expectEqual(@as(i64, 123), toInt("123abc", null));
    try std.testing.expectEqual(@as(i64, 1000), toInt("1_000", null));
    try std.testing.expectEqual(@as(i64, 26), toInt("0x1A", @as(i64, 0)));
    try std.testing.expectEqual(@as(i64, 5), toInt("0b101", @as(i64, 0)));
    try std.testing.expectEqual(@as(i64, 15), toInt("017", @as(i64, 0)));
    try std.testing.expectEqual(@as(i64, 26), toInt("1A", @as(i64, 16)));
    try std.testing.expectEqual(@as(i64, 0), toInt("", null));
}

test "toFloat: decimals, exponents, signs, and parse failures" {
    try std.testing.expectEqual(@as(f64, 3.14), toFloat("3.14"));
    try std.testing.expectEqual(@as(f64, -2.5), toFloat("  -2.5xyz"));
    try std.testing.expectEqual(@as(f64, 1000.0), toFloat("1e3"));
    try std.testing.expectEqual(@as(f64, 0.5), toFloat(".5"));
    try std.testing.expectEqual(@as(f64, 0.0), toFloat("abc"));
    try std.testing.expectEqual(@as(f64, 5.0), toFloat("5"));
    try std.testing.expectEqual(@as(f64, 0.0), toFloat(""));
}

test "inspect: quotes and escapes special characters" {
    const alloc = std.testing.allocator;
    const quoted = try inspect(alloc, "a\"b\\c\nd\te");
    defer alloc.free(quoted);
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\te\"", quoted);
}
