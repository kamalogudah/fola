//! Pure Array operations for the Fola runtime.
//!
//! An Array value points at a heap-allocated `value.Array` (a
//! `std.ArrayList(Value)`), giving Ruby reference semantics: aliasing shares
//! the backing list and in-place mutation is visible through every alias.
//! The helpers here implement the element/allocation logic behind the Array
//! builtin methods; `eval.zig`'s `evalArrayCall` dispatches method calls to
//! them. They never touch AST nodes or environments, so they are unit-tested
//! directly from this file.

const std = @import("std");
const profiler = @import("profiler.zig");
const value = @import("value");

const Value = value.Value;
const List = value.Array;

/// Errors the Array helpers return; `eval.zig` maps each to the Ruby exception
/// of the same name (`TypeMismatch` is `TypeError`).
pub const Error = error{ OutOfMemory, TypeMismatch, ArgumentError, IndexError };

/// Allocate a fresh empty list.
pub fn create(allocator: std.mem.Allocator) Error!*List {
    const list = allocator.create(List) catch return error.OutOfMemory;
    list.* = .empty;
    profiler.noteObject("Array", @sizeOf(List));
    return list;
}

/// A new list holding copies of `items`.
pub fn copy(allocator: std.mem.Allocator, items: []const Value) Error!*List {
    const list = try create(allocator);
    // Exactly as much room as needed: a copy is usually not appended to.
    list.ensureTotalCapacityPrecise(allocator, items.len) catch return error.OutOfMemory;
    list.appendSliceAssumeCapacity(items);
    return list;
}

/// Where a multiple assignment (`a, *b, c = list`) splits `len` values:
/// `lefts` targets take the first ones, `rights` targets the last ones not
/// already taken (any left over get `nil`), and the splat gets
/// `rest_start..rest_end`. Shared by the tree-walker and the VM's
/// `destructure`.
pub fn splitForTargets(len: usize, lefts: usize, rights: usize) struct { rest_start: usize, rest_end: usize } {
    const rest_start = @min(lefts, len);
    return .{ .rest_start = rest_start, .rest_end = len - @min(rights, len - rest_start) };
}

test "splitForTargets gives lefts first, then rights, and the rest between" {
    const a = splitForTargets(5, 1, 1); // a, *b, c = [1, 2, 3, 4, 5]
    try std.testing.expectEqual(@as(usize, 1), a.rest_start);
    try std.testing.expectEqual(@as(usize, 4), a.rest_end);
    const b = splitForTargets(2, 1, 2); // a, *b, c, d = [1, 2]: c = 2, d = nil
    try std.testing.expectEqual(@as(usize, 1), b.rest_start);
    try std.testing.expectEqual(@as(usize, 1), b.rest_end);
    const c = splitForTargets(0, 2, 1);
    try std.testing.expectEqual(@as(usize, 0), c.rest_start);
    try std.testing.expectEqual(@as(usize, 0), c.rest_end);
}

/// Normalize a Ruby-style index: negatives count back from the end. Returns
/// null when the normalized index falls outside `0..len`.
pub fn normalizeIndex(len: usize, index: i64) ?usize {
    const i: i128 = index;
    const n: i128 = @intCast(len);
    const wrapped = if (i < 0) i + n else i;
    if (wrapped < 0 or wrapped >= n) return null;
    return @intCast(wrapped);
}

/// `array[index]`: `nil` when the index is out of bounds.
pub fn at(items: []const Value, index: i64) Value {
    const i = normalizeIndex(items.len, index) orelse return .{ .nil = {} };
    return items[i];
}

/// `array[index] = val`: grows the list with `nil`s when the positive index
/// is past the end; a negative index that falls before the start is an
/// `IndexError`. Returns `val`, matching Ruby's assignment value.
pub fn set(list: *List, allocator: std.mem.Allocator, index: i64, val: Value) Error!Value {
    if (index < 0) {
        const i = normalizeIndex(list.items.len, index) orelse return error.IndexError;
        list.items[i] = val;
        return val;
    }
    const i: usize = @intCast(index);
    while (list.items.len <= i) {
        list.append(allocator, .{ .nil = {} }) catch return error.OutOfMemory;
    }
    list.items[i] = val;
    return val;
}

/// First index of an element `equals`-equal to `needle`, or null.
pub fn indexOf(items: []const Value, needle: Value) ?usize {
    for (items, 0..) |item, i| {
        if (item.equals(needle)) return i;
    }
    return null;
}

/// `array.include?(needle)`, by structural equality.
pub fn includes(items: []const Value, needle: Value) bool {
    return indexOf(items, needle) != null;
}

/// In-place stable sort by `Value.compare` order (numeric or string).
/// Mixed or non-comparable element types are a `TypeMismatch`.
pub fn sort(items: []Value) error{TypeMismatch}!void {
    const Context = struct {
        failed: bool = false,
        fn lessThan(ctx: *@This(), a: Value, b: Value) bool {
            if (ctx.failed) return false;
            const order = a.compare(b) catch {
                ctx.failed = true;
                return false;
            };
            return order == .lt;
        }
    };
    var ctx: Context = .{};
    std.sort.block(Value, items, &ctx, Context.lessThan);
    if (ctx.failed) return error.TypeMismatch;
}

