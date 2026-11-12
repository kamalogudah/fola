//! A minimal, VM-independent operand stack over `Value`.
//!
//! Implements exactly the semantics `instructions.zig` documents for the
//! `pop`, `dup`, and `swap` opcodes (see its "-- Stack --" section), so
//! those semantics can be verified directly ahead of the Week 10 VM
//! execution loop, which will build its operand stack on top of this.

const std = @import("std");
const value = @import("value");

const Value = value.Value;

/// `StackUnderflow`: an instruction needed more operands than the stack held.
pub const Error = error{ OutOfMemory, StackUnderflow };

/// A growable operand stack.
pub const Stack = struct {
    items: std.ArrayListUnmanaged(Value) = .empty,

    /// Free the stack's storage.
    pub fn deinit(self: *Stack, allocator: std.mem.Allocator) void {
        self.items.deinit(allocator);
    }

    /// The number of values on the stack.
    pub fn len(self: *const Stack) usize {
        return self.items.items.len;
    }

    /// Push `v` onto the top of the stack.
    pub fn push(self: *Stack, allocator: std.mem.Allocator, v: Value) Error!void {
        self.items.append(allocator, v) catch return error.OutOfMemory;
    }

    /// Pop and return the top of the stack.
    pub fn pop(self: *Stack) Error!Value {
        return self.items.pop() orelse error.StackUnderflow;
    }

    /// Return the top of the stack without removing it.
    pub fn peek(self: *const Stack) Error!Value {
        if (self.items.items.len == 0) return error.StackUnderflow;
        return self.items.items[self.items.items.len - 1];
    }

    /// Duplicate the top of stack (push a second copy).
    pub fn dup(self: *Stack, allocator: std.mem.Allocator) Error!void {
        const top = try self.peek();
        try self.push(allocator, top);
    }

    /// Swap the top two stack values in place.
    pub fn swap(self: *Stack) Error!void {
        const n = self.items.items.len;
        if (n < 2) return error.StackUnderflow;
        std.mem.swap(Value, &self.items.items[n - 1], &self.items.items[n - 2]);
    }
};

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "push then pop returns the same value" {
    const gpa = testing.allocator;
    var s: Stack = .{};
    defer s.deinit(gpa);

    try s.push(gpa, .{ .integer = 42 });
    const v = try s.pop();

    try testing.expectEqual(@as(i64, 42), v.integer);
    try testing.expectEqual(@as(usize, 0), s.len());
}

test "pop on an empty stack reports StackUnderflow" {
    var s: Stack = .{};
    defer s.deinit(testing.allocator);

    try testing.expectError(error.StackUnderflow, s.pop());
}

test "dup duplicates the top: two pops yield equal values, net depth +1" {
    const gpa = testing.allocator;
    var s: Stack = .{};
    defer s.deinit(gpa);

    try s.push(gpa, .{ .integer = 7 });
    try s.dup(gpa);

    try testing.expectEqual(@as(usize, 2), s.len());
    const a = try s.pop();
    const b = try s.pop();
    try testing.expectEqual(a.integer, b.integer);
    try testing.expectEqual(@as(usize, 0), s.len());
}

test "dup on an empty stack reports StackUnderflow" {
    var s: Stack = .{};
    defer s.deinit(testing.allocator);

    try testing.expectError(error.StackUnderflow, s.dup(testing.allocator));
}

test "swap exchanges the top two values without touching deeper entries" {
    const gpa = testing.allocator;
    var s: Stack = .{};
    defer s.deinit(gpa);

    try s.push(gpa, .{ .integer = 1 });
    try s.push(gpa, .{ .integer = 2 });
    try s.push(gpa, .{ .integer = 3 });

    try s.swap();

    try testing.expectEqual(@as(i64, 2), (try s.pop()).integer);
    try testing.expectEqual(@as(i64, 3), (try s.pop()).integer);
    try testing.expectEqual(@as(i64, 1), (try s.pop()).integer);
}

test "swap with fewer than two items reports StackUnderflow" {
    const gpa = testing.allocator;
    var s: Stack = .{};
    defer s.deinit(gpa);

    try testing.expectError(error.StackUnderflow, s.swap());

    try s.push(gpa, .{ .integer = 1 });
    try testing.expectError(error.StackUnderflow, s.swap());
}
