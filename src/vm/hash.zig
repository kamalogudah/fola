//! Pure Hash operations for the Fola runtime.
//!
//! A Hash value points at a heap-allocated `value.Hash` (a
//! `StringArrayHashMapUnmanaged(Value)`), giving Ruby reference semantics:
//! aliasing shares the backing map and in-place mutation is visible through
//! every alias. Keys can be any scalar runtime value (`symbol`, `string`,
//! `integer`, `float`, `boolean`, `nil`); each is encoded into a
//! type-preserving byte string so `symbol` and `string` keys with the same
//! text stay distinct and `keys`/`to_a` round-trip the original type. The
//! backing map preserves insertion order, matching Ruby.
//!
//! The helpers here implement the key/lookup logic behind the Hash builtin
//! methods; `eval.zig`'s `evalHashCall` dispatches method calls to them, and
//! they never touch AST nodes or environments, so they are unit-tested
//! directly from this file.

const std = @import("std");
const profiler = @import("profiler.zig");
const value = @import("value");
const array = @import("array.zig");

const Value = value.Value;
const Table = value.Hash;
const List = value.Array;

/// Errors the Hash helpers return; `eval.zig` maps each to the Ruby exception
/// of the same name (`TypeMismatch` is `TypeError`).
pub const Error = error{ OutOfMemory, TypeMismatch, ArgumentError, KeyError, IndexError };

/// Type-preserving key encoding tag. The first byte of every stored key is
/// one of these so keys of different types never collide (the symbol `:a` and
/// the string `"a"` stay distinct), and `decodeKey` can reconstruct the
/// original key type.
const Tag = enum(u8) {
    symbol = 0x00,
    string = 0x01,
    integer = 0x02,
    float = 0x03,
    boolean = 0x04,
    nil = 0x05,
};

fn tagByte(key: Value) ?u8 {
    return switch (key) {
        .symbol => @intFromEnum(Tag.symbol),
        .string => @intFromEnum(Tag.string),
        .integer => @intFromEnum(Tag.integer),
        .float => @intFromEnum(Tag.float),
        .boolean => @intFromEnum(Tag.boolean),
        .nil => @intFromEnum(Tag.nil),
        else => null,
    };
}

/// Allocate a fresh empty hash map.
pub fn create(allocator: std.mem.Allocator) Error!*Table {
    const table = allocator.create(Table) catch return error.OutOfMemory;
    table.* = .{};
    profiler.noteObject("Hash", @sizeOf(Table));
    return table;
}

/// Encode `key` into an owned, type-preserving byte string. Non-scalar keys
/// (arrays, hashes, objects, …) are a `TypeMismatch`. Callers that use the
/// result only transiently (a lookup) must free it; callers that insert it
/// into a map must keep it, because the backing map references key bytes.
pub fn encodeKey(allocator: std.mem.Allocator, key: Value) Error![]const u8 {
    const tag = tagByte(key) orelse return error.TypeMismatch;
    const extra: usize = switch (key) {
        .symbol, .string => |s| s.len,
        .integer, .float => 8,
        .boolean => 1,
        .nil => 0,
        else => unreachable,
    };
    const buf = allocator.alloc(u8, 1 + extra) catch return error.OutOfMemory;
    buf[0] = tag;
    switch (key) {
        .symbol => |s| @memcpy(buf[1..], s),
        .string => |s| @memcpy(buf[1..], s),
        .integer => |i| std.mem.writeInt(i64, buf[1..9], i, .little),
        .float => |f| std.mem.writeInt(u64, buf[1..9], @bitCast(f), .little),
        .boolean => |b| buf[1] = @intFromBool(b),
        .nil => {},
        else => unreachable,
    }
    return buf;
}

/// Reconstruct the runtime `Value` for a stored (encoded) key.
pub fn decodeKey(stored: []const u8) Value {
    return switch (stored[0]) {
        @intFromEnum(Tag.symbol) => .{ .symbol = stored[1..] },
        @intFromEnum(Tag.string) => .{ .string = stored[1..] },
        @intFromEnum(Tag.integer) => .{ .integer = std.mem.readInt(i64, stored[1..9], .little) },
        @intFromEnum(Tag.float) => .{ .float = @bitCast(std.mem.readInt(u64, stored[1..9], .little)) },
        @intFromEnum(Tag.boolean) => .{ .boolean = stored[1] != 0 },
        else => .{ .nil = {} },
    };
}

