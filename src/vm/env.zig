//! Environment/scope management for the tree-walking interpreter.
//!
//! An `Environment` holds variable bindings for a single lexical scope and
//! (optionally) points at the enclosing scope, forming a parent chain that
//! `get()` walks to resolve names declared in an outer scope.

const std = @import("std");
const value = @import("value.zig");
const Value = value.Value;

pub const Environment = struct {
    allocator: std.mem.Allocator,
    parent: ?*Environment,
    vars: std.StringHashMapUnmanaged(Value) = .empty,

    pub fn init(allocator: std.mem.Allocator, parent: ?*Environment) Environment {
        return .{ .allocator = allocator, .parent = parent, .vars = .empty };
    }

    pub fn deinit(self: *Environment) void {
        self.vars.deinit(self.allocator);
    }

    /// Define/overwrite a binding in this scope only (does not touch parents).
    pub fn set(self: *Environment, name: []const u8, val: Value) !void {
        try self.vars.put(self.allocator, name, val);
    }

    /// Look up `name`, walking up the parent chain if not found locally.
    pub fn get(self: *const Environment, name: []const u8) ?Value {
        if (self.vars.get(name)) |v| return v;
        if (self.parent) |p| return p.get(name);
        return null;
    }
};

test "get: undefined variable returns null" {
    var env = Environment.init(std.testing.allocator, null);
    defer env.deinit();

    try std.testing.expectEqual(@as(?Value, null), env.get("x"));
}

test "set/get: finds a variable defined directly in the current scope" {
    var env = Environment.init(std.testing.allocator, null);
    defer env.deinit();

    try env.set("x", .{ .integer = 42 });
    try std.testing.expectEqual(@as(i64, 42), env.get("x").?.integer);
}

test "set: overwriting an existing local binding updates the value" {
    var env = Environment.init(std.testing.allocator, null);
    defer env.deinit();

    try env.set("x", .{ .integer = 1 });
    try env.set("x", .{ .integer = 2 });
    try std.testing.expectEqual(@as(i64, 2), env.get("x").?.integer);
}

test "scope isolation: child bindings do not leak into the parent" {
    var parent = Environment.init(std.testing.allocator, null);
    defer parent.deinit();
    var child = Environment.init(std.testing.allocator, &parent);
    defer child.deinit();

    try child.set("x", .{ .integer = 1 });

    try std.testing.expectEqual(@as(?Value, null), parent.get("x"));
    try std.testing.expectEqual(@as(i64, 1), child.get("x").?.integer);
}

test "get: resolves a variable up multiple levels of the parent chain" {
    var grandparent = Environment.init(std.testing.allocator, null);
    defer grandparent.deinit();
    var parent = Environment.init(std.testing.allocator, &grandparent);
    defer parent.deinit();
    var child = Environment.init(std.testing.allocator, &parent);
    defer child.deinit();

    try grandparent.set("x", .{ .integer = 99 });

    try std.testing.expectEqual(@as(i64, 99), child.get("x").?.integer);
}

test "get: shadowing — nearer scope wins over an outer binding" {
    var parent = Environment.init(std.testing.allocator, null);
    defer parent.deinit();
    var child = Environment.init(std.testing.allocator, &parent);
    defer child.deinit();

    try parent.set("x", .{ .integer = 1 });
    try child.set("x", .{ .integer = 2 });

    try std.testing.expectEqual(@as(i64, 1), parent.get("x").?.integer);
    try std.testing.expectEqual(@as(i64, 2), child.get("x").?.integer);
}
