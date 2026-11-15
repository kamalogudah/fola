//! Constant pool for compiled bytecode `Chunk`s.
//!
//! Backs `push_const`/`call_method`'s `u32` index operand (see
//! `instructions.zig`) with a flat `Value` list, so every constant kind
//! shares one index space regardless of type. String and symbol literals
//! are interned: adding an already-seen string/symbol returns the existing
//! index instead of appending a duplicate. Integers and floats are not
//! deduped (avoids float-equality/NaN pitfalls, and repeated numeric
//! literals are rare enough not to matter).
//!
//! Method names are compiled as `.symbol` constants (see `compiler.zig`'s
//! `compileCall`), so they share the symbol interning table for free.

const std = @import("std");
const value = @import("value");

const Value = value.Value;

/// `TooManyConstants`: a chunk can index at most `max_constants` constants.
pub const Error = error{ OutOfMemory, TooManyConstants };

/// A constant-pool index, as carried by bytecode operands.
pub const Index = u32;

/// The most constants a pool holds. The last three `Index` values are
/// reserved for `instructions.CATCH_ALL_CLASS`, `BREAK_CLASS` and
/// `RETURN_CLASS`, which `push_handler` uses in place of a class index.
pub const max_constants: usize = std.math.maxInt(Index) - 3;

/// A chunk's literals and functions, addressed by `u32` index from bytecode
/// operands. Strings and symbols are interned.
pub const ConstantPool = struct {
    items: std.ArrayListUnmanaged(Value) = .empty,
    strings: std.StringHashMapUnmanaged(Index) = .empty,
    symbols: std.StringHashMapUnmanaged(Index) = .empty,
    /// `*UserFunction`s allocated by `addFunction`, owned by the pool so
    /// they can be freed on `deinit` alongside the constants that reference them.
    functions: std.ArrayListUnmanaged(*value.UserFunction) = .empty,
    /// `*Closure`s (compiled block literals) allocated by `addClosure`,
    /// owned by the pool like `functions`.
    closures: std.ArrayListUnmanaged(*value.Closure) = .empty,

    /// Free the pool and the functions and closures it owns.
    pub fn deinit(self: *ConstantPool, allocator: std.mem.Allocator) void {
        self.items.deinit(allocator);
        self.strings.deinit(allocator);
        self.symbols.deinit(allocator);
        for (self.functions.items) |f| allocator.destroy(f);
        self.functions.deinit(allocator);
        for (self.closures.items) |c| allocator.destroy(c);
        self.closures.deinit(allocator);
    }

    /// Number of constants currently in the pool.
    pub fn count(self: *const ConstantPool) usize {
        return self.items.items.len;
    }

    /// The constant stored at `idx`.
    pub fn get(self: *const ConstantPool, idx: Index) Value {
        return self.items.items[idx];
    }

    fn appendRaw(self: *ConstantPool, allocator: std.mem.Allocator, v: Value) Error!Index {
        if (self.items.items.len >= max_constants)
            return error.TooManyConstants;
        const idx: Index = @intCast(self.items.items.len);
        try self.items.append(allocator, v);
        return idx;
    }

    /// Add an Integer constant; returns its index.
    pub fn addInteger(self: *ConstantPool, allocator: std.mem.Allocator, v: i64) Error!Index {
        return self.appendRaw(allocator, .{ .integer = v });
    }

    /// Add a Float constant; returns its index.
    pub fn addFloat(self: *ConstantPool, allocator: std.mem.Allocator, v: f64) Error!Index {
        return self.appendRaw(allocator, .{ .float = v });
    }

    /// Interned: a string equal to one already in the pool reuses its index.
    pub fn addString(self: *ConstantPool, allocator: std.mem.Allocator, s: []const u8) Error!Index {
        if (self.strings.get(s)) |idx| return idx;
        const idx = try self.appendRaw(allocator, .{ .string = s });
        try self.strings.put(allocator, s, idx);
        return idx;
    }

    /// Interned: a symbol equal to one already in the pool reuses its index.
    /// Method names are compiled as symbols, so this also interns them.
    pub fn addSymbol(self: *ConstantPool, allocator: std.mem.Allocator, s: []const u8) Error!Index {
        if (self.symbols.get(s)) |idx| return idx;
        const idx = try self.appendRaw(allocator, .{ .symbol = s });
        try self.symbols.put(allocator, s, idx);
        return idx;
    }

    /// Heap-allocates `func` (owned by the pool, freed on `deinit`) and adds
    /// it as a `.function` constant. Not interned/deduped: every `def`
    /// compiles its own function.
    pub fn addFunction(self: *ConstantPool, allocator: std.mem.Allocator, func: value.UserFunction) Error!Index {
        const ptr = allocator.create(value.UserFunction) catch return error.OutOfMemory;
        errdefer allocator.destroy(ptr);
        ptr.* = func;
        try self.functions.append(allocator, ptr);
        return self.appendRaw(allocator, .{ .function = ptr });
    }

    /// Heap-allocates `closure` (owned by the pool, freed on `deinit`) and
    /// adds it as a `.closure` constant: a compiled block literal, pushed
    /// with `push_const` at the call site that passes it.
    pub fn addClosure(self: *ConstantPool, allocator: std.mem.Allocator, closure: value.Closure) Error!Index {
        const ptr = allocator.create(value.Closure) catch return error.OutOfMemory;
        errdefer allocator.destroy(ptr);
        ptr.* = closure;
        try self.closures.append(allocator, ptr);
        return self.appendRaw(allocator, .{ .closure = ptr });
    }
};

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "addInteger: appends without deduping" {
    const gpa = testing.allocator;
    var pool: ConstantPool = .{};
    defer pool.deinit(gpa);

    const a = try pool.addInteger(gpa, 42);
    const b = try pool.addInteger(gpa, 42);

    try testing.expectEqual(@as(u32, 0), a);
    try testing.expectEqual(@as(u32, 1), b);
    try testing.expectEqual(@as(usize, 2), pool.count());
}

