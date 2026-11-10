//! Pure `Kernel#sprintf`/`Kernel#format` implementation for the Fola runtime.
//!
//! Parses a `%`-directive format string against a slice of already-evaluated
//! argument `Value`s and produces a freshly allocated result string. Never
//! touches AST nodes or environments, so it's unit-tested directly from this
//! file (mirrors `array.zig`/`hash.zig`/`string.zig`'s split between pure
//! logic and `eval.zig`'s AST-facing glue).
//!
//! Supports the common directive subset: `%s` (any value's `to_s` form),
//! `%d`/`%i` (integer), `%f` (float, `.N` precision), `%x`/`%X`/`%o`/`%b`
//! (integer in another base), and `%%` (literal percent) — each with an
//! optional `-` (left-justify) or `0` (zero-pad) flag and a numeric width.
//! Ruby's positional (`%1$s`) and named (`%<foo>s`) directives are not
//! supported.

const std = @import("std");
const value = @import("value");

const Value = value.Value;

/// Errors from `format`: `ArgumentError` for too few arguments or a malformed
/// directive, `TypeMismatch` for an argument a directive can't convert.
pub const Error = error{ ArgumentError, TypeMismatch, OutOfMemory };

/// Render `fmt` against `args`, consuming one argument per directive
/// (`%%` excepted). Extra trailing arguments are ignored, matching Ruby;
/// too few is an `ArgumentError`.
pub fn sprintf(allocator: std.mem.Allocator, fmt: []const u8, args: []const Value) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    var arg_idx: usize = 0;
    var i: usize = 0;
    while (i < fmt.len) {
        const c = fmt[i];
        if (c != '%') {
            out.append(allocator, c) catch return error.OutOfMemory;
            i += 1;
            continue;
        }
        i += 1;
        if (i >= fmt.len) return error.ArgumentError;
        if (fmt[i] == '%') {
            out.append(allocator, '%') catch return error.OutOfMemory;
            i += 1;
            continue;
        }

        var left_justify = false;
        var zero_pad = false;
        while (i < fmt.len and (fmt[i] == '-' or fmt[i] == '0')) : (i += 1) {
            if (fmt[i] == '-') left_justify = true;
            if (fmt[i] == '0') zero_pad = true;
        }

        var width: usize = 0;
        while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {
            width = width * 10 + (fmt[i] - '0');
        }

        var precision: ?usize = null;
        if (i < fmt.len and fmt[i] == '.') {
            i += 1;
            var p: usize = 0;
            while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {
                p = p * 10 + (fmt[i] - '0');
            }
            precision = p;
        }

        if (i >= fmt.len) return error.ArgumentError;
        const conv = fmt[i];
        i += 1;

        if (arg_idx >= args.len) return error.ArgumentError;
        const arg = args[arg_idx];
        arg_idx += 1;

        const rendered = try renderDirective(allocator, conv, arg, precision);
        defer allocator.free(rendered);

        try pad(&out, allocator, rendered, width, left_justify, zero_pad and !left_justify);
    }

    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

fn asInt(arg: Value) Error!i64 {
    return switch (arg) {
        .integer => |v| v,
        .float => |v| @intFromFloat(v),
        else => error.TypeMismatch,
    };
}

fn asFloat(arg: Value) Error!f64 {
    return switch (arg) {
        .integer => |v| @floatFromInt(v),
        .float => |v| v,
        else => error.TypeMismatch,
    };
}

fn renderDirective(allocator: std.mem.Allocator, conv: u8, arg: Value, precision: ?usize) Error![]u8 {
    return switch (conv) {
        'd', 'i' => std.fmt.allocPrint(allocator, "{d}", .{try asInt(arg)}) catch return error.OutOfMemory,
        'f' => formatFloatFixed(allocator, try asFloat(arg), precision orelse 6),
        'x' => std.fmt.allocPrint(allocator, "{x}", .{try asInt(arg)}) catch return error.OutOfMemory,
        'X' => std.fmt.allocPrint(allocator, "{X}", .{try asInt(arg)}) catch return error.OutOfMemory,
        'o' => std.fmt.allocPrint(allocator, "{o}", .{try asInt(arg)}) catch return error.OutOfMemory,
        'b' => std.fmt.allocPrint(allocator, "{b}", .{try asInt(arg)}) catch return error.OutOfMemory,
        's' => valueToS(allocator, arg),
        else => error.ArgumentError,
    };
}