/// A hash consistent with `Value.equals`: values it calls equal hash the
/// same. Numbers compare equal across Integer, big Integer and Float
/// (`1 == 1.0`), so any number with an exact `i64` value hashes as that
/// Integer and every other number shares one hash. Arrays, Hashes and other
/// values all share another (comparing those stays linear, as before).
const EqualsContext = struct {
    pub fn hash(_: EqualsContext, v: Value) u64 {
        var hasher = std.hash.Wyhash.init(0);
        switch (v) {
            .integer => |i| hashInteger(&hasher, i),
            .big_integer => |b| if (b.managed.toConst().toInt(i64)) |i| hashInteger(&hasher, i) else |_| hasher.update("n"),
            .float => |f| if (exactInteger(f)) |i| hashInteger(&hasher, i) else hasher.update("n"),
            .string => |bytes| {
                hasher.update("s");
                hasher.update(bytes);
            },
            .symbol => |bytes| {
                hasher.update("y");
                hasher.update(bytes);
            },
            .boolean => |b| hasher.update(if (b) "t" else "f"),
            .nil => hasher.update("0"),
            else => hasher.update("o"),
        }
        return hasher.final();
    }
    pub fn eql(_: EqualsContext, a: Value, b: Value) bool {
        return a.equals(b);
    }
    fn hashInteger(hasher: *std.hash.Wyhash, i: i64) void {
        hasher.update("i");
        hasher.update(std.mem.asBytes(&i));
    }
    fn exactInteger(f: f64) ?i64 {
        if (!(f >= -0x1p63 and f < 0x1p63) or @trunc(f) != f) return null;
        return @intFromFloat(f);
    }
};

/// `array.uniq`: a new list keeping the first occurrence of each element
/// (by structural equality).
pub fn uniq(allocator: std.mem.Allocator, items: []const Value) Error!*List {
    const result = try create(allocator);
    // A linear scan beats setting up a hash set for short arrays.
    if (items.len <= 16) {
        for (items) |item| {
            if (!includes(result.items, item)) result.append(allocator, item) catch return error.OutOfMemory;
        }
        return result;
    }
    var seen: std.HashMapUnmanaged(Value, void, EqualsContext, std.hash_map.default_max_load_percentage) = .empty;
    defer seen.deinit(allocator);
    seen.ensureTotalCapacity(allocator, @intCast(items.len)) catch return error.OutOfMemory;
    for (items) |item| {
        if (seen.getOrPutAssumeCapacity(item).found_existing) continue;
        result.append(allocator, item) catch return error.OutOfMemory;
    }
    return result;
}

/// `array.compact`: a new list with all `nil` elements removed.
pub fn compact(allocator: std.mem.Allocator, items: []const Value) Error!*List {
    const result = try create(allocator);
    for (items) |item| {
        if (item != .nil) {
            result.append(allocator, item) catch return error.OutOfMemory;
        }
    }
    return result;
}

/// `array.reverse`: a new list with the elements in reverse order.
pub fn reverse(allocator: std.mem.Allocator, items: []const Value) Error!*List {
    const result = try copy(allocator, items);
    std.mem.reverse(Value, result.items);
    return result;
}

/// Recursive `array.flatten`: append every element of `items` to `dest`,
/// expanding nested arrays. A `depth` of zero keeps nested arrays intact;
/// negative flattens without limit.
pub fn flattenInto(dest: *List, allocator: std.mem.Allocator, items: []const Value, depth: i64) Error!void {
    for (items) |item| {
        switch (item) {
            .array => |inner| {
                if (depth == 0) {
                    dest.append(allocator, item) catch return error.OutOfMemory;
                } else {
                    try flattenInto(dest, allocator, inner.items, depth - 1);
                }
            },
            else => dest.append(allocator, item) catch return error.OutOfMemory,
        }
    }
}

/// `array.join(separator)`: recursively expand nested arrays and interleave
/// `separator` between every pair of scalar elements, rendering each scalar
/// with `writeToS` (`nil` becomes the empty string, like Ruby's `to_s`).
pub fn join(allocator: std.mem.Allocator, items: []const Value, separator: []const u8) Error!Value {
    var out: std.Io.Writer.Allocating = .init(allocator);
    var first = true;
    joinInto(&out.writer, items, separator, &first, allocator) catch return error.OutOfMemory;
    const s = out.toOwnedSlice() catch return error.OutOfMemory;
    return .{ .string = s };
}

fn joinInto(writer: *std.Io.Writer, items: []const Value, separator: []const u8, first: *bool, allocator: std.mem.Allocator) error{ WriteFailed, OutOfMemory }!void {
    for (items) |item| {
        switch (item) {
            .array => |inner| try joinInto(writer, inner.items, separator, first, allocator),
            else => {
                if (!first.*) try writer.writeAll(separator);
                first.* = false;
                try writeToS(writer, item, allocator);
            },
        }
    }
}

