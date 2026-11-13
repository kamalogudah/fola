//! Method argument binding, shared by the tree-walker (`eval.zig`) and the
//! bytecode VM (`vm.zig`) so both bind a call's arguments to a `def`'s
//! parameters the same way.
//!
//! `bind` maps already-evaluated arguments onto a parameter list in the
//! order the translator produces it (requireds, optionals, `*rest`, posts,
//! keywords, `**kwrest`, `&block`), following Ruby's rules:
//!
//! - Required parameters before and after the optionals/rest (the "pre" and
//!   "post" requireds) are filled first, from the front and the back.
//! - Optionals are filled left to right from what remains; the rest goes to
//!   `*rest` as a new Array.
//! - If the method takes keywords (`k:`, `k: 1` or `**opts`) and the last
//!   argument is a Hash whose keys are all Symbols, with enough positional
//!   arguments left for the requireds, that Hash supplies the keywords. The
//!   AST doesn't distinguish `f(k: 1)` from `f({k: 1})`, so both count (as
//!   in Ruby 2).
//! - A missing required keyword, or an unexpected one with no `**kwrest`,
//!   is an error; `**kwrest` gets a new Hash of the remaining keywords.
//! - `&block` gets the call's block, or `nil`.
//!
//! Defaults aren't evaluated here: each engine evaluates them in its own
//! way (the tree-walker interprets the AST, the VM runs compiled code). A
//! parameter with a default that the call didn't supply is bound to `nil`
//! and reported in the returned bit mask (bit `i` for `params[i]`), so the
//! caller can evaluate its default afterwards, left to right.

const std = @import("std");
const ast = @import("ast");
const value = @import("value");
const array = @import("array.zig");
const hash = @import("hash.zig");

const Value = value.Value;

/// Why a call's arguments couldn't be bound.
pub const Error = error{
    OutOfMemory,
    /// Too few or too many positional arguments.
    ArityMismatch,
    /// A required keyword (`k:`) was not passed.
    MissingKeyword,
    /// A keyword was passed that the method doesn't declare, and it has no
    /// `**kwrest` to collect it.
    UnknownKeyword,
    /// More than `max_defaults` parameters precede the last one with a
    /// default, so the missing-defaults mask can't describe them.
    TooManyParameters,
};

/// Parameters past this index can't have defaults (see `Error.TooManyParameters`).
pub const max_defaults = 64;

/// Whether every parameter is a plain required positional one, so a call
/// binds by position with an exact arity check and nothing else.
pub fn isSimple(params: []const ast.ParameterNode) bool {
    for (params) |p| {
        if (p.kind != .positional or p.default_value != null) return false;
    }
    return true;
}

/// Whether the method declares any keyword parameter or `**kwrest`.
pub fn takesKeywords(params: []const ast.ParameterNode) bool {
    for (params) |p| {
        if (p.kind == .keyword or p.kind == .keyword_rest) return true;
    }
    return false;
}

/// The `ArgumentError` message for a call passing `args` to a method with
/// `params` whose positional arguments don't fit, as Ruby words it:
/// `wrong number of arguments (given 2, expected 1)`, `... expected 1..2)`
/// with optionals, `... expected 1+)` with a `*rest`. A trailing keyword
/// Hash the method would take as keywords isn't counted.
pub fn arityMessage(allocator: std.mem.Allocator, params: []const ast.ParameterNode, args: []const Value) error{OutOfMemory}![]u8 {
    const shape = shapeOf(params);
    var given = args.len;
    if (takesKeywords(params) and args.len > shape.required and isKeywordHash(args[args.len - 1])) given -= 1;
    const prefix = "wrong number of arguments";
    if (shape.has_rest) return std.fmt.allocPrint(allocator, prefix ++ " (given {d}, expected {d}+)", .{ given, shape.required });
    if (shape.optional > 0) return std.fmt.allocPrint(allocator, prefix ++ " (given {d}, expected {d}..{d})", .{ given, shape.required, shape.required + shape.optional });
    return std.fmt.allocPrint(allocator, prefix ++ " (given {d}, expected {d})", .{ given, shape.required });
}

