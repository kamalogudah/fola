//! The built-in methods shared by both execution engines: the
//! tree-walker (`eval.zig`) and the bytecode VM (`vm.zig`).
//!
//! Each built-in is written once, against an *engine context* `Cx`, and
//! takes its receiver and arguments as already-evaluated `Value`s:
//!
//!     fn (cx: *Cx, recv: Value, args: []const Value, block: ?*value.Closure) Cx.Error!Value
//!
//! The method tables are generic over `Cx` (see `Methods`), so each engine
//! gets its own copy compiled against its own context, with no dynamic
//! dispatch and with the engine's own error set flowing through untouched:
//! an exception raised inside a block a built-in calls (`5.times { raise }`)
//! comes back out of the built-in exactly as the engine raised it.
//!
//! An engine context must provide:
//!
//! - `pub const Error`: the engine's error set. It must include `Error`
//!   below; anything else (the tree-walker's `RaisedException`, the VM's
//!   `UncaughtException`, ...) only passes through built-ins.
//! - `allocator: std.mem.Allocator`, and `writer: *std.Io.Writer` for
//!   output (`puts`, `print`, `p`).
//! - `pub const format_hooks`: how the engine's own kinds of object print
//!   (see `format.zig`).
//! - `fn callBlock(cx: *Cx, block: *value.Closure, args: []const Value) Error!Value`:
//!   runs a block the way `yield` would. On the VM this re-enters the
//!   dispatch loop (see `VM.callBlock`).
//! - `fn ownString(cx: *Cx, buf: []u8) Error![]const u8`: takes ownership
//!   of a freshly allocated string and returns the slice to put in a
//!   `Value` (the VM interns it; the tree-walker keeps `buf`).
//! - `fn adoptArray(cx: *Cx, list: *value.Array) Error!*value.Array` and
//!   `fn adoptHash(cx: *Cx, table: *value.Hash) Error!*value.Hash`: hand a
//!   freshly allocated container to the engine (the VM frees it in
//!   `deinit`, and keeps it reachable for the rest of the built-in call, so
//!   blocks run while it is being filled can't collect what it holds).
//!   `newArray`/`newHash` below allocate and adopt in one step.
//! - `fn raise(cx: *Cx, class_name: []const u8, message: []const u8) Error`:
//!   the error to return to raise a Ruby exception of a core class.
//!
//! `lookup` finds the built-in for a receiver and method name, which is
//! how both engines dispatch: the tree-walker on every call, the VM once
//! per call site and receiver type (see its inline cache).

const std = @import("std");
const value = @import("value");
const array = @import("array.zig");
const hash = @import("hash.zig");

/// Integer and Float.
pub const numeric = @import("builtins/numeric.zig");
/// Symbol.
pub const symbol = @import("builtins/symbol.zig");
/// String.
pub const string = @import("builtins/string.zig");
/// Array and Hash.
pub const collections = @import("builtins/collections.zig");
/// `to_s` and `inspect` text, for `puts`, `print` and `p`.
pub const format = @import("builtins/format.zig");
/// `puts`, `print`, `p`, and the methods of `nil`, `true` and `false`.
pub const kernel = @import("builtins/kernel.zig");

const Value = value.Value;

/// The errors a built-in can produce itself. Engine contexts' error sets
/// are supersets of this.
pub const Error = error{
    TypeMismatch,
    DivisionByZero,
    ArgumentError,
    IndexError,
    NoBlockGiven,
    OutOfMemory,
    WriteFailed,
};

/// A built-in method compiled for engine context `Cx`.
pub fn Method(comptime Cx: type) type {
    return *const fn (cx: *Cx, recv: Value, args: []const Value, block: ?*value.Closure) Cx.Error!Value;
}

/// The kinds of receiver with built-in methods. An inline cache keys on
/// this: two receivers of the same kind always find the same built-in.
pub const Kind = enum { integer, float, symbol, nil, boolean, string, array, hash };

