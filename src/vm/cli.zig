//! Pure helpers for `Fola::CLI` (`require 'fola/cli'`): switch names,
//! value parsing, and help-table layout. The evaluator (`eval.zig`) owns
//! the runtime objects; nothing here touches a `Value`.

const std = @import("std");

/// The option types `option`/`class_option` accept.
pub const OptionType = enum { boolean, string, numeric, array, hash };

/// `name` as an option's key: dashes become underscores, so `dry-run` and
/// `dry_run` name the same option.
pub fn optionKey(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    const key = try allocator.dupe(u8, name);
    std.mem.replaceScalar(u8, key, '-', '_');
    return key;
}

/// The long switch for an option key: `dry_run` -> `--dry-run`.
pub fn switchName(allocator: std.mem.Allocator, key: []const u8) ![]const u8 {
    const out = try std.fmt.allocPrint(allocator, "--{s}", .{key});
    std.mem.replaceScalar(u8, out[2..], '_', '-');
    return out;
}

/// An alias as given (`"f"`, `:f`, `"-f"`, `"--loud"`) in switch form:
/// one letter gets `-`, a longer bare name `--`.
pub fn aliasSwitch(allocator: std.mem.Allocator, alias: []const u8) ![]const u8 {
    if (alias.len > 0 and alias[0] == '-') return allocator.dupe(u8, alias);
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ if (alias.len == 1) "-" else "--", alias });
}

/// Whether `token` reads as a number (`3`, `-2`, `1.5`, `-.5`, `1e3`).
pub fn looksNumeric(token: []const u8) bool {
    return parseNumeric(token) != null;
}

pub const Numeric = union(enum) { integer: i64, float: f64 };

/// `token` as an Integer, else a Float; `null` when it is neither.
pub fn parseNumeric(token: []const u8) ?Numeric {
    if (token.len == 0) return null;
    if (std.fmt.parseInt(i64, token, 10)) |i| return .{ .integer = i } else |_| {}
    // `parseFloat` takes `inf`/`nan`; a command line number has a digit.
    if (std.mem.indexOfAny(u8, token, "0123456789") == null) return null;
    for (token) |c| switch (c) {
        '0'...'9', '.', '-', '+', 'e', 'E' => {},
        else => return null,
    };
    const f = std.fmt.parseFloat(f64, token) catch return null;
    return .{ .float = f };
}

/// Whether `token` is a switch (`-v`, `--name`, `--name=x`) rather than a
/// value: it starts with `-`, isn't a lone `-` (stdin, by convention), and
/// isn't a negative number.
pub fn isSwitch(token: []const u8) bool {
    return token.len > 1 and token[0] == '-' and !looksNumeric(token);
}

/// A boolean switch's inline value (`--color=false`), or `null` if it
/// isn't one.
pub fn parseBoolean(text: []const u8) ?bool {
    const truthy = [_][]const u8{ "true", "yes", "y", "t", "1", "on" };
    const falsy = [_][]const u8{ "false", "no", "n", "f", "0", "off" };
    for (truthy) |word| if (std.ascii.eqlIgnoreCase(text, word)) return true;
    for (falsy) |word| if (std.ascii.eqlIgnoreCase(text, word)) return false;
    return null;
}

/// The placeholder after `--name=` in help: `N` for numbers, the
/// upcased key for strings, `one two three` for arrays, `key:value` for
/// hashes. Booleans take none.
pub fn defaultBanner(allocator: std.mem.Allocator, kind: OptionType, key: []const u8) ![]const u8 {
    return switch (kind) {
        .boolean => allocator.dupe(u8, ""),
        .numeric => allocator.dupe(u8, "N"),
        .array => allocator.dupe(u8, "one two three"),
        .hash => allocator.dupe(u8, "key:value"),
        .string => upcase(allocator, key),
    };
}

pub fn upcase(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    const out = try allocator.dupe(u8, text);
    for (out) |*c| c.* = std.ascii.toUpper(c.*);
    return out;
}