test "addFloat: appends without deduping" {
    const gpa = testing.allocator;
    var pool: ConstantPool = .{};
    defer pool.deinit(gpa);

    const a = try pool.addFloat(gpa, 1.5);
    const b = try pool.addFloat(gpa, 1.5);

    try testing.expectEqual(@as(u32, 0), a);
    try testing.expectEqual(@as(u32, 1), b);
}

test "addString: identical strings are interned to the same index" {
    const gpa = testing.allocator;
    var pool: ConstantPool = .{};
    defer pool.deinit(gpa);

    const a = try pool.addString(gpa, "hello");
    const b = try pool.addString(gpa, "hello");
    const c = try pool.addString(gpa, "world");

    try testing.expectEqual(a, b);
    try testing.expect(a != c);
    try testing.expectEqual(@as(usize, 2), pool.count());
}

test "addSymbol: identical symbols are interned to the same index" {
    const gpa = testing.allocator;
    var pool: ConstantPool = .{};
    defer pool.deinit(gpa);

    const a = try pool.addSymbol(gpa, "puts");
    const b = try pool.addSymbol(gpa, "puts");

    try testing.expectEqual(a, b);
    try testing.expectEqual(@as(usize, 1), pool.count());
}

test "a string and a symbol with the same bytes get distinct slots" {
    const gpa = testing.allocator;
    var pool: ConstantPool = .{};
    defer pool.deinit(gpa);

    const s = try pool.addString(gpa, "foo");
    const sym = try pool.addSymbol(gpa, "foo");

    try testing.expect(s != sym);
    try testing.expectEqual(@as(usize, 2), pool.count());
}

test "get: returns the value stored at each index" {
    const gpa = testing.allocator;
    var pool: ConstantPool = .{};
    defer pool.deinit(gpa);

    const i = try pool.addInteger(gpa, 7);
    const f = try pool.addFloat(gpa, 3.25);
    const s = try pool.addString(gpa, "hi");
    const sym = try pool.addSymbol(gpa, "hi");

    try testing.expectEqual(@as(i64, 7), pool.get(i).integer);
    try testing.expectEqual(@as(f64, 3.25), pool.get(f).float);
    try testing.expectEqualStrings("hi", pool.get(s).string);
    try testing.expectEqualStrings("hi", pool.get(sym).symbol);
}

test "a pool holds more than 65536 constants and indexes them past u16" {
    const gpa = testing.allocator;
    var pool: ConstantPool = .{};
    defer pool.deinit(gpa);

    const n: usize = 70_000;
    var last: Index = 0;
    for (0..n) |i| last = try pool.addInteger(gpa, @intCast(i));

    try testing.expectEqual(@as(usize, n), pool.count());
    try testing.expectEqual(@as(Index, n - 1), last);
    try testing.expectEqual(@as(i64, n - 1), pool.get(last).integer);
    try testing.expectEqual(@as(i64, 65_536), pool.get(65_536).integer);
}