/// Fixed-point float rendering with a runtime-known `precision` (Zig's
/// format-spec precision must be comptime-known, so `%f`/`%.Nf` can't just
/// forward to `std.fmt`'s `{d:.N}`). Scales, rounds to the nearest integer,
/// then splits into whole/fractional digit strings.
fn formatFloatFixed(allocator: std.mem.Allocator, v: f64, precision: usize) Error![]u8 {
    const scale = std.math.pow(f64, 10, @as(f64, @floatFromInt(precision)));
    const rounded = @round(v * scale);
    const neg = rounded < 0;
    const total: u64 = @intFromFloat(@abs(rounded));

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    if (neg) out.append(allocator, '-') catch return error.OutOfMemory;

    var whole_buf: [32]u8 = undefined;
    if (precision == 0) {
        const s = std.fmt.bufPrint(&whole_buf, "{d}", .{total}) catch return error.OutOfMemory;
        out.appendSlice(allocator, s) catch return error.OutOfMemory;
    } else {
        const divisor = std.math.pow(u64, 10, precision);
        const whole_s = std.fmt.bufPrint(&whole_buf, "{d}", .{total / divisor}) catch return error.OutOfMemory;
        out.appendSlice(allocator, whole_s) catch return error.OutOfMemory;
        out.append(allocator, '.') catch return error.OutOfMemory;

        var frac_buf: [32]u8 = undefined;
        const frac_s = std.fmt.bufPrint(&frac_buf, "{d}", .{total % divisor}) catch return error.OutOfMemory;
        var zeros = precision - frac_s.len;
        while (zeros > 0) : (zeros -= 1) out.append(allocator, '0') catch return error.OutOfMemory;
        out.appendSlice(allocator, frac_s) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

/// `to_s`-style rendering for `%s`, kept self-contained here (rather than
/// reusing `eval.zig`'s writer-based `writeValue`) since this module has no
/// dependency on the evaluator.
fn valueToS(allocator: std.mem.Allocator, arg: Value) Error![]u8 {
    return switch (arg) {
        .string => |s| allocator.dupe(u8, s) catch return error.OutOfMemory,
        .symbol => |s| allocator.dupe(u8, s) catch return error.OutOfMemory,
        .integer => |v| std.fmt.allocPrint(allocator, "{d}", .{v}) catch return error.OutOfMemory,
        .float => |v| std.fmt.allocPrint(allocator, "{d}", .{v}) catch return error.OutOfMemory,
        .boolean => |v| allocator.dupe(u8, if (v) "true" else "false") catch return error.OutOfMemory,
        .nil => allocator.dupe(u8, "") catch return error.OutOfMemory,
        else => std.fmt.allocPrint(allocator, "#<{s}>", .{arg.typeName()}) catch return error.OutOfMemory,
    };
}

/// Append `rendered` to `out`, padded to `width` with spaces (or `'0'` when
/// `zero_pad` and right-justified) on the side `left_justify` leaves open.
fn pad(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, rendered: []const u8, width: usize, left_justify: bool, zero_pad: bool) Error!void {
    if (rendered.len >= width) {
        out.appendSlice(allocator, rendered) catch return error.OutOfMemory;
        return;
    }
    const pad_len = width - rendered.len;
    const pad_char: u8 = if (zero_pad) '0' else ' ';
    if (left_justify) {
        out.appendSlice(allocator, rendered) catch return error.OutOfMemory;
        out.appendNTimes(allocator, ' ', pad_len) catch return error.OutOfMemory;
    } else {
        out.appendNTimes(allocator, pad_char, pad_len) catch return error.OutOfMemory;
        out.appendSlice(allocator, rendered) catch return error.OutOfMemory;
    }
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "sprintf: %s interpolates a string argument" {
    const result = try sprintf(testing.allocator, "hello %s!", &.{.{ .string = "world" }});
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("hello world!", result);
}

test "sprintf: %d interpolates an integer, %f a float with default precision" {
    const result = try sprintf(testing.allocator, "%d and %f", &.{ .{ .integer = 42 }, .{ .float = 1.5 } });
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("42 and 1.500000", result);
}

test "sprintf: %.2f applies explicit precision" {
    const result = try sprintf(testing.allocator, "%.2f", &.{.{ .float = 3.14159 }});
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("3.14", result);
}

test "sprintf: width pads with spaces, right-justified by default" {
    const result = try sprintf(testing.allocator, "[%5d]", &.{.{ .integer = 42 }});
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("[   42]", result);
}

test "sprintf: 0 flag zero-pads, - flag left-justifies" {
    const zero = try sprintf(testing.allocator, "%05d", &.{.{ .integer = 42 }});
    defer testing.allocator.free(zero);
    try testing.expectEqualStrings("00042", zero);

    const left = try sprintf(testing.allocator, "[%-5d]", &.{.{ .integer = 42 }});
    defer testing.allocator.free(left);
    try testing.expectEqualStrings("[42   ]", left);
}

test "sprintf: %x/%X/%o/%b render alternate bases" {
    const result = try sprintf(testing.allocator, "%x %X %o %b", &.{ .{ .integer = 255 }, .{ .integer = 255 }, .{ .integer = 8 }, .{ .integer = 5 } });
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("ff FF 10 101", result);
}

test "sprintf: %% is a literal percent" {
    const result = try sprintf(testing.allocator, "100%%", &.{});
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("100%", result);
}

test "sprintf: too few arguments reports ArgumentError" {
    try testing.expectError(error.ArgumentError, sprintf(testing.allocator, "%s %s", &.{.{ .string = "only one" }}));
}

test "sprintf: a non-numeric argument to %d reports TypeMismatch" {
    try testing.expectError(error.TypeMismatch, sprintf(testing.allocator, "%d", &.{.{ .string = "nope" }}));
}
