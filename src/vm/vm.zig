//! VM frame stack and local-variable storage for the Fola bytecode VM.
//!
//! Locals for every in-flight call live in the same operand stack (see
//! `stack.zig`), each call claiming a window starting at its `CallFrame.bp`
//! (base pointer). `pushFrame`/`popFrame` open and close that window:
//! pushing captures the current stack depth as the new frame's `bp`;
//! popping discards everything from `bp` onward, so a callee's locals never
//! leak into its caller and are cleaned up automatically on return. This is
//! the storage this module builds on top of for the `push_local`/`set_local`
//! opcodes (`instructions.zig`), executed here as `execGetLocal`/`execSetLocal`.

const std = @import("std");
const value = @import("value");
const stack_mod = @import("stack.zig");
const frame_mod = @import("frame.zig");

const Value = value.Value;
const Stack = stack_mod.Stack;
pub const CallFrame = frame_mod.CallFrame;

pub const Error = stack_mod.Error || error{
    /// `popFrame` called with no frames on the frame stack.
    FrameUnderflow,
    /// A local was accessed with no active call frame.
    NoActiveFrame,
};

pub const VM = struct {
    stack: Stack = .{},
    frames: std.ArrayListUnmanaged(CallFrame) = .empty,
    globals: std.StringHashMapUnmanaged(Value) = .empty,

    pub fn deinit(self: *VM, allocator: std.mem.Allocator) void {
        self.stack.deinit(allocator);
        self.frames.deinit(allocator);
        self.globals.deinit(allocator);
    }

    /// Push a new call frame, opening a fresh local-variable window at the
    /// current top of the operand stack.
    pub fn pushFrame(
        self: *VM,
        allocator: std.mem.Allocator,
        function: ?*value.UserFunction,
        block: ?*value.Closure,
        self_value: Value,
    ) Error!void {
        self.frames.append(allocator, .{
            .function = function,
            .bp = self.stack.len(),
            .block = block,
            .self = self_value,
        }) catch return error.OutOfMemory;
    }

    /// Pop the current call frame, discarding its local-variable window
    /// (everything on the operand stack from its `bp` onward) so the
    /// caller's stack depth is restored exactly as it was before the call.
    pub fn popFrame(self: *VM) Error!CallFrame {
        const frame = self.frames.pop() orelse return error.FrameUnderflow;
        self.stack.items.shrinkRetainingCapacity(frame.bp);
        return frame;
    }

    /// The currently executing frame, or `null` if the frame stack is empty.
    pub fn currentFrame(self: *const VM) ?*const CallFrame {
        if (self.frames.items.len == 0) return null;
        return &self.frames.items[self.frames.items.len - 1];
    }

    /// Read local slot `slot` of the current frame (`bp + slot` in the
    /// operand stack). A slot never written this call reads as `nil`,
    /// matching an uninitialized Ruby local.
    pub fn getLocal(self: *const VM, slot: u16) Value {
        const frame = self.currentFrame() orelse return .{ .nil = {} };
        const idx = frame.bp + slot;
        if (idx >= self.stack.len()) return .{ .nil = {} };
        return self.stack.items.items[idx];
    }

    /// Write local slot `slot` of the current frame, growing the operand
    /// stack (padding intervening slots with `nil`) if this is the first
    /// write to a slot beyond the stack's current depth.
    pub fn setLocal(self: *VM, allocator: std.mem.Allocator, slot: u16, val: Value) Error!void {
        const frame = self.currentFrame() orelse return error.NoActiveFrame;
        const idx = frame.bp + slot;
        while (self.stack.len() <= idx) {
            try self.stack.push(allocator, .{ .nil = {} });
        }
        self.stack.items.items[idx] = val;
    }

    /// Execute `push_local slot`: push the current frame's local `slot`
    /// onto the top of the operand stack.
    pub fn execGetLocal(self: *VM, allocator: std.mem.Allocator, slot: u16) Error!void {
        try self.stack.push(allocator, self.getLocal(slot));
    }

    /// Execute `set_local slot`: pop the top of the operand stack and store
    /// it into the current frame's local `slot`.
    pub fn execSetLocal(self: *VM, allocator: std.mem.Allocator, slot: u16) Error!void {
        const v = try self.stack.pop();
        try self.setLocal(allocator, slot, v);
    }
};

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "pushFrame: captures the current stack depth as bp" {
    const gpa = testing.allocator;
    var vm: VM = .{};
    defer vm.deinit(gpa);

    try vm.stack.push(gpa, .{ .integer = 1 });
    try vm.stack.push(gpa, .{ .integer = 2 });
    try vm.pushFrame(gpa, null, null, .{ .nil = {} });

    try testing.expectEqual(@as(usize, 2), vm.currentFrame().?.bp);
}

test "popFrame: returns the frame and restores stack depth to its bp" {
    const gpa = testing.allocator;
    var vm: VM = .{};
    defer vm.deinit(gpa);

    try vm.stack.push(gpa, .{ .integer = 1 });
    try vm.pushFrame(gpa, null, null, .{ .nil = {} });
    try vm.stack.push(gpa, .{ .integer = 2 });
    try vm.stack.push(gpa, .{ .integer = 3 });

    const popped = try vm.popFrame();
    try testing.expectEqual(@as(usize, 1), popped.bp);
    try testing.expectEqual(@as(usize, 1), vm.stack.len());
    try testing.expectEqual(@as(usize, 0), vm.frames.items.len);
}