/// How a parameter list's positional parameters break down.
const Shape = struct {
    /// Required positionals (pre and post).
    required: usize = 0,
    /// Optional positionals.
    optional: usize = 0,
    has_rest: bool = false,
};

fn shapeOf(params: []const ast.ParameterNode) Shape {
    var s: Shape = .{};
    for (params) |p| switch (p.kind) {
        .positional => if (p.default_value != null) {
            s.optional += 1;
        } else {
            s.required += 1;
        },
        .rest => s.has_rest = true,
        else => {},
    };
    return s;
}

/// Whether `v` is a Hash whose keys are all Symbols (so it can be a call's
/// keyword arguments).
fn isKeywordHash(v: Value) bool {
    const table = switch (v) {
        .hash => |h| h,
        else => return false,
    };
    for (table.entries.keys()) |key| {
        if (hash.decodeKey(key) != .symbol) return false;
    }
    return true;
}

/// Binds `args` (and `block`) to `params`, writing `params[i]`'s value to
/// `out[i]` (`out.len == params.len`). Returns the mask of parameters with
/// a default that the call didn't supply (bound to `nil`; see the module
/// doc). New arrays and hashes for `*rest`/`**kwrest` are allocated with
/// `allocator` and owned by the caller from then on; on error, nothing is
/// left allocated.
pub fn bind(
    allocator: std.mem.Allocator,
    params: []const ast.ParameterNode,
    args: []const Value,
    block: ?*value.Closure,
    out: []Value,
) Error!u64 {
    std.debug.assert(out.len == params.len);
    const shape = shapeOf(params);

    var positional = args;
    var kwargs: ?*value.Hash = null;
    if (takesKeywords(params) and args.len > shape.required and isKeywordHash(args[args.len - 1])) {
        kwargs = args[args.len - 1].hash;
        positional = args[0 .. args.len - 1];
    }

    if (positional.len < shape.required) return error.ArityMismatch;
    if (!shape.has_rest and positional.len > shape.required + shape.optional) return error.ArityMismatch;
    const spare = positional.len - shape.required;
    const filled_optionals = @min(shape.optional, spare);
    const rest_len = spare - filled_optionals;

    // Release any `*rest`/`**kwrest` container already built if a later
    // parameter fails to bind.
    var bound: usize = 0;
    errdefer for (params[0..bound], out[0..bound]) |p, v| switch (p.kind) {
        .rest => {
            v.array.deinit(allocator);
            allocator.destroy(v.array);
        },
        .keyword_rest => {
            hash.clear(v.hash, allocator);
            allocator.destroy(v.hash);
        },
        else => {},
    };

    var missing: u64 = 0;
    var next: usize = 0; // next positional argument to bind
    var optional_seen: usize = 0;
    var keywords_found: usize = 0;
    for (params, out, 0..) |p, *slot, i| {
        switch (p.kind) {
            .positional => if (p.default_value != null) {
                if (optional_seen < filled_optionals) {
                    slot.* = positional[next];
                    next += 1;
                } else {
                    slot.* = .{ .nil = {} };
                    missing |= try defaultBit(i);
                }
                optional_seen += 1;
            } else {
                slot.* = positional[next];
                next += 1;
            },
            .rest => {
                slot.* = .{ .array = array.copy(allocator, positional[next .. next + rest_len]) catch return error.OutOfMemory };
                next += rest_len;
            },
            .keyword => {
                const found = if (kwargs) |table| hash.get(table, allocator, .{ .symbol = p.name }) catch |err| return mapHashError(err) else null;
                if (found) |v| {
                    slot.* = v;
                    keywords_found += 1;
                } else if (p.default_value != null) {
                    slot.* = .{ .nil = {} };
                    missing |= try defaultBit(i);
                } else {
                    return error.MissingKeyword;
                }
            },
            .keyword_rest => {
                const table = hash.create(allocator) catch return error.OutOfMemory;
                slot.* = .{ .hash = table };
                bound = i + 1;
                if (kwargs) |given| try collectExtraKeywords(allocator, params, given, table);
            },
            .block => slot.* = if (block) |b| .{ .closure = b } else .{ .nil = {} },
        }
        bound = i + 1;
    }

    if (kwargs) |table| {
        const has_kwrest = for (params) |p| {
            if (p.kind == .keyword_rest) break true;
        } else false;
        if (!has_kwrest and table.entries.count() > keywords_found) return error.UnknownKeyword;
    }
    return missing;
}