/// `array.split(separator)`: chunk the elements between occurrences of
/// `separator` into sub-arrays. Trailing empty chunks are dropped, matching
/// `String#split`.
pub fn split(allocator: std.mem.Allocator, items: []const Value, separator: Value) Error!*List {
    const result = try create(allocator);
    var chunk = try create(allocator);
    for (items) |item| {
        if (item.equals(separator)) {
            result.append(allocator, .{ .array = chunk }) catch return error.OutOfMemory;
            chunk = try create(allocator);
        } else {
            chunk.append(allocator, item) catch return error.OutOfMemory;
        }
    }
    if (chunk.items.len > 0) {
        result.append(allocator, .{ .array = chunk }) catch return error.OutOfMemory;
    } else {
        chunk.deinit(allocator);
        allocator.destroy(chunk);
    }
    return result;
}

/// Mutating filters used by bang variants.
pub fn compactInPlace(items: *List) void {
    var write: usize = 0;
    for (items.items) |item| if (item != .nil) { items.items[write] = item; write += 1; };
    items.items.len = write;
}

/// `Array#flatten!`: replace `items` with its fully flattened contents.
pub fn flattenInPlace(items: *List, allocator: std.mem.Allocator) Error!void {
    const result = try create(allocator);
    try flattenInto(result, allocator, items.items, -1);
    items.clearRetainingCapacity();
    items.appendSlice(allocator, result.items) catch return error.OutOfMemory;
}

/// `Array#uniq!`: drop later duplicates (by `==`), keeping first occurrences
/// in order.
pub fn uniqInPlace(items: *List) void {
    var write: usize = 0;
    var i: usize = 0;
    while (i < items.items.len) : (i += 1) {
        if (indexOf(items.items[0..write], items.items[i]) == null) { items.items[write] = items.items[i]; write += 1; }
    }
    items.items.len = write;
}

/// `Array#&` (`intersection_mode`) or `Array#|`: a new list without
/// duplicates, in first-occurrence order. Intersection keeps the elements of
/// `left` also in `right`; union is `left` followed by the new elements of `right`.
pub fn setOperation(allocator: std.mem.Allocator, left: []const Value, right: []const Value, intersection_mode: bool) Error!*List {
    const result = try create(allocator);
    if (intersection_mode) {
        for (left) |item| if (includes(right, item) and !includes(result.items, item)) result.append(allocator, item) catch return error.OutOfMemory;
    } else {
        for (left) |item| if (!includes(result.items, item)) result.append(allocator, item) catch return error.OutOfMemory;
        for (right) |item| if (!includes(result.items, item)) result.append(allocator, item) catch return error.OutOfMemory;
    }
    return result;
}

/// `Array#rotate(count)`: a copy rotated left by `count` (right when
/// negative), modulo the length.
pub fn rotate(allocator: std.mem.Allocator, items: []const Value, count: i64) Error!*List {
    const result = try copy(allocator, items);
    if (result.items.len == 0) return result;
    const n: i64 = @intCast(result.items.len);
    const normalized = @mod(count, n);
    const shift: usize = @intCast(if (normalized < 0) normalized + n else normalized);
    if (shift != 0) {
        std.mem.reverse(Value, result.items[0..shift]);
        std.mem.reverse(Value, result.items[shift..]);
        std.mem.reverse(Value, result.items);
    }
    return result;
}

/// `Array#transpose`: rows become columns. Every row must be an Array
/// (`TypeMismatch`) of the same length (`ArgumentError`).
pub fn transpose(allocator: std.mem.Allocator, rows: []const Value) Error!*List {
    if (rows.len == 0) return create(allocator);
    var width: usize = 0;
    var initialized = false;
    for (rows) |row| switch (row) {
        .array => |a| {
            if (!initialized) { width = a.items.len; initialized = true; } else if (width != a.items.len) return error.ArgumentError;
        },
        else => return error.TypeMismatch,
    };
    const result = try create(allocator);
    for (0..width) |column| {
        const out = try create(allocator);
        for (rows) |row| out.append(allocator, row.array.items[column]) catch return error.OutOfMemory;
        result.append(allocator, .{ .array = out }) catch return error.OutOfMemory;
    }
    return result;
}

fn appendTuple(allocator: std.mem.Allocator, result: *List, tuple: []const Value) Error!void {
    const copy_tuple = try copy(allocator, tuple);
    result.append(allocator, .{ .array = copy_tuple }) catch return error.OutOfMemory;
}

fn combinationsRec(allocator: std.mem.Allocator, result: *List, items: []const Value, choose: usize, start: usize, tuple: *List) Error!void {
    if (tuple.items.len == choose) return appendTuple(allocator, result, tuple.items);
    var i = start;
    while (i < items.len) : (i += 1) { tuple.append(allocator, items[i]) catch return error.OutOfMemory; try combinationsRec(allocator, result, items, choose, i + 1, tuple); _ = tuple.pop(); }
}