test "popFrame: underflow on an empty frame stack" {
    const gpa = testing.allocator;
    var vm: VM = .{};
    defer vm.deinit(gpa);

    try testing.expectError(error.FrameUnderflow, vm.popFrame());
}

test "getLocal: an unwritten slot within the current frame reads as nil" {
    const gpa = testing.allocator;
    var vm: VM = .{};
    defer vm.deinit(gpa);

    try vm.pushFrame(gpa, null, null, .{ .nil = {} });
    try testing.expect(vm.getLocal(0) == .nil);
}

test "setLocal/getLocal: round-trips a value through the current frame" {
    const gpa = testing.allocator;
    var vm: VM = .{};
    defer vm.deinit(gpa);

    try vm.pushFrame(gpa, null, null, .{ .nil = {} });
    try vm.setLocal(gpa, 0, .{ .integer = 42 });

    try testing.expectEqual(@as(i64, 42), vm.getLocal(0).integer);
}

test "setLocal: writing a slot past the stack depth pads intervening slots with nil" {
    const gpa = testing.allocator;
    var vm: VM = .{};
    defer vm.deinit(gpa);

    try vm.pushFrame(gpa, null, null, .{ .nil = {} });
    try vm.setLocal(gpa, 2, .{ .integer = 9 });

    try testing.expectEqual(@as(usize, 3), vm.stack.len());
    try testing.expect(vm.getLocal(0) == .nil);
    try testing.expect(vm.getLocal(1) == .nil);
    try testing.expectEqual(@as(i64, 9), vm.getLocal(2).integer);
}

test "execGetLocal/execSetLocal: GET_LOCAL/SET_LOCAL opcode semantics" {
    const gpa = testing.allocator;
    var vm: VM = .{};
    defer vm.deinit(gpa);

    try vm.pushFrame(gpa, null, null, .{ .nil = {} });

    // SET_LOCAL 0: push a value, then pop it into local slot 0.
    try vm.stack.push(gpa, .{ .integer = 7 });
    try vm.execSetLocal(gpa, 0);
    try testing.expectEqual(@as(usize, 1), vm.stack.len());
    try testing.expectEqual(@as(i64, 7), vm.getLocal(0).integer);

    // GET_LOCAL 0: push local slot 0 back onto the operand stack.
    try vm.execGetLocal(gpa, 0);
    try testing.expectEqual(@as(usize, 2), vm.stack.len());
    try testing.expectEqual(@as(i64, 7), (try vm.stack.pop()).integer);
}

test "nested calls: each frame's locals are isolated from its caller's" {
    const gpa = testing.allocator;
    var vm: VM = .{};
    defer vm.deinit(gpa);

    // Caller frame: local 0 = 100.
    try vm.pushFrame(gpa, null, null, .{ .nil = {} });
    try vm.setLocal(gpa, 0, .{ .integer = 100 });

    // Callee frame (simulating a nested call): local 0 = 999 must not
    // clobber the caller's local 0.
    try vm.pushFrame(gpa, null, null, .{ .nil = {} });
    try vm.setLocal(gpa, 0, .{ .integer = 999 });
    try testing.expectEqual(@as(i64, 999), vm.getLocal(0).integer);

    _ = try vm.popFrame();
    try testing.expectEqual(@as(i64, 100), vm.getLocal(0).integer);
}

test "nested calls: three levels deep push/pop correctly and isolate locals" {
    const gpa = testing.allocator;
    var vm: VM = .{};
    defer vm.deinit(gpa);

    try vm.pushFrame(gpa, null, null, .{ .nil = {} });
    try vm.setLocal(gpa, 0, .{ .integer = 1 });

    try vm.pushFrame(gpa, null, null, .{ .nil = {} });
    try vm.setLocal(gpa, 0, .{ .integer = 2 });

    try vm.pushFrame(gpa, null, null, .{ .nil = {} });
    try vm.setLocal(gpa, 0, .{ .integer = 3 });
    try testing.expectEqual(@as(usize, 3), vm.frames.items.len);
    try testing.expectEqual(@as(i64, 3), vm.getLocal(0).integer);

    _ = try vm.popFrame();
    try testing.expectEqual(@as(i64, 2), vm.getLocal(0).integer);

    _ = try vm.popFrame();
    try testing.expectEqual(@as(i64, 1), vm.getLocal(0).integer);

    _ = try vm.popFrame();
    try testing.expectEqual(@as(usize, 0), vm.frames.items.len);
    try testing.expectEqual(@as(usize, 0), vm.stack.len());
}

test "pushFrame: carries function, block, and self through to the frame" {
    const gpa = testing.allocator;
    var vm: VM = .{};
    defer vm.deinit(gpa);

    var func = value.UserFunction{ .name = "f", .params = &.{}, .body = undefined };
    var closure = value.Closure{ .params = &.{}, .body = undefined, .env = undefined };
    const self_val = Value{ .integer = 5 };

    try vm.pushFrame(gpa, &func, &closure, self_val);

    const frame = vm.currentFrame().?;
    try testing.expectEqual(&func, frame.function.?);
    try testing.expectEqual(&closure, frame.block.?);
    try testing.expectEqual(@as(i64, 5), frame.self.integer);
}

test "getLocal/setLocal: NoActiveFrame when no frame is pushed" {
    const gpa = testing.allocator;
    var vm: VM = .{};
    defer vm.deinit(gpa);

    try testing.expect(vm.getLocal(0) == .nil);
    try testing.expectError(error.NoActiveFrame, vm.setLocal(gpa, 0, .{ .integer = 1 }));
}
