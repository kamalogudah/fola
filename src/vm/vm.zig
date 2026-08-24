//! Bytecode execution engine for the Fola VM.
//!
//! `VM.run()` walks a compiled `Chunk`'s instruction stream (see
//! `compiler.zig`), dispatching each opcode via a `switch` and operating on
//! a `Stack` of `Value`s (see `stack.zig`). This is Week 10 Part 1's slice
//! of the opcode set — stack operations (`push_const`, `push_local`,
//! `set_local`, `pop`, `dup`, `swap`), `add`, and `return_op`. Every other
//! valid `OpCode` is not yet implemented and reports `error.InvalidOpcode`,
//! same as a raw byte that doesn't decode to any opcode at all; method
//! dispatch, jumps, and globals land in later weeks (see `fola_plan.md`).
//!
//! Locals for every in-flight call live in the same operand stack (see
//! `stack.zig`), each call claiming a window starting at its `CallFrame.bp`
//! (base pointer). `pushFrame`/`popFrame` open and close that window:
//! pushing captures the current stack depth as the new frame's `bp`;
//! popping discards everything from `bp` onward, so a callee's locals never
//! leak into its caller and are cleaned up automatically on return. `run()`
//! pushes an implicit top-level frame (bp = 0) before executing any
//! bytecode, since `call`/`return_block` aren't implemented yet and every
//! `push_local`/`set_local` needs an active frame to resolve against.

const std = @import("std");
const value = @import("value");
const instructions = @import("instructions");
const compiler = @import("../compiler/compiler.zig");
const stack_mod = @import("stack.zig");
const frame_mod = @import("frame.zig");

const Value = value.Value;
const OpCode = instructions.OpCode;
const Chunk = compiler.Chunk;
const Stack = stack_mod.Stack;
pub const CallFrame = frame_mod.CallFrame;

pub const Error = stack_mod.Error || error{
    InvalidOpcode,
    TypeMismatch,
    /// `popFrame` called with no frames on the frame stack.
    FrameUnderflow,
    /// A local was accessed with no active call frame.
    NoActiveFrame,
};

pub const VM = struct {
    allocator: std.mem.Allocator,
    chunk: *const Chunk,
    ip: usize = 0,
    stack: Stack = .{},
    frames: std.ArrayListUnmanaged(CallFrame) = .empty,
    globals: std.StringHashMapUnmanaged(Value) = .empty,

    pub fn init(allocator: std.mem.Allocator, chunk: *const Chunk) VM {
        return .{ .allocator = allocator, .chunk = chunk };
    }

    pub fn deinit(self: *VM) void {
        self.stack.deinit(self.allocator);
        self.frames.deinit(self.allocator);
        self.globals.deinit(self.allocator);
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

    fn readByte(self: *VM) u8 {
        const b = self.chunk.code.items[self.ip];
        self.ip += 1;
        return b;
    }

    fn readU16(self: *VM) u16 {
        const hi = self.readByte();
        const lo = self.readByte();
        return (@as(u16, hi) << 8) | lo;
    }

    /// Runs the chunk to completion, returning the value left on top of the
    /// stack (or `nil` if the stack ended up empty), matching how a
    /// top-level program's compiled statement list always leaves exactly
    /// one value on the stack (see `compiler.zig`'s `compileStatements`).
    pub fn run(self: *VM) Error!Value {
        try self.pushFrame(self.allocator, null, null, .{ .nil = {} });
        defer _ = self.popFrame() catch {};

        while (self.ip < self.chunk.code.items.len) {
            const byte = self.readByte();
            if (byte >= std.meta.fields(OpCode).len) return error.InvalidOpcode;
            const op: OpCode = @enumFromInt(byte);
            switch (op) {
                .push_const => {
                    const idx = self.readU16();
                    try self.stack.push(self.allocator, self.chunk.constants.get(idx));
                },
                .push_local => {
                    const slot = self.readU16();
                    try self.execGetLocal(self.allocator, slot);
                },
                .set_local => {
                    const slot = self.readU16();
                    try self.execSetLocal(self.allocator, slot);
                },
                .pop => _ = try self.stack.pop(),
                .dup => try self.stack.dup(self.allocator),
                .swap => try self.stack.swap(),

                .add => {
                    const b = try self.stack.pop();
                    const a = try self.stack.pop();
                    const result = a.add(b, self.allocator) catch |err| return switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        error.TypeMismatch => error.TypeMismatch,
                        error.DivisionByZero => unreachable, // add never divides
                    };
                    try self.stack.push(self.allocator, result);
                },

                .return_op => return try self.stack.pop(),

                .push_global,
                .push_self,
                .push_nil,
                .push_true,
                .push_false,
                .sub,
                .mul,
                .div,
                .mod,
                .pow,
                .negate,
                .eq,
                .neq,
                .lt,
                .gt,
                .leq,
                .geq,
                .and_op,
                .or_op,
                .not_op,
                .bit_and,
                .bit_or,
                .bit_xor,
                .lshift,
                .rshift,
                .jump,
                .jump_if_false,
                .jump_if_true,
                .set_global,
                .get_ivar,
                .set_ivar,
                .call,
                .call_method,
                .yield_op,
                .return_block,
                => return error.InvalidOpcode,
            }
        }
        return self.stack.pop() catch .{ .nil = {} };
    }
};

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