/// `hash[key]`: the value for `key`, or `null` (→ `nil`) when absent.
pub fn get(table: *const Table, allocator: std.mem.Allocator, key: Value) Error!?Value {
    const encoded = try encodeKey(allocator, key);
    defer allocator.free(encoded);
    return table.entries.get(encoded);
}

/// `hash.fetch(key)`: the value for `key`, or `KeyError` when absent. The
/// caller supplies the default/block fallback for the other arities.
pub fn fetch(table: *const Table, allocator: std.mem.Allocator, key: Value) Error!Value {
    return (try get(table, allocator, key)) orelse error.KeyError;
}

/// `hash.dig(key, ...)`: follow a chain of keys through nested hashes (and
/// integer indexes through nested arrays), returning `null` (→ `nil`) when any
/// step is missing or is not a container. Scalar keys are encoded per step, so
/// non-scalar keys are still a `TypeMismatch`.
pub fn dig(allocator: std.mem.Allocator, table: *Table, path: []const Value) Error!?Value {
    var current: Value = .{ .hash = table };
    for (path) |key| {
        const got = switch (current) {
            .hash => |t| try get(t, allocator, key),
            .array => |list| blk: {
                const index: i64 = switch (key) {
                    .integer => |i| i,
                    else => return null,
                };
                const idx = array.normalizeIndex(list.items.len, index) orelse return null;
                break :blk list.items[idx];
            },
            else => return null,
        };
        current = got orelse return null;
    }
    return current;
}

/// `hash[key] = val`: insert or overwrite. Returns `val`, matching Ruby's
/// assignment value. The encoded key buffer is owned by the map from here on;
/// when the key already exists the map keeps its stored buffer, so the
/// transient buffer is freed.
pub fn set(table: *Table, allocator: std.mem.Allocator, key: Value, val: Value) Error!Value {
    const encoded = try encodeKey(allocator, key);
    if (table.entries.getPtr(encoded)) |ptr| {
        ptr.* = val;
        allocator.free(encoded);
        return val;
    }
    table.entries.put(allocator, encoded, val) catch return error.OutOfMemory;
    return val;
}

/// `hash.has_key?(key)` / `hash.key?(key)`.
pub fn hasKey(table: *const Table, allocator: std.mem.Allocator, key: Value) Error!bool {
    const encoded = try encodeKey(allocator, key);
    defer allocator.free(encoded);
    return table.entries.get(encoded) != null;
}

/// `hash.has_value?(needle)` / `hash.value?(needle)`, by structural equality.
pub fn hasValue(table: *const Table, needle: Value) bool {
    for (table.entries.values()) |val| {
        if (val.equals(needle)) return true;
    }
    return false;
}

/// `hash.delete(key)`: remove and return the value for `key` (`nil` when
/// absent). The removed entry's owned key buffer is freed so the map releases
/// its storage; the insertion order of the remaining entries is preserved.
pub fn delete(table: *Table, allocator: std.mem.Allocator, key: Value) Error!?Value {
    const encoded = try encodeKey(allocator, key);
    defer allocator.free(encoded);
    const removed = table.entries.fetchOrderedRemove(encoded) orelse return null;
    allocator.free(removed.key);
    return removed.value;
}

/// `hash.clear`: drop every entry in place and release the backing storage.
/// Must receive the allocator the map was populated with. The map instance
/// survives and can be reused.
pub fn clear(table: *Table, allocator: std.mem.Allocator) void {
    for (table.entries.keys()) |key| allocator.free(key);
    table.entries.clearAndFree(allocator);
}

/// `hash.length` / `hash.size`.
pub fn length(table: *const Table) usize {
    return table.entries.count();
}

/// `hash.empty?`.
pub fn isEmpty(table: *const Table) bool {
    return table.entries.count() == 0;
}

/// `hash.keys`: an array of the keys, in insertion order, with their original
/// runtime types restored.
pub fn keys(allocator: std.mem.Allocator, table: *const Table) Error!*List {
    const result = try array.create(allocator);
    for (table.entries.keys()) |encoded| {
        result.append(allocator, decodeKey(encoded)) catch return error.OutOfMemory;
    }
    return result;
}

