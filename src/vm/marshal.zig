//! Binary serialization for the scalar and collection Fola values.
//! Format: `FOLA\x01`, followed by tagged values with little-endian lengths.
//! This format is versioned and deliberately distinct from Ruby Marshal.
const std = @import("std");
const value = @import("value");
const hash = @import("hash.zig");
const array = @import("array.zig");

const Value = value.Value;
/// Errors from `dump` and `load`: `UnsupportedType` for values with no
/// serialized form (objects, procs, ...) and for an Array or Hash that
/// contains itself, `TooDeep` past 128 levels of nesting, and `InvalidData`
/// for input `dump` did not produce.
pub const Error = error{ OutOfMemory, InvalidData, UnsupportedType, TooDeep };
const magic = "FOLA\x01";
const max_depth = 128;

/// Serialize `input` (`Marshal.dump`) into a new caller-owned buffer that
/// starts with the `FOLA\x01` header.
pub fn dump(allocator: std.mem.Allocator, input: Value) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, magic);
    var stack: std.ArrayList(usize) = .empty;
    defer stack.deinit(allocator);
    try writeValue(allocator, &out, &stack, input, 0);
    return out.toOwnedSlice(allocator);
}

fn writeInt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), n: u64) Error!void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, n, .little);
    try out.appendSlice(allocator, &bytes);
}

fn writeString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) Error!void {
    try writeInt(allocator, out, s.len);
    try out.appendSlice(allocator, s);
}

fn writeValue(allocator: std.mem.Allocator, out: *std.ArrayList(u8), stack: *std.ArrayList(usize), input: Value, depth: usize) Error!void {
    if (depth >= max_depth) return error.TooDeep;
    const tag: u8 = switch (input) {
        .nil => 0,
        .boolean => 1,
        .integer => 2,
        .float => 3,
        .string => 4,
        .symbol => 5,
        .array => 6,
        .hash => 7,
        .big_integer => 8,
        else => return error.UnsupportedType,
    };
    try out.append(allocator, tag);
    switch (input) {
        .nil => {},
        .boolean => |b| try out.append(allocator, @intFromBool(b)),
        .integer => |n| try writeInt(allocator, out, @bitCast(n)),
        .float => |n| try writeInt(allocator, out, @bitCast(n)),
        .string, .symbol => |s| try writeString(allocator, out, s),
        .big_integer => |big| {
            const digits = big.managed.toString(allocator, 10, .lower) catch return error.OutOfMemory;
            defer allocator.free(digits);
            try writeString(allocator, out, digits);
        },
        .array, .hash => {
            const ptr: usize = if (input == .array) @intFromPtr(input.array) else @intFromPtr(input.hash);
            for (stack.items) |seen| if (seen == ptr) return error.UnsupportedType;
            try stack.append(allocator, ptr);
            defer _ = stack.pop();
            if (input == .array) {
                try writeInt(allocator, out, input.array.items.len);
                for (input.array.items) |item| try writeValue(allocator, out, stack, item, depth + 1);
            } else {
                const table = input.hash;
                try writeInt(allocator, out, table.entries.count());
                for (table.entries.keys(), table.entries.values()) |key, item| {
                    try writeValue(allocator, out, stack, hash.decodeKey(key), depth + 1);
                    try writeValue(allocator, out, stack, item, depth + 1);
                }
            }
        },
        else => unreachable,
    }
}

/// Deserialize a buffer produced by `dump` (`Marshal.load`). Fails with
/// `InvalidData` on a missing header, truncated input or trailing bytes.
pub fn load(allocator: std.mem.Allocator, bytes: []const u8) Error!Value {
    if (!std.mem.startsWith(u8, bytes, magic)) return error.InvalidData;
    var cursor: usize = magic.len;
    const result = try readValue(allocator, bytes, &cursor, 0);
    if (cursor != bytes.len) return error.InvalidData;
    return result;
}

fn take(bytes: []const u8, cursor: *usize, len: usize) Error![]const u8 {
    if (len > bytes.len - cursor.*) return error.InvalidData;
    const part = bytes[cursor.*..][0..len];
    cursor.* += len;
    return part;
}