fn emitOp(chunk: *Chunk, allocator: std.mem.Allocator, op: OpCode) !void {
    try chunk.code.append(allocator, @intFromEnum(op));
}

fn emitU16(chunk: *Chunk, allocator: std.mem.Allocator, v: u16) !void {
    try chunk.code.append(allocator, @intCast((v >> 8) & 0xff));
    try chunk.code.append(allocator, @intCast(v & 0xff));
}

test "acceptance: push_const 1, push_const 2, add, pop runs to nil with 3 popped mid-flight" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const a = try chunk.constants.addInteger(gpa, 1);
    const b = try chunk.constants.addInteger(gpa, 2);

    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, a);
    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, b);
    try emitOp(&chunk, gpa, .add);
    try emitOp(&chunk, gpa, .pop);

    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(Value{ .nil = {} }, result);
}

test "push_const, add: leaving the sum on the stack for an implicit return" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const a = try chunk.constants.addInteger(gpa, 1);
    const b = try chunk.constants.addInteger(gpa, 2);

    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, a);
    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, b);
    try emitOp(&chunk, gpa, .add);

    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 3), result.integer);
}

test "return_op: pops and returns immediately, ignoring trailing bytecode" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const a = try chunk.constants.addInteger(gpa, 42);

    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, a);
    try emitOp(&chunk, gpa, .return_op);
    try emitOp(&chunk, gpa, .push_nil); // unreachable

    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 42), result.integer);
}

test "set_local then push_local round-trips through the same slot" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const c = try chunk.constants.addInteger(gpa, 9);

    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, c);
    try emitOp(&chunk, gpa, .set_local);
    try emitU16(&chunk, gpa, 0);
    try emitOp(&chunk, gpa, .push_local);
    try emitU16(&chunk, gpa, 0);

    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 9), result.integer);
}

test "push_local on an unset slot yields nil" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    try emitOp(&chunk, gpa, .push_local);
    try emitU16(&chunk, gpa, 0);

    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expect(result == .nil);
}

test "dup duplicates the top of stack" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const c = try chunk.constants.addInteger(gpa, 7);

    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, c);
    try emitOp(&chunk, gpa, .dup);
    try emitOp(&chunk, gpa, .add);

    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 14), result.integer);
}

test "swap exchanges the top two values" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const a = try chunk.constants.addInteger(gpa, 10);
    const b = try chunk.constants.addInteger(gpa, 3);

    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, a);
    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, b);
    try emitOp(&chunk, gpa, .swap);
    try emitOp(&chunk, gpa, .pop); // after swap, top is 10; pop discards it

    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 3), result.integer);
}

test "pop on an empty stack reports StackUnderflow" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    try emitOp(&chunk, gpa, .pop);

    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    try testing.expectError(error.StackUnderflow, vm.run());
}

test "add with fewer than two operands reports StackUnderflow" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const c = try chunk.constants.addInteger(gpa, 1);
    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, c);
    try emitOp(&chunk, gpa, .add);

    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    try testing.expectError(error.StackUnderflow, vm.run());
}

test "a raw byte with no matching OpCode tag reports InvalidOpcode" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    try chunk.code.append(gpa, 0xff);

    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    try testing.expectError(error.InvalidOpcode, vm.run());
}

test "an unimplemented (but valid) opcode reports InvalidOpcode" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    try emitOp(&chunk, gpa, .push_nil);

    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    try testing.expectError(error.InvalidOpcode, vm.run());
}

test "running on an empty chunk returns nil" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(Value{ .nil = {} }, result);
}

test "pushFrame: captures the current stack depth as bp" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    try vm.stack.push(gpa, .{ .integer = 1 });
    try vm.stack.push(gpa, .{ .integer = 2 });
    try vm.pushFrame(gpa, null, null, .{ .nil = {} });

    try testing.expectEqual(@as(usize, 2), vm.currentFrame().?.bp);
}

test "popFrame: returns the frame and restores stack depth to its bp" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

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
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    try testing.expectError(error.FrameUnderflow, vm.popFrame());
}

test "getLocal: an unwritten slot within the current frame reads as nil" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    try vm.pushFrame(gpa, null, null, .{ .nil = {} });
    try testing.expect(vm.getLocal(0) == .nil);
}

test "setLocal/getLocal: round-trips a value through the current frame" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    try vm.pushFrame(gpa, null, null, .{ .nil = {} });
    try vm.setLocal(gpa, 0, .{ .integer = 42 });

    try testing.expectEqual(@as(i64, 42), vm.getLocal(0).integer);
}

test "setLocal: writing a slot past the stack depth pads intervening slots with nil" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    try vm.pushFrame(gpa, null, null, .{ .nil = {} });
    try vm.setLocal(gpa, 2, .{ .integer = 9 });

    try testing.expectEqual(@as(usize, 3), vm.stack.len());
    try testing.expect(vm.getLocal(0) == .nil);
    try testing.expect(vm.getLocal(1) == .nil);
    try testing.expectEqual(@as(i64, 9), vm.getLocal(2).integer);
}

test "execGetLocal/execSetLocal: GET_LOCAL/SET_LOCAL opcode semantics" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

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
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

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
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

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
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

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
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    try testing.expect(vm.getLocal(0) == .nil);
    try testing.expectError(error.NoActiveFrame, vm.setLocal(gpa, 0, .{ .integer = 1 }));
}