/// `hash.values`: an array of the values, in insertion order.
pub fn values(allocator: std.mem.Allocator, table: *const Table) Error!*List {
    const result = try array.create(allocator);
    result.appendSlice(allocator, table.entries.values()) catch return error.OutOfMemory;
    return result;
}

/// `hash.to_array`: an array of `[key, value]` pairs, in insertion order, with
/// key types restored.
pub fn toArray(allocator: std.mem.Allocator, table: *const Table) Error!*List {
    const result = try array.create(allocator);
    for (table.entries.keys(), table.entries.values()) |encoded, val| {
        const pair = try array.create(allocator);
        pair.append(allocator, decodeKey(encoded)) catch return error.OutOfMemory;
        pair.append(allocator, val) catch return error.OutOfMemory;
        result.append(allocator, .{ .array = pair }) catch return error.OutOfMemory;
    }
    return result;
}

/// `hash.merge(other)`: a new hash combining this hash's entries with
/// `other`'s (other wins on conflict). Neither input is modified. Keys are
/// deep-copied so the result owns its storage independently.
pub fn merge(allocator: std.mem.Allocator, table: *const Table, other: *const Table) Error!*Table {
    const result = try copy(allocator, table);
    result.entries.ensureUnusedCapacity(allocator, other.entries.count()) catch return error.OutOfMemory;
    var other_iter = other.entries.iterator();
    while (other_iter.next()) |entry| {
        // An existing match reuses the stored key buffer, so a fresh copy
        // would be orphaned; only deep-copy genuinely new keys.
        if (result.entries.getPtr(entry.key_ptr.*)) |existing| {
            existing.* = entry.value_ptr.*;
            continue;
        }
        const key_copy = try cloneKey(allocator, entry.key_ptr.*);
        result.entries.put(allocator, key_copy, entry.value_ptr.*) catch return error.OutOfMemory;
    }
    return result;
}

/// `Object#dup`/`#clone` for a Hash: a new hash with the same entries,
/// independent of `table` — mutating one afterward doesn't affect the other.
pub fn copy(allocator: std.mem.Allocator, table: *const Table) Error!*Table {
    const result = try create(allocator);
    // Cloning copies the entries and their index in one go, with no
    // rehashing; each key then gets its own buffer. A copy has the same
    // bytes, so it hashes the same and the index stays valid.
    result.entries = table.entries.clone(allocator) catch return error.OutOfMemory;
    for (result.entries.keys()) |*key| key.* = try cloneKey(allocator, key.*);
    return result;
}

/// A copy of `table` without the keys in `removed` (`Hash#except`), which a hash
/// pattern's `**rest` binds.
pub fn without(allocator: std.mem.Allocator, table: *const Table, removed: []const Value) Error!*Table {
    const result = try copy(allocator, table);
    for (removed) |key| _ = try delete(result, allocator, key);
    return result;
}

/// `hash.merge!(other)`: merge `other` into this hash in place, deep-copying
/// keys so the receiver stays the sole owner of its key buffers.
pub fn mergeInPlace(table: *Table, allocator: std.mem.Allocator, other: *const Table) Error!void {
    var it = other.entries.iterator();
    while (it.next()) |entry| {
        if (table.entries.getPtr(entry.key_ptr.*)) |existing| {
            existing.* = entry.value_ptr.*;
            continue;
        }
        const key_copy = try cloneKey(allocator, entry.key_ptr.*);
        table.entries.put(allocator, key_copy, entry.value_ptr.*) catch return error.OutOfMemory;
    }
}