/// One row of a help table: the left column and the comment lines shown
/// after it (`# ...`), the first beside it and the rest under it.
pub const Row = struct {
    left: []const u8,
    notes: []const []const u8 = &.{},
};

/// Write `rows` indented two spaces, their notes aligned in one column.
pub fn writeTable(writer: *std.Io.Writer, rows: []const Row) std.Io.Writer.Error!void {
    var width: usize = 0;
    for (rows) |row| width = @max(width, row.left.len);
    for (rows) |row| {
        try writer.writeAll("  ");
        try writer.writeAll(row.left);
        if (row.notes.len == 0) {
            try writer.writeAll("\n");
            continue;
        }
        for (row.notes, 0..) |note, i| {
            const pad = if (i == 0) width - row.left.len else width + 2;
            try writer.splatByteAll(' ', pad);
            try writer.print("  # {s}\n", .{note});
        }
    }
}

/// Thor's "commands that start with `prefix`" lookup outcome.
pub const PrefixMatch = union(enum) { none, unique: usize, ambiguous };

/// The single name in `names` starting with `prefix`, if there is exactly
/// one.
pub fn matchPrefix(names: []const []const u8, prefix: []const u8) PrefixMatch {
    var found: ?usize = null;
    for (names, 0..) |name, i| {
        if (!std.mem.startsWith(u8, name, prefix)) continue;
        if (found != null) return .ambiguous;
        found = i;
    }
    return if (found) |i| .{ .unique = i } else .none;
}

test "option keys and switch names" {
    const a = std.testing.allocator;
    const key = try optionKey(a, "dry-run");
    defer a.free(key);
    try std.testing.expectEqualStrings("dry_run", key);
    const sw = try switchName(a, "dry_run");
    defer a.free(sw);
    try std.testing.expectEqualStrings("--dry-run", sw);
    const short = try aliasSwitch(a, "f");
    defer a.free(short);
    try std.testing.expectEqualStrings("-f", short);
    const long = try aliasSwitch(a, "loud");
    defer a.free(long);
    try std.testing.expectEqualStrings("--loud", long);
    const given = try aliasSwitch(a, "-q");
    defer a.free(given);
    try std.testing.expectEqualStrings("-q", given);
}

test "numeric and switch tokens" {
    try std.testing.expectEqual(@as(i64, 42), parseNumeric("42").?.integer);
    try std.testing.expectEqual(@as(i64, -3), parseNumeric("-3").?.integer);
    try std.testing.expectEqual(@as(f64, 1.5), parseNumeric("1.5").?.float);
    try std.testing.expect(parseNumeric("abc") == null);
    try std.testing.expect(parseNumeric("inf") == null);
    try std.testing.expect(parseNumeric("") == null);
    try std.testing.expect(isSwitch("-v"));
    try std.testing.expect(isSwitch("--name=x"));
    try std.testing.expect(!isSwitch("-"));
    try std.testing.expect(!isSwitch("-5"));
    try std.testing.expect(!isSwitch("file"));
    try std.testing.expectEqual(@as(?bool, false), parseBoolean("No"));
    try std.testing.expectEqual(@as(?bool, true), parseBoolean("true"));
    try std.testing.expect(parseBoolean("maybe") == null);
}

test "help tables align their notes" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeTable(&out.writer, &.{
        .{ .left = "app greet NAME", .notes = &.{"Greet someone"} },
        .{ .left = "app help", .notes = &.{ "Describe", "Default: x" } },
        .{ .left = "app bare" },
    });
    try std.testing.expectEqualStrings(
        \\  app greet NAME  # Greet someone
        \\  app help        # Describe
        \\                  # Default: x
        \\  app bare
        \\
    , out.written());
}

test "unique prefixes" {
    const names = [_][]const u8{ "greet", "grow", "list" };
    try std.testing.expectEqual(PrefixMatch{ .unique = 2 }, matchPrefix(&names, "l"));
    try std.testing.expectEqual(PrefixMatch.ambiguous, matchPrefix(&names, "gr"));
    try std.testing.expectEqual(PrefixMatch.none, matchPrefix(&names, "x"));
}