/// `Array#combination(choose).to_a`: every `choose`-element subset, in index
/// order. Choosing 0 gives one empty tuple; more than the length gives none.
pub fn combination(allocator: std.mem.Allocator, items: []const Value, choose: i64) Error!*List {
    const result = try create(allocator);
    // A negative size has no combinations.
    if (choose < 0) return result;
    const k: usize = @intCast(choose);
    if (k == 0) { const empty = [_]Value{}; try appendTuple(allocator, result, &empty); return result; }
    if (k <= items.len) { const tuple = try create(allocator); try combinationsRec(allocator, result, items, k, 0, tuple); }
    return result;
}

fn permutationsRec(allocator: std.mem.Allocator, result: *List, items: []const Value, used: []bool, tuple: *List) Error!void {
    if (tuple.items.len == items.len) return appendTuple(allocator, result, tuple.items);
    for (items, 0..) |item, i| if (!used[i]) { used[i] = true; tuple.append(allocator, item) catch return error.OutOfMemory; try permutationsRec(allocator, result, items, used, tuple); _ = tuple.pop(); used[i] = false; };
}

/// `Array#permutation.to_a`: every ordering of all the elements.
pub fn permutation(allocator: std.mem.Allocator, items: []const Value) Error!*List {
    const result = try create(allocator);
    const used = allocator.alloc(bool, items.len) catch return error.OutOfMemory;
    @memset(used, false);
    const tuple = try create(allocator);
    try permutationsRec(allocator, result, items, used, tuple);
    return result;
}

/// `Array#product`: the Cartesian product of `arrays`, varying the last fastest.
pub fn product(allocator: std.mem.Allocator, arrays: []const *List) Error!*List {
    const result = try create(allocator);
    const tuple = try create(allocator);
    const rec = struct { fn go(a: std.mem.Allocator, out: *List, sources: []const *List, level: usize, tuple_: *List) Error!void {
        if (level == sources.len) return appendTuple(a, out, tuple_.items);
        for (sources[level].items) |item| { tuple_.append(a, item) catch return error.OutOfMemory; try go(a, out, sources, level + 1, tuple_); _ = tuple_.pop(); }
    } };
    try rec.go(allocator, result, arrays, 0, tuple);
    return result;
}

/// `Array#zip`: one row per element of `items`, followed by the element at
/// the same index of each of `others` (nil past their end).
pub fn zip(allocator: std.mem.Allocator, items: []const Value, others: []const *List) Error!*List {
    const result = try create(allocator);
    for (items, 0..) |item, i| {
        const row = try create(allocator);
        row.append(allocator, item) catch return error.OutOfMemory;
        for (others) |other| row.append(allocator, if (i < other.items.len) other.items[i] else .{ .nil = {} }) catch return error.OutOfMemory;
        result.append(allocator, .{ .array = row }) catch return error.OutOfMemory;
    }
    return result;
}

/// `Array#pack` for Integer elements: `C`/`c` (8-bit), `n` (16-bit big
/// endian), `N` (32-bit big endian) and `x` (a NUL byte, consuming nothing).
/// Whitespace is ignored; any other directive is an `ArgumentError`.
pub fn pack(allocator: std.mem.Allocator, items: []const Value, format: []const u8) Error!Value {
    var out: std.ArrayList(u8) = .empty;
    var item_index: usize = 0;
    var i: usize = 0;
    while (i < format.len) : (i += 1) {
        const code = format[i];
        if (code == ' ' or code == '\t' or code == '\n') continue;
        if (code == 'x') { out.append(allocator, 0) catch return error.OutOfMemory; continue; }
        if (item_index >= items.len) return error.ArgumentError;
        const number: i64 = switch (items[item_index]) { .integer => |v| v, else => return error.TypeMismatch };
        item_index += 1;
        switch (code) {
            'C', 'c' => out.append(allocator, @truncate(@as(u64, @bitCast(number)))) catch return error.OutOfMemory,
            'n' => { out.append(allocator, @truncate(@as(u64, @bitCast(number)) >> 8)) catch return error.OutOfMemory; out.append(allocator, @truncate(@as(u64, @bitCast(number)))) catch return error.OutOfMemory; },
            'N' => { out.append(allocator, @truncate(@as(u64, @bitCast(number)) >> 24)) catch return error.OutOfMemory; out.append(allocator, @truncate(@as(u64, @bitCast(number)) >> 16)) catch return error.OutOfMemory; out.append(allocator, @truncate(@as(u64, @bitCast(number)) >> 8)) catch return error.OutOfMemory; out.append(allocator, @truncate(@as(u64, @bitCast(number)))) catch return error.OutOfMemory; },
            else => return error.ArgumentError,
        }
    }
    return .{ .string = out.toOwnedSlice(allocator) catch return error.OutOfMemory };
}