/// Deep-copy an encoded key buffer so the destination map owns its own copy,
/// independent of the source map's lifetime.
fn cloneKey(allocator: std.mem.Allocator, key: []const u8) Error![]const u8 {
    return allocator.dupe(u8, key) catch return error.OutOfMemory;
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

/// Free everything a test hash owns: the per-entry encoded key buffers (the
/// backing map references, not copies, its keys), the map's internal storage,
/// and the map struct itself.
fn deinitTable(table: *Table, allocator: std.mem.Allocator) void {
    for (table.entries.keys()) |key| allocator.free(key);
    table.entries.deinit(allocator);
    allocator.destroy(table);
}

test "get/set: symbol and string keys round-trip and stay distinct" {
    const alloc = std.testing.allocator;
    const table = try create(alloc);
    defer deinitTable(table, alloc);

    _ = try set(table, alloc, .{ .symbol = "a" }, .{ .integer = 1 });
    _ = try set(table, alloc, .{ .string = "a" }, .{ .integer = 2 });
    _ = try set(table, alloc, .{ .symbol = "b" }, .{ .integer = 3 });

    try std.testing.expectEqual(@as(i64, 1), (try get(table, alloc, .{ .symbol = "a" })).?.integer);
    try std.testing.expectEqual(@as(i64, 2), (try get(table, alloc, .{ .string = "a" })).?.integer);
    try std.testing.expectEqual(@as(i64, 3), (try get(table, alloc, .{ .symbol = "b" })).?.integer);
    try std.testing.expectEqual(@as(?Value, null), try get(table, alloc, .{ .symbol = "missing" }));
    try std.testing.expectEqual(@as(usize, 3), length(table));
}

test "set: overwriting an existing key replaces the value" {
    const alloc = std.testing.allocator;
    const h = try create(alloc);
    defer deinitTable(h, alloc);

    _ = try set(h, alloc, .{ .integer = 1 }, .{ .string = "one" });
    _ = try set(h, alloc, .{ .integer = 1 }, .{ .string = "uno" });
    try std.testing.expectEqualStrings("uno", (try get(h, alloc, .{ .integer = 1 })).?.string);
    try std.testing.expectEqual(@as(usize, 1), length(h));
}

test "get/set: scalar key types are distinct" {
    const alloc = std.testing.allocator;
    const h = try create(alloc);
    defer deinitTable(h, alloc);

    _ = try set(h, alloc, .{ .integer = 1 }, .{ .string = "int" });
    _ = try set(h, alloc, .{ .float = 1.0 }, .{ .string = "float" });
    _ = try set(h, alloc, .{ .boolean = true }, .{ .string = "bool" });
    _ = try set(h, alloc, .{ .nil = {} }, .{ .string = "nil" });

    try std.testing.expectEqualStrings("int", (try get(h, alloc, .{ .integer = 1 })).?.string);
    try std.testing.expectEqualStrings("float", (try get(h, alloc, .{ .float = 1.0 })).?.string);
    try std.testing.expectEqualStrings("bool", (try get(h, alloc, .{ .boolean = true })).?.string);
    try std.testing.expectEqualStrings("nil", (try get(h, alloc, .{ .nil = {} })).?.string);
}

test "get/set: unsupported key types are a TypeMismatch" {
    const alloc = std.testing.allocator;
    const h = try create(alloc);
    defer deinitTable(h, alloc);

    const list = try array.create(alloc);
    defer {
        list.deinit(alloc);
        alloc.destroy(list);
    }
    try std.testing.expectError(error.TypeMismatch, set(h, alloc, .{ .array = list }, .{ .integer = 1 }));
    try std.testing.expectError(error.TypeMismatch, get(h, alloc, .{ .array = list }));
}

test "hasKey/hasValue: membership by encoded key and structural value" {
    const alloc = std.testing.allocator;
    const h = try create(alloc);
    defer deinitTable(h, alloc);

    _ = try set(h, alloc, .{ .symbol = "x" }, .{ .integer = 42 });
    try std.testing.expect(try hasKey(h, alloc, .{ .symbol = "x" }));
    try std.testing.expect(!(try hasKey(h, alloc, .{ .symbol = "y" })));
    try std.testing.expect(!(try hasKey(h, alloc, .{ .string = "x" })));
    try std.testing.expect(hasValue(h, .{ .integer = 42 }));
    try std.testing.expect(!hasValue(h, .{ .integer = 7 }));
    try std.testing.expect(!hasValue(h, .{ .string = "42" }));
}

test "delete: removes the entry and returns the value; missing is null" {
    const alloc = std.testing.allocator;
    const h = try create(alloc);
    defer deinitTable(h, alloc);

    _ = try set(h, alloc, .{ .integer = 1 }, .{ .string = "a" });
    _ = try set(h, alloc, .{ .integer = 2 }, .{ .string = "b" });

    try std.testing.expectEqualStrings("a", (try delete(h, alloc, .{ .integer = 1 })).?.string);
    try std.testing.expectEqual(@as(?Value, null), try delete(h, alloc, .{ .integer = 1 }));
    try std.testing.expectEqual(@as(usize, 1), length(h));
    try std.testing.expectEqualStrings("b", (try get(h, alloc, .{ .integer = 2 })).?.string);
}

test "fetch: returns the value; a missing key raises KeyError" {
    const alloc = std.testing.allocator;
    const h = try create(alloc);
    defer deinitTable(h, alloc);

    _ = try set(h, alloc, .{ .symbol = "a" }, .{ .integer = 1 });
    try std.testing.expectEqual(@as(i64, 1), (try fetch(h, alloc, .{ .symbol = "a" })).integer);
    try std.testing.expectError(error.KeyError, fetch(h, alloc, .{ .symbol = "z" }));
    try std.testing.expectError(error.KeyError, fetch(h, alloc, .{ .string = "a" }));
}

test "dig: descends through nested hashes and arrays; missing steps are null" {
    const alloc = std.testing.allocator;
    const outer = try create(alloc);
    defer deinitTable(outer, alloc);
    const inner = try create(alloc);
    defer deinitTable(inner, alloc);
    const list = try array.create(alloc);
    defer {
        list.deinit(alloc);
        alloc.destroy(list);
    }
    try list.appendSlice(alloc, &.{ .{ .integer = 10 }, .{ .integer = 20 } });

    _ = try set(inner, alloc, .{ .symbol = "c" }, .{ .integer = 42 });
    _ = try set(inner, alloc, .{ .symbol = "arr" }, .{ .array = list });
    _ = try set(outer, alloc, .{ .symbol = "a" }, .{ .hash = inner });
    _ = try set(outer, alloc, .{ .symbol = "s" }, .{ .string = "oops" });

    try std.testing.expectEqual(@as(i64, 42), (try dig(alloc, outer, &.{ .{ .symbol = "a" }, .{ .symbol = "c" } })).?.integer);
    try std.testing.expectEqual(@as(i64, 20), (try dig(alloc, outer, &.{ .{ .symbol = "a" }, .{ .symbol = "arr" }, .{ .integer = 1 } })).?.integer);
    try std.testing.expectEqual(@as(?Value, null), try dig(alloc, outer, &.{ .{ .symbol = "a" }, .{ .symbol = "missing" } }));
    try std.testing.expectEqual(@as(?Value, null), try dig(alloc, outer, &.{ .{ .symbol = "s" }, .{ .symbol = "x" } }));
    try std.testing.expectEqual(@as(?Value, null), try dig(alloc, outer, &.{ .{ .symbol = "missing" }, .{ .symbol = "x" } }));
    try std.testing.expectEqual(@as(?Value, null), try dig(alloc, outer, &.{ .{ .symbol = "a" }, .{ .string = "c" } }));
}

test "clear: empties the map but keeps it usable" {
    const alloc = std.testing.allocator;
    const h = try create(alloc);
    defer deinitTable(h, alloc);

    _ = try set(h, alloc, .{ .symbol = "a" }, .{ .integer = 1 });
    _ = try set(h, alloc, .{ .symbol = "b" }, .{ .integer = 2 });
    clear(h, alloc);
    try std.testing.expect(isEmpty(h));
    try std.testing.expectEqual(@as(usize, 0), length(h));
    _ = try set(h, alloc, .{ .symbol = "c" }, .{ .integer = 3 });
    try std.testing.expectEqual(@as(i64, 3), (try get(h, alloc, .{ .symbol = "c" })).?.integer);
}

test "keys/values/to_array: preserve insertion order and key types" {
    const alloc = std.testing.allocator;
    const h = try create(alloc);
    defer deinitTable(h, alloc);

    _ = try set(h, alloc, .{ .symbol = "a" }, .{ .integer = 1 });
    _ = try set(h, alloc, .{ .string = "b" }, .{ .integer = 2 });
    _ = try set(h, alloc, .{ .integer = 3 }, .{ .integer = 3 });

    const ks = try keys(alloc, h);
    defer {
        ks.deinit(alloc);
        alloc.destroy(ks);
    }
    try std.testing.expectEqual(@as(usize, 3), ks.items.len);
    try std.testing.expect(ks.items[0] == .symbol and std.mem.eql(u8, ks.items[0].symbol, "a"));
    try std.testing.expect(ks.items[1] == .string and std.mem.eql(u8, ks.items[1].string, "b"));
    try std.testing.expectEqual(@as(i64, 3), ks.items[2].integer);

    const vals = try values(alloc, h);
    defer {
        vals.deinit(alloc);
        alloc.destroy(vals);
    }
    try std.testing.expectEqual(@as(i64, 1), vals.items[0].integer);
    try std.testing.expectEqual(@as(i64, 2), vals.items[1].integer);
    try std.testing.expectEqual(@as(i64, 3), vals.items[2].integer);

    const pairs = try toArray(alloc, h);
    defer {
        for (pairs.items) |pair| {
            pair.array.deinit(alloc);
            alloc.destroy(pair.array);
        }
        pairs.deinit(alloc);
        alloc.destroy(pairs);
    }
    try std.testing.expectEqual(@as(usize, 3), pairs.items.len);
    for (pairs.items, 0..) |pair, i| {
        try std.testing.expect(pair == .array);
        try std.testing.expectEqual(@as(usize, 2), pair.array.items.len);
        try std.testing.expectEqual(vals.items[i].integer, pair.array.items[1].integer);
    }
}

test "merge: combines without mutating inputs; later wins on conflict" {
    const alloc = std.testing.allocator;
    const a = try create(alloc);
    defer deinitTable(a, alloc);
    const b = try create(alloc);
    defer deinitTable(b, alloc);

    _ = try set(a, alloc, .{ .symbol = "x" }, .{ .integer = 1 });
    _ = try set(a, alloc, .{ .symbol = "y" }, .{ .integer = 2 });
    _ = try set(b, alloc, .{ .symbol = "y" }, .{ .integer = 20 });
    _ = try set(b, alloc, .{ .symbol = "z" }, .{ .integer = 3 });

    const merged = try merge(alloc, a, b);
    defer deinitTable(merged, alloc);

    try std.testing.expectEqual(@as(usize, 3), length(merged));
    try std.testing.expectEqual(@as(i64, 1), (try get(merged, alloc, .{ .symbol = "x" })).?.integer);
    try std.testing.expectEqual(@as(i64, 20), (try get(merged, alloc, .{ .symbol = "y" })).?.integer);
    try std.testing.expectEqual(@as(i64, 3), (try get(merged, alloc, .{ .symbol = "z" })).?.integer);

    // The inputs are untouched.
    try std.testing.expectEqual(@as(i64, 2), (try get(a, alloc, .{ .symbol = "y" })).?.integer);
    try std.testing.expectEqual(@as(usize, 2), length(a));
    try std.testing.expectEqual(@as(usize, 2), length(b));
}

test "merge_in_place mutates the receiver" {
    const alloc = std.testing.allocator;
    const a = try create(alloc);
    defer deinitTable(a, alloc);
    const b = try create(alloc);
    defer deinitTable(b, alloc);

    _ = try set(a, alloc, .{ .symbol = "x" }, .{ .integer = 1 });
    _ = try set(b, alloc, .{ .symbol = "y" }, .{ .integer = 2 });

    try mergeInPlace(a, alloc, b);
    try std.testing.expectEqual(@as(usize, 2), length(a));
    try std.testing.expectEqual(@as(i64, 2), (try get(a, alloc, .{ .symbol = "y" })).?.integer);
}

test "decode_key: round-trips numeric and boolean keys" {
    try std.testing.expectEqual(@as(i64, -7), decodeKey(&.{ 0x02, 0xf9, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }).integer);
    try std.testing.expect(decodeKey(&.{ 0x04, 0x01 }).boolean);
    try std.testing.expect(!decodeKey(&.{ 0x04, 0x00 }).boolean);
    try std.testing.expect(decodeKey(&.{0x05}) == .nil);
}