/// The `Kind` of `recv`, or `null` for receivers without built-ins here.
pub fn kindOf(recv: Value) ?Kind {
    return switch (recv) {
        .integer, .big_integer => .integer,
        .float => .float,
        .symbol => .symbol,
        .nil => .nil,
        .boolean => .boolean,
        .string => .string,
        .array => .array,
        .hash => .hash,
        else => null,
    };
}

/// The built-in `name` for a receiver of kind `kind`, or `null` if there
/// is none (the engine then falls back to its own methods, or reports
/// `UnknownMethod`).
pub fn find(comptime Cx: type, kind: Kind, name: []const u8) ?Method(Cx) {
    return switch (kind) {
        .integer => numeric.Integer(Cx).table.get(name),
        .float => numeric.Float(Cx).table.get(name),
        .symbol => symbol.Symbol(Cx).table.get(name),
        .nil => kernel.Nil(Cx).table.get(name),
        .boolean => kernel.Boolean(Cx).table.get(name),
        .string => string.String(Cx).table.get(name),
        .array => collections.Array(Cx).table.get(name),
        .hash => collections.Hash(Cx).table.get(name),
    };
}

/// The built-in `name` for `recv`, or `null`.
pub fn lookup(comptime Cx: type, recv: Value, name: []const u8) ?Method(Cx) {
    return find(Cx, kindOf(recv) orelse return null, name);
}

/// A method table: `entries` is a tuple of `.{ "ruby_name", function }`.
pub fn Table(comptime Cx: type, comptime entries: anytype) std.StaticStringMap(Method(Cx)) {
    var kvs: [entries.len]struct { []const u8, Method(Cx) } = undefined;
    for (entries, 0..) |entry, i| kvs[i] = .{ entry[0], entry[1] };
    return .initComptime(kvs);
}

//------------------------------------------------------------------------------
// Argument helpers
//------------------------------------------------------------------------------

/// Fails with `ArgumentError` unless `min <= args.len <= max`.
pub fn arity(args: []const Value, min: usize, max: usize) Error!void {
    if (args.len < min or args.len > max) return error.ArgumentError;
}

/// An Integer argument.
pub fn int(v: Value) Error!i64 {
    return switch (v) {
        .integer => |i| i,
        else => error.TypeMismatch,
    };
}

/// A numeric (Integer or Float) argument, as a Float.
pub fn float(v: Value) Error!f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => error.TypeMismatch,
    };
}

/// The block a built-in needs.
pub fn needBlock(block: ?*value.Closure) Error!*value.Closure {
    return block orelse error.NoBlockGiven;
}

/// A `Value` operator error as a built-in error.
pub fn mapOpError(err: Value.OpError) Error {
    return switch (err) {
        error.TypeMismatch => error.TypeMismatch,
        error.DivisionByZero => error.DivisionByZero,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// `a <=> b` as an Integer: -1, 0 or 1. Fails with `TypeMismatch` for
/// values that don't compare.
pub fn spaceship(a: Value, b: Value) Error!Value {
    return .{ .integer = switch (a.compare(b) catch return error.TypeMismatch) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    } };
}

/// A string value the engine owns, built with `std.fmt`.
pub fn printString(cx: anytype, comptime fmt: []const u8, args: anytype) !Value {
    const buf = std.fmt.allocPrint(cx.allocator, fmt, args) catch return error.OutOfMemory;
    return .{ .string = try cx.ownString(buf) };
}

/// A new, empty, engine-owned Array.
pub fn newArray(cx: anytype) !*value.Array {
    const list = array.create(cx.allocator) catch return error.OutOfMemory;
    return cx.adoptArray(list);
}

/// A new, empty, engine-owned Hash.
pub fn newHash(cx: anytype) !*value.Hash {
    const table = hash.create(cx.allocator) catch return error.OutOfMemory;
    return cx.adoptHash(table);
}

/// An engine-owned Array holding `items`.
pub fn arrayOf(cx: anytype, items: []const Value) !Value {
    const list = array.copy(cx.allocator, items) catch return error.OutOfMemory;
    return .{ .array = try cx.adoptArray(list) };
}

test {
    _ = numeric;
    _ = symbol;
    _ = string;
    _ = collections;
    _ = format;
    _ = kernel;
}
