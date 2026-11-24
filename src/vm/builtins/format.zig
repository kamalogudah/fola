//! How values print, shared by both engines: `to_s` (what `puts`, `print`
//! and string interpolation show) and `inspect` (what `p` shows, and how
//! the elements of an array or hash print).
//!
//! Core values (numbers, strings, symbols, `nil`, booleans, arrays,
//! hashes, ranges) are written here. Any other object goes to the engine's
//! `hooks.writeObject(w, allocator, obj, mode)`, which returns `false` for objects it
//! has no special form for; those print as `#<ClassName>`.
//!
//! An array or hash that contains itself prints as `[...]`/`{...}`, as in
//! Ruby, instead of recursing forever.

const std = @import("std");
const value = @import("value");
const hash = @import("../hash.zig");

const Value = value.Value;

/// Which text to write: `to_s` (`puts`) or `inspect` (`p`).
pub const Mode = enum { to_s, inspect };

/// What writing a value can fail with.
pub const WriteError = error{ WriteFailed, OutOfMemory };

/// The containers being written, innermost first, to spot a container
/// nested inside itself.
pub const Rendering = struct {
    ptr: *const anyopaque,
    outer: ?*const Rendering,

    fn contains(chain: ?*const Rendering, ptr: *const anyopaque) bool {
        var cur = chain;
        while (cur) |r| : (cur = r.outer) if (r.ptr == ptr) return true;
        return false;
    }
};

/// Hooks for an engine with no special objects.
pub const no_hooks = struct {
    /// No object has special text.
    pub fn writeObject(_: @This(), _: *std.Io.Writer, _: std.mem.Allocator, _: *value.Object, _: Mode) WriteError!bool {
        return false;
    }
}{};

/// Write `val` as `mode` shows it.
pub fn write(w: *std.Io.Writer, allocator: std.mem.Allocator, val: Value, mode: Mode, hooks: anytype) WriteError!void {
    return writeNested(w, allocator, val, mode, hooks, null);
}

/// `write`, inside the containers in `chain`.
pub fn writeNested(w: *std.Io.Writer, allocator: std.mem.Allocator, val: Value, mode: Mode, hooks: anytype, chain: ?*const Rendering) WriteError!void {
    switch (val) {
        .integer => |v| try w.print("{d}", .{v}),
        .big_integer => |v| {
            const s = v.managed.toString(allocator, 10, .lower) catch return error.OutOfMemory;
            defer allocator.free(s);
            try w.writeAll(s);
        },
        // Shorter than `Float#to_s` (`1`, not `1.0`), as the tree-walker
        // has always printed floats.
        .float => |v| try w.print("{d}", .{v}),
        .string => |v| switch (mode) {
            .to_s => try w.writeAll(v),
            .inspect => try w.print("\"{s}\"", .{v}),
        },
        .symbol => |v| switch (mode) {
            .to_s => try w.writeAll(v),
            .inspect => try w.print(":{s}", .{v}),
        },
        .boolean => |v| try w.writeAll(if (v) "true" else "false"),
        .nil => if (mode == .inspect) try w.writeAll("nil"),
        .array => |list| {
            if (Rendering.contains(chain, list)) return w.writeAll("[...]");
            const link: Rendering = .{ .ptr = list, .outer = chain };
            try w.writeAll("[");
            for (list.items, 0..) |item, i| {
                if (i > 0) try w.writeAll(", ");
                try writeNested(w, allocator, item, .inspect, hooks, &link);
            }
            try w.writeAll("]");
        },
        .hash => |table| {
            if (Rendering.contains(chain, table)) return w.writeAll("{...}");
            const link: Rendering = .{ .ptr = table, .outer = chain };
            try w.writeAll("{");
            for (table.entries.keys(), table.entries.values(), 0..) |encoded, item, i| {
                if (i > 0) try w.writeAll(", ");
                try writeNested(w, allocator, hash.decodeKey(encoded), .inspect, hooks, &link);
                try w.writeAll("=>");
                try writeNested(w, allocator, item, .inspect, hooks, &link);
            }
            try w.writeAll("}");
        },
        .object => |o| {
            if (o.native_range) |range| return writeRange(w, range);
            if (try hooks.writeObject(w, allocator, o, mode)) return;
            try w.print("#<{s}>", .{val.typeName()});
        },
        .class => |c| if (c.name.len > 0)
            try w.writeAll(c.name)
        else
            // An anonymous class (`Class.new`) until a constant names it.
            try w.print("#<{s}:0x{x:0>16}>", .{ if (c.is_module) "Module" else "Class", @intFromPtr(c) }),
        else => try w.print("#<{s}>", .{val.typeName()}),
    }
}

/// `1..4`, `1...4`, or `1..` for an endless range.
pub fn writeRange(w: *std.Io.Writer, range: value.Range) error{WriteFailed}!void {
    if (range.start) |start| try w.print("{d}", .{start});
    try w.writeAll(if (range.inclusive) ".." else "...");
    if (range.end) |end| try w.print("{d}", .{end});
}

/// `val` as `mode` shows it, in a new `allocator`-owned buffer.
pub fn allocPrint(allocator: std.mem.Allocator, val: Value, mode: Mode, hooks: anytype) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    write(&out.writer, allocator, val, mode, hooks) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

const testing = std.testing;

fn expectFormat(expected: []const u8, val: Value, mode: Mode) !void {
    const text = try allocPrint(testing.allocator, val, mode, no_hooks);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

test "format: scalars as to_s and inspect" {
    try expectFormat("42", .{ .integer = 42 }, .to_s);
    try expectFormat("hi", .{ .string = "hi" }, .to_s);
    try expectFormat("\"hi\"", .{ .string = "hi" }, .inspect);
    try expectFormat(":a", .{ .symbol = "a" }, .inspect);
    try expectFormat("", .nil, .to_s);
    try expectFormat("nil", .nil, .inspect);
    try expectFormat("1", .{ .float = 1.0 }, .inspect);
    try expectFormat("2.5", .{ .float = 2.5 }, .to_s);
}

test "format: an array that contains itself prints as [...]" {
    var list: value.Array = .empty;
    defer list.deinit(testing.allocator);
    try list.append(testing.allocator, .{ .integer = 1 });
    try list.append(testing.allocator, .{ .array = &list });
    try expectFormat("[1, [...]]", .{ .array = &list }, .to_s);
}