fn defaultBit(i: usize) Error!u64 {
    if (i >= max_defaults) return error.TooManyParameters;
    return @as(u64, 1) << @intCast(i);
}

fn mapHashError(err: hash.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // Keyword names are always Symbols, which always encode.
        else => unreachable,
    };
}

/// Copies every entry of `given` not named by a keyword parameter into
/// `table`, in order.
fn collectExtraKeywords(allocator: std.mem.Allocator, params: []const ast.ParameterNode, given: *const value.Hash, table: *value.Hash) Error!void {
    var it = given.entries.iterator();
    entries: while (it.next()) |entry| {
        const key = hash.decodeKey(entry.key_ptr.*);
        for (params) |p| {
            if (p.kind == .keyword and std.mem.eql(u8, p.name, key.symbol)) continue :entries;
        }
        _ = hash.set(table, allocator, key, entry.value_ptr.*) catch |err| return mapHashError(err);
    }
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

fn param(name: []const u8, kind: ast.ParamKind, has_default: bool) ast.ParameterNode {
    const default: ?ast.Node = if (has_default) .{ .nil_literal = undefined } else null;
    return .{ .loc = ast.Location.none(), .name = name, .default_value = default, .kind = kind };
}

fn int(i: i64) Value {
    return .{ .integer = i };
}

fn freeOut(params: []const ast.ParameterNode, out: []const Value) void {
    for (params, out) |p, v| switch (p.kind) {
        .rest => {
            v.array.deinit(testing.allocator);
            testing.allocator.destroy(v.array);
        },
        .keyword_rest => {
            hash.clear(v.hash, testing.allocator);
            testing.allocator.destroy(v.hash);
        },
        else => {},
    };
}

fn kwHash(entries: []const struct { []const u8, Value }) !*value.Hash {
    const table = try hash.create(testing.allocator);
    for (entries) |e| _ = try hash.set(table, testing.allocator, .{ .symbol = e[0] }, e[1]);
    return table;
}

fn freeHash(table: *value.Hash) void {
    hash.clear(table, testing.allocator);
    testing.allocator.destroy(table);
}

test "isSimple: only plain required positionals" {
    try testing.expect(isSimple(&.{ param("a", .positional, false), param("b", .positional, false) }));
    try testing.expect(!isSimple(&.{param("a", .positional, true)}));
    try testing.expect(!isSimple(&.{param("r", .rest, false)}));
}

test "optionals fill left to right; unfilled ones are reported missing" {
    const params = [_]ast.ParameterNode{ param("a", .positional, false), param("b", .positional, true), param("c", .positional, true) };
    var out: [3]Value = undefined;
    const missing = try bind(testing.allocator, &params, &.{ int(1), int(2) }, null, &out);
    try testing.expectEqual(@as(u64, 0b100), missing);
    try testing.expectEqual(@as(i64, 2), out[1].integer);
    try testing.expect(out[2] == .nil);
    try testing.expectError(error.ArityMismatch, bind(testing.allocator, &params, &.{}, null, &out));
    try testing.expectError(error.ArityMismatch, bind(testing.allocator, &params, &.{ int(1), int(2), int(3), int(4) }, null, &out));
}

test "pre, optional, rest and post requireds" {
    const params = [_]ast.ParameterNode{
        param("a", .positional, false),
        param("o", .positional, true),
        param("r", .rest, false),
        param("z", .positional, false),
    };
    var out: [4]Value = undefined;
    const missing = try bind(testing.allocator, &params, &.{ int(1), int(2), int(3), int(4), int(5) }, null, &out);
    defer freeOut(&params, &out);
    try testing.expectEqual(@as(u64, 0), missing);
    try testing.expectEqual(@as(i64, 1), out[0].integer);
    try testing.expectEqual(@as(i64, 2), out[1].integer);
    try testing.expectEqualSlices(Value, &.{ int(3), int(4) }, out[2].array.items);
    try testing.expectEqual(@as(i64, 5), out[3].integer);
}

test "a required after an optional is filled before it" {
    const params = [_]ast.ParameterNode{ param("a", .positional, true), param("b", .positional, false) };
    var out: [2]Value = undefined;
    try testing.expectEqual(@as(u64, 0b01), try bind(testing.allocator, &params, &.{int(9)}, null, &out));
    try testing.expectEqual(@as(i64, 9), out[1].integer);
}

test "keywords: required, defaulted, missing and unknown" {
    const params = [_]ast.ParameterNode{ param("a", .positional, false), param("k", .keyword, false), param("j", .keyword, true) };
    var out: [3]Value = undefined;

    const given = try kwHash(&.{.{ "k", int(5) }});
    defer freeHash(given);
    try testing.expectEqual(@as(u64, 0b100), try bind(testing.allocator, &params, &.{ int(1), .{ .hash = given } }, null, &out));
    try testing.expectEqual(@as(i64, 5), out[1].integer);

    try testing.expectError(error.MissingKeyword, bind(testing.allocator, &params, &.{int(1)}, null, &out));

    const unknown = try kwHash(&.{ .{ "k", int(5) }, .{ "z", int(6) } });
    defer freeHash(unknown);
    try testing.expectError(error.UnknownKeyword, bind(testing.allocator, &params, &.{ int(1), .{ .hash = unknown } }, null, &out));
}

test "a trailing hash fills a required positional before it's taken as keywords" {
    const params = [_]ast.ParameterNode{ param("a", .positional, false), param("o", .keyword_rest, false) };
    var out: [2]Value = undefined;
    const given = try kwHash(&.{.{ "x", int(1) }});
    defer freeHash(given);
    _ = try bind(testing.allocator, &params, &.{.{ .hash = given }}, null, &out);
    defer freeOut(&params, &out);
    try testing.expect(out[0] == .hash and out[0].hash == given);
    try testing.expectEqual(@as(usize, 0), out[1].hash.entries.count());
}

test "**kwrest collects the keywords no parameter names, as a new hash" {
    const params = [_]ast.ParameterNode{ param("k", .keyword, true), param("o", .keyword_rest, false), param("b", .block, false) };
    var out: [3]Value = undefined;
    const given = try kwHash(&.{ .{ "k", int(1) }, .{ "z", int(2) } });
    defer freeHash(given);
    try testing.expectEqual(@as(u64, 0), try bind(testing.allocator, &params, &.{.{ .hash = given }}, null, &out));
    defer freeOut(&params, &out);
    try testing.expect(out[1].hash != given);
    try testing.expectEqual(@as(usize, 1), out[1].hash.entries.count());
    try testing.expectEqual(@as(i64, 2), (try hash.get(out[1].hash, testing.allocator, .{ .symbol = "z" })).?.integer);
    try testing.expect(out[2] == .nil);
}

test "a failed bind frees the *rest array it already built" {
    const params = [_]ast.ParameterNode{ param("r", .rest, false), param("k", .keyword, false) };
    var out: [2]Value = undefined;
    // testing.allocator reports the array as leaked if it isn't freed.
    try testing.expectError(error.MissingKeyword, bind(testing.allocator, &params, &.{ int(1), int(2) }, null, &out));
}