/// Render a scalar in `to_s` form (used by `join`): strings and symbols raw,
/// `nil` empty, other values as `#<TypeName>`.
pub fn writeToS(writer: *std.Io.Writer, val: Value, allocator: std.mem.Allocator) error{ WriteFailed, OutOfMemory }!void {
    switch (val) {
        .integer => |v| try writer.print("{d}", .{v}),
        .big_integer => |v| {
            const s = v.managed.toString(allocator, 10, .lower) catch return error.OutOfMemory;
            defer allocator.free(s);
            try writer.writeAll(s);
        },
        .float => |v| try writer.print("{d}", .{v}),
        .string => |v| try writer.writeAll(v),
        .symbol => |v| try writer.writeAll(v),
        .boolean => |v| try writer.writeAll(if (v) "true" else "false"),
        .nil => {},
        else => try writer.print("#<{s}>", .{val.typeName()}),
    }
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

fn expectElements(expected: []const i64, list: *List) !void {
    try std.testing.expectEqual(expected.len, list.items.len);
    for (expected, 0..) |e, i| {
        try std.testing.expectEqual(e, list.items[i].integer);
    }
}

test "normalizeIndex: negatives wrap, out-of-bounds is null" {
    try std.testing.expectEqual(@as(?usize, 0), normalizeIndex(3, 0));
    try std.testing.expectEqual(@as(?usize, 2), normalizeIndex(3, -1));
    try std.testing.expectEqual(@as(?usize, 0), normalizeIndex(3, -3));
    try std.testing.expectEqual(@as(?usize, null), normalizeIndex(3, 3));
    try std.testing.expectEqual(@as(?usize, null), normalizeIndex(3, -4));
    try std.testing.expectEqual(@as(?usize, null), normalizeIndex(0, 0));
}

test "at: in-bounds reads, negative wrap, out-of-bounds is nil" {
    const items = [_]Value{ .{ .integer = 1 }, .{ .integer = 2 }, .{ .integer = 3 } };
    try std.testing.expectEqual(@as(i64, 1), at(&items, 0).integer);
    try std.testing.expectEqual(@as(i64, 3), at(&items, -1).integer);
    try std.testing.expect(at(&items, 3) == .nil);
    try std.testing.expect(at(&items, -4) == .nil);
}

test "set: overwrite, grow with nils, negative wrap" {
    const alloc = std.testing.allocator;
    const list = try create(alloc);
    defer {
        list.deinit(alloc);
        alloc.destroy(list);
    }
    try list.append(alloc, .{ .integer = 1 });

    _ = try set(list, alloc, 0, .{ .integer = 10 });
    try std.testing.expectEqual(@as(i64, 10), list.items[0].integer);

    _ = try set(list, alloc, 2, .{ .integer = 30 });
    try std.testing.expectEqual(@as(usize, 3), list.items.len);
    try std.testing.expect(list.items[1] == .nil);
    try std.testing.expectEqual(@as(i64, 30), list.items[2].integer);

    _ = try set(list, alloc, -1, .{ .integer = 31 });
    try std.testing.expectEqual(@as(i64, 31), list.items[2].integer);

    try std.testing.expectError(error.IndexError, set(list, alloc, -4, .{ .integer = 0 }));
}

test "indexOf/includes: structural equality" {
    const items = [_]Value{ .{ .integer = 1 }, .{ .string = "two" }, .{ .boolean = true } };
    try std.testing.expectEqual(@as(?usize, 1), indexOf(&items, .{ .string = "two" }));
    try std.testing.expectEqual(@as(?usize, null), indexOf(&items, .{ .string = "three" }));
    try std.testing.expect(includes(&items, .{ .integer = 1 }));
    try std.testing.expect(!includes(&items, .{ .integer = 2 }));
}

test "sort: numeric and string order, mixed types mismatch" {
    const alloc = std.testing.allocator;
    const nums = try create(alloc);
    defer {
        nums.deinit(alloc);
        alloc.destroy(nums);
    }
    try nums.appendSlice(alloc, &.{ .{ .integer = 3 }, .{ .integer = 1 }, .{ .integer = 2 } });
    try sort(nums.items);
    try expectElements(&.{ 1, 2, 3 }, nums);

    const strs = try create(alloc);
    defer {
        strs.deinit(alloc);
        alloc.destroy(strs);
    }
    try strs.appendSlice(alloc, &.{ .{ .string = "b" }, .{ .string = "a" } });
    try sort(strs.items);
    try std.testing.expectEqualStrings("a", strs.items[0].string);
    try std.testing.expectEqualStrings("b", strs.items[1].string);

    var mixed = [_]Value{ .{ .integer = 1 }, .{ .boolean = true } };
    try std.testing.expectError(error.TypeMismatch, sort(&mixed));
}

test "uniq/compact/reverse produce new filtered lists" {
    const alloc = std.testing.allocator;
    const items = [_]Value{ .{ .integer = 1 }, .{ .nil = {} }, .{ .integer = 2 }, .{ .integer = 1 }, .{ .nil = {} } };

    const unique = try uniq(alloc, &items);
    defer {
        unique.deinit(alloc);
        alloc.destroy(unique);
    }
    try std.testing.expectEqual(@as(usize, 3), unique.items.len);
    try std.testing.expectEqual(@as(i64, 1), unique.items[0].integer);
    try std.testing.expect(unique.items[1] == .nil);
    try std.testing.expectEqual(@as(i64, 2), unique.items[2].integer);

    const compacted = try compact(alloc, &items);
    defer {
        compacted.deinit(alloc);
        alloc.destroy(compacted);
    }
    try expectElements(&.{ 1, 2, 1 }, compacted);

    const reversed = try reverse(alloc, &items);
    defer {
        reversed.deinit(alloc);
        alloc.destroy(reversed);
    }
    try std.testing.expect(reversed.items[0] == .nil);
    try std.testing.expectEqual(@as(i64, 1), reversed.items[1].integer);
    try std.testing.expectEqual(@as(i64, 2), reversed.items[2].integer);
}

test "flattenInto: full and depth-limited expansion" {
    const alloc = std.testing.allocator;
    const inner = try create(alloc);
    const middle = try create(alloc);
    const outer = try create(alloc);
    defer {
        inner.deinit(alloc);
        middle.deinit(alloc);
        outer.deinit(alloc);
        alloc.destroy(inner);
        alloc.destroy(middle);
        alloc.destroy(outer);
    }
    try inner.appendSlice(alloc, &.{ .{ .integer = 2 }, .{ .integer = 3 } });
    try middle.append(alloc, .{ .array = inner });
    try outer.appendSlice(alloc, &.{ .{ .integer = 1 }, .{ .array = middle } });

    const full = try create(alloc);
    defer {
        full.deinit(alloc);
        alloc.destroy(full);
    }
    try flattenInto(full, alloc, outer.items, -1);
    try expectElements(&.{ 1, 2, 3 }, full);

    const shallow = try create(alloc);
    defer {
        shallow.deinit(alloc);
        alloc.destroy(shallow);
    }
    try flattenInto(shallow, alloc, outer.items, 1);
    try std.testing.expectEqual(@as(usize, 2), shallow.items.len);
    try std.testing.expectEqual(@as(i64, 1), shallow.items[0].integer);
    try std.testing.expect(shallow.items[1] == .array);
    try expectElements(&.{ 2, 3 }, shallow.items[1].array);

    const zero = try create(alloc);
    defer {
        zero.deinit(alloc);
        alloc.destroy(zero);
    }
    try flattenInto(zero, alloc, outer.items, 0);
    try std.testing.expectEqual(@as(usize, 2), zero.items.len);
    try std.testing.expect(zero.items[1] == .array);
}

test "join: separators, nested arrays, and nil elements" {
    const alloc = std.testing.allocator;
    const inner = try create(alloc);
    const outer = try create(alloc);
    defer {
        inner.deinit(alloc);
        outer.deinit(alloc);
        alloc.destroy(inner);
        alloc.destroy(outer);
    }
    try inner.appendSlice(alloc, &.{ .{ .integer = 2 }, .{ .nil = {} } });
    try outer.appendSlice(alloc, &.{ .{ .integer = 1 }, .{ .array = inner }, .{ .string = "four" } });

    const joined = try join(alloc, outer.items, ", ");
    defer alloc.free(joined.string);
    try std.testing.expectEqualStrings("1, 2, , four", joined.string);

    const unseparated = try join(alloc, outer.items, "");
    defer alloc.free(unseparated.string);
    try std.testing.expectEqualStrings("12four", unseparated.string);
}

test "split: chunks between separators, trailing empties dropped" {
    const alloc = std.testing.allocator;
    const items = [_]Value{ .{ .integer = 1 }, .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 2 }, .{ .integer = 0 } };

    const parts = try split(alloc, &items, .{ .integer = 0 });
    defer {
        for (parts.items) |part| {
            part.array.deinit(alloc);
            alloc.destroy(part.array);
        }
        parts.deinit(alloc);
        alloc.destroy(parts);
    }
    try std.testing.expectEqual(@as(usize, 3), parts.items.len);
    try expectElements(&.{1}, parts.items[0].array);
    try std.testing.expectEqual(@as(usize, 0), parts.items[1].array.items.len);
    try expectElements(&.{2}, parts.items[2].array);

    const no_match = try split(alloc, &items, .{ .integer = 9 });
    defer {
        for (no_match.items) |part| {
            part.array.deinit(alloc);
            alloc.destroy(part.array);
        }
        no_match.deinit(alloc);
        alloc.destroy(no_match);
    }
    try std.testing.expectEqual(@as(usize, 1), no_match.items.len);
    try std.testing.expectEqual(items.len, no_match.items[0].array.items.len);
}