fn readInt(bytes: []const u8, cursor: *usize) Error!u64 {
    return std.mem.readInt(u64, (try take(bytes, cursor, 8))[0..8], .little);
}

fn readLength(bytes: []const u8, cursor: *usize) Error!usize {
    const n = try readInt(bytes, cursor);
    if (n > bytes.len - cursor.*) return error.InvalidData;
    return std.math.cast(usize, n) orelse error.InvalidData;
}

fn readValue(allocator: std.mem.Allocator, bytes: []const u8, cursor: *usize, depth: usize) Error!Value {
    if (depth >= max_depth) return error.TooDeep;
    const tag = (try take(bytes, cursor, 1))[0];
    return switch (tag) {
        0 => .{ .nil = {} },
        1 => blk: {
            const b = (try take(bytes, cursor, 1))[0];
            if (b > 1) return error.InvalidData;
            break :blk .{ .boolean = b == 1 };
        },
        2 => .{ .integer = @bitCast(try readInt(bytes, cursor)) },
        3 => .{ .float = @bitCast(try readInt(bytes, cursor)) },
        4, 5 => blk: {
            const len = try readLength(bytes, cursor);
            const s = try allocator.dupe(u8, try take(bytes, cursor, len));
            break :blk if (tag == 4) .{ .string = s } else .{ .symbol = s };
        },
        6 => blk: {
            const len = try readLength(bytes, cursor);
            const list = array.create(allocator) catch return error.OutOfMemory;
            for (0..len) |_| try list.append(allocator, try readValue(allocator, bytes, cursor, depth + 1));
            break :blk .{ .array = list };
        },
        7 => blk: {
            const len = try readLength(bytes, cursor);
            if (len > (bytes.len - cursor.*) / 2) return error.InvalidData;
            const table = hash.create(allocator) catch return error.OutOfMemory;
            for (0..len) |_| {
                const key = try readValue(allocator, bytes, cursor, depth + 1);
                const item = try readValue(allocator, bytes, cursor, depth + 1);
                _ = hash.set(table, allocator, key, item) catch |err| switch (err) {
                    error.TypeMismatch => return error.InvalidData,
                    else => return error.OutOfMemory,
                };
            }
            break :blk .{ .hash = table };
        },
        8 => blk: {
            const len = try readLength(bytes, cursor);
            const digits = try take(bytes, cursor, len);
            const big = try allocator.create(value.BigInteger);
            big.managed = std.math.big.int.Managed.init(allocator) catch return error.OutOfMemory;
            big.managed.setString(10, digits) catch return error.InvalidData;
            break :blk .{ .big_integer = big };
        },
        else => error.InvalidData,
    };
}

test "binary round trip preserves basic types and key types" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const table = try hash.create(alloc);
    const list = try array.create(alloc);
    try list.appendSlice(alloc, &.{ .{ .integer = 2 }, .{ .integer = 3 }, .{ .nil = {} }, .{ .boolean = false }, .{ .float = 1.5 } });
    _ = try hash.set(table, alloc, .{ .symbol = "a" }, .{ .integer = 1 });
    _ = try hash.set(table, alloc, .{ .symbol = "b" }, .{ .array = list });
    _ = try hash.set(table, alloc, .{ .string = "a" }, .{ .string = "\x00binary" });
    const encoded = try dump(alloc, .{ .hash = table });
    const decoded = try load(alloc, encoded);
    try std.testing.expect(Value.equals(.{ .hash = table }, decoded));
    try std.testing.expectError(error.InvalidData, load(alloc, encoded[0 .. encoded.len - 1]));
}

test "large integers round trip and cycles are rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const big = try alloc.create(value.BigInteger);
    big.managed = try std.math.big.int.Managed.init(alloc);
    try big.managed.setString(10, "123456789012345678901234567890");
    const bytes = try dump(alloc, .{ .big_integer = big });
    const restored = try load(alloc, bytes);
    try std.testing.expect(Value.equals(.{ .big_integer = big }, restored));

    const list = try array.create(alloc);
    try list.append(alloc, .{ .array = list });
    try std.testing.expectError(error.UnsupportedType, dump(alloc, .{ .array = list }));
}