test "writeToS: scalar rendering for join" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeToS(&w, .{ .integer = 42 }, std.testing.allocator);
    try writeToS(&w, .{ .string = "ab" }, std.testing.allocator);
    try writeToS(&w, .{ .symbol = "c" }, std.testing.allocator);
    try writeToS(&w, .{ .boolean = true }, std.testing.allocator);
    try writeToS(&w, .{ .nil = {} }, std.testing.allocator);
    try std.testing.expectEqualStrings("42abctrue", w.buffered());
}


test "advanced array combinatorics and set operations" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const allocator = arena_impl.allocator();
    const inner = try create(allocator);
    try inner.appendSlice(allocator, &.{ .{ .integer = 2 }, .{ .integer = 3 } });
    const items = [_]Value{ .{ .integer = 1 }, .{ .array = inner } };
    const flattened = try create(allocator);
    try flattenInto(flattened, allocator, &items, -1);
    try expectElements(&.{ 1, 2, 3 }, flattened);

    const left = [_]Value{ .{ .integer = 1 }, .{ .integer = 2 }, .{ .integer = 2 } };
    const right = [_]Value{ .{ .integer = 2 }, .{ .integer = 3 } };
    const common = try setOperation(allocator, &left, &right, true);
    try expectElements(&.{2}, common);
    const combined = try setOperation(allocator, &left, &right, false);
    try expectElements(&.{ 1, 2, 3 }, combined);

    const combinations = try combination(allocator, &.{ .{ .integer = 1 }, .{ .integer = 2 }, .{ .integer = 3 } }, 2);
    try std.testing.expectEqual(@as(usize, 3), combinations.items.len);
    const permutations = try permutation(allocator, &.{ .{ .integer = 1 }, .{ .integer = 2 }, .{ .integer = 3 } });
    try std.testing.expectEqual(@as(usize, 6), permutations.items.len);
}

fn ints(comptime values: []const i64) [values.len]Value {
    var out: [values.len]Value = undefined;
    for (values, 0..) |v, i| out[i] = .{ .integer = v };
    return out;
}

test "compactInPlace and uniqInPlace filter in place, keeping order" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const allocator = arena_impl.allocator();
    const list = try create(allocator);
    try list.appendSlice(allocator, &.{ .{ .integer = 1 }, .{ .nil = {} }, .{ .integer = 2 }, .{ .nil = {} } });
    compactInPlace(list);
    try expectElements(&.{ 1, 2 }, list);

    const dupes = try copy(allocator, &ints(&.{ 3, 1, 3, 2, 1 }));
    uniqInPlace(dupes);
    try expectElements(&.{ 3, 1, 2 }, dupes);

    const nested = try create(allocator);
    try nested.appendSlice(allocator, &.{ .{ .integer = 1 }, .{ .array = try copy(allocator, &ints(&.{ 2, 3 })) } });
    try flattenInPlace(nested, allocator);
    try expectElements(&.{ 1, 2, 3 }, nested);
}

test "rotate: left for positive counts, right for negative, modulo the length" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const allocator = arena_impl.allocator();
    const items = ints(&.{ 1, 2, 3, 4 });
    try expectElements(&.{ 2, 3, 4, 1 }, try rotate(allocator, &items, 1));
    try expectElements(&.{ 4, 1, 2, 3 }, try rotate(allocator, &items, -1));
    try expectElements(&.{ 3, 4, 1, 2 }, try rotate(allocator, &items, 6));
    try expectElements(&.{ 1, 2, 3, 4 }, try rotate(allocator, &items, 4));
    try expectElements(&.{}, try rotate(allocator, &.{}, 3));
}

test "transpose: rows to columns, rejecting ragged rows and non-arrays" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const allocator = arena_impl.allocator();
    const rows = [_]Value{ .{ .array = try copy(allocator, &ints(&.{ 1, 2, 3 })) }, .{ .array = try copy(allocator, &ints(&.{ 4, 5, 6 })) } };
    const columns = try transpose(allocator, &rows);
    try std.testing.expectEqual(@as(usize, 3), columns.items.len);
    try expectElements(&.{ 1, 4 }, columns.items[0].array);
    try expectElements(&.{ 3, 6 }, columns.items[2].array);
    try std.testing.expectEqual(@as(usize, 0), (try transpose(allocator, &.{})).items.len);

    const ragged = [_]Value{ .{ .array = try copy(allocator, &ints(&.{1})) }, .{ .array = try copy(allocator, &ints(&.{ 1, 2 })) } };
    try std.testing.expectError(error.ArgumentError, transpose(allocator, &ragged));
    try std.testing.expectError(error.TypeMismatch, transpose(allocator, &ints(&.{1})));
}

test "product varies the last array fastest; zip pads short arrays with nil" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const allocator = arena_impl.allocator();
    const a = try copy(allocator, &ints(&.{ 1, 2 }));
    const b = try copy(allocator, &ints(&.{ 3, 4 }));
    const pairs = try product(allocator, &.{ a, b });
    try std.testing.expectEqual(@as(usize, 4), pairs.items.len);
    try expectElements(&.{ 1, 3 }, pairs.items[0].array);
    try expectElements(&.{ 1, 4 }, pairs.items[1].array);
    try expectElements(&.{ 2, 3 }, pairs.items[2].array);
    // The product of no arrays is one empty tuple; with an empty array, none.
    try std.testing.expectEqual(@as(usize, 1), (try product(allocator, &.{})).items.len);
    try std.testing.expectEqual(@as(usize, 0), (try product(allocator, &.{ a, try create(allocator) })).items.len);

    const short = try copy(allocator, &ints(&.{9}));
    const zipped = try zip(allocator, &ints(&.{ 1, 2 }), &.{short});
    try std.testing.expectEqual(@as(usize, 2), zipped.items.len);
    try expectElements(&.{ 1, 9 }, zipped.items[0].array);
    try std.testing.expectEqual(@as(i64, 2), zipped.items[1].array.items[0].integer);
    try std.testing.expect(zipped.items[1].array.items[1] == .nil);
}

test "pack: 8-, 16- and 32-bit big-endian integers, NUL padding, and errors" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const allocator = arena_impl.allocator();
    try std.testing.expectEqualStrings("AB", (try pack(allocator, &ints(&.{ 65, 66 }), "C c")).string);
    // Values wrap to the field width, as in Ruby.
    try std.testing.expectEqualStrings("\xff", (try pack(allocator, &ints(&.{-1}), "C")).string);
    try std.testing.expectEqualStrings("\x01\x02", (try pack(allocator, &ints(&.{258}), "n")).string);
    try std.testing.expectEqualStrings("\x00\x01\x00\x00\x00\x07", (try pack(allocator, &ints(&.{ 65536, 7 }), "N\tx\nC")).string);
    try std.testing.expectError(error.ArgumentError, pack(allocator, &ints(&.{1}), "CC"));
    try std.testing.expectError(error.ArgumentError, pack(allocator, &ints(&.{1}), "Q"));
    try std.testing.expectError(error.TypeMismatch, pack(allocator, &.{.{ .string = "a" }}, "C"));
}

test "writeToS: big integers, floats and other values" {
    var big = try std.math.big.int.Managed.initSet(std.testing.allocator, std.math.maxInt(i64));
    defer big.deinit();
    try big.addScalar(&big, 1);
    var big_value: value.BigInteger = .{ .managed = big };
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeToS(&w, .{ .big_integer = &big_value }, std.testing.allocator);
    try writeToS(&w, .{ .float = 1.5 }, std.testing.allocator);
    try std.testing.expectEqualStrings("92233720368547758081.5", w.buffered());
}

test "sort and uniq on long arrays agree with the simple quadratic versions" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    const nested_a = try create(alloc);
    defer alloc.destroy(nested_a);
    const nested_b = try create(alloc);
    defer alloc.destroy(nested_b);
    // Both empty, so equal to each other: uniq keeps only the first.
    const pool = [_]Value{
        .{ .integer = 1 },      .{ .float = 1.0 },      .{ .integer = -3 },  .{ .float = 2.5 },
        .{ .float = 0x1p70 },   .{ .string = "a" },     .{ .symbol = "a" },  .{ .string = "b" },
        .{ .boolean = true },   .{ .nil = {} },         .{ .array = nested_a }, .{ .array = nested_b },
        .{ .integer = 0 },      .{ .float = -0.0 },
    };
    for (0..200) |_| {
        var items: [64]Value = undefined;
        const len = random.uintLessThan(usize, items.len);
        for (items[0..len]) |*item| item.* = pool[random.uintLessThan(usize, pool.len)];

        const fast = try uniq(alloc, items[0..len]);
        defer {
            fast.deinit(alloc);
            alloc.destroy(fast);
        }
        var slow: List = .empty;
        defer slow.deinit(alloc);
        for (items[0..len]) |item| if (!includes(slow.items, item)) try slow.append(alloc, item);
        try std.testing.expectEqual(slow.items.len, fast.items.len);
        for (slow.items, fast.items) |a, b| try std.testing.expect(std.meta.eql(a, b));

        // `1` and `1.0` compare equal, so a stable sort must keep each run of
        // equal numbers in its original Integer/Float order.
        var mixed: [64]Value = undefined;
        for (mixed[0..len]) |*item| {
            const n: i64 = random.intRangeAtMost(i64, -3, 3);
            item.* = if (random.boolean()) .{ .integer = n } else .{ .float = @floatFromInt(n) };
        }
        var expected: [64]Value = undefined;
        @memcpy(expected[0..len], mixed[0..len]);
        // Reference: insertion sort, which is stable.
        var i: usize = 1;
        while (i < len) : (i += 1) {
            const key = expected[i];
            var j = i;
            while (j > 0 and (try expected[j - 1].compare(key)) == .gt) : (j -= 1) expected[j] = expected[j - 1];
            expected[j] = key;
        }
        try sort(mixed[0..len]);
        for (expected[0..len], mixed[0..len]) |a, b| try std.testing.expect(std.meta.eql(a, b));
    }
    var big: [1000]Value = undefined;
    for (&big, 0..) |*item, i| item.* = .{ .integer = @intCast((i * 7919) % 1000) };
    try sort(&big);
    for (&big, 0..) |item, i| try std.testing.expectEqual(@as(i64, @intCast(i)), item.integer);
}
