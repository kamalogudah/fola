//! Bytecode execution engine for the Fola VM.
//!
//! `VM.run()` walks a compiled `Chunk`'s instruction stream (see
//! `compiler.zig`), dispatching each opcode via a `switch` and operating on
//! a `Stack` of `Value`s (see `stack.zig`). This is Week 10 Part 1's slice
//! of the opcode set — stack operations (`push_const`, `push_local`,
//! `set_local`, `pop`, `dup`, `swap`), `add`, and `return_op`. Every other
//! valid `OpCode` is not yet implemented and reports `error.InvalidOpcode`,
//! same as a raw byte that doesn't decode to any opcode at all; call frames,
//! method dispatch, jumps, globals, and ivars land in Week 10 Part 2 / Week 11
//! (see `fola_plan.md`).

const std = @import("std");
const value = @import("value");
const instructions = @import("instructions");
const compiler = @import("../compiler/compiler.zig");
const stack_mod = @import("stack.zig");

const Value = value.Value;
const OpCode = instructions.OpCode;
const Chunk = compiler.Chunk;
const Stack = stack_mod.Stack;

pub const Error = error{
    OutOfMemory,
    StackUnderflow,
    InvalidOpcode,
    UndefinedLocal,
    TypeMismatch,
};

pub const VM = struct {
    allocator: std.mem.Allocator,
    chunk: *const Chunk,
    ip: usize = 0,
    stack: Stack = .{},
    locals: std.ArrayListUnmanaged(Value) = .empty,

    pub fn init(allocator: std.mem.Allocator, chunk: *const Chunk) VM {
        return .{ .allocator = allocator, .chunk = chunk };
    }

    pub fn deinit(self: *VM) void {
        self.stack.deinit(self.allocator);
        self.locals.deinit(self.allocator);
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

    fn setLocal(self: *VM, slot: u16, v: Value) Error!void {
        if (slot >= self.locals.items.len) {
            try self.locals.resize(self.allocator, @as(usize, slot) + 1);
        }
        self.locals.items[slot] = v;
    }

    fn getLocal(self: *VM, slot: u16) Error!Value {
        if (slot >= self.locals.items.len) return error.UndefinedLocal;
        return self.locals.items[slot];
    }

    /// Runs the chunk to completion, returning the value left on top of the
    /// stack (or `nil` if the stack ended up empty), matching how a
    /// top-level program's compiled statement list always leaves exactly
    /// one value on the stack (see `compiler.zig`'s `compileStatements`).
    pub fn run(self: *VM) Error!Value {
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
                    try self.stack.push(self.allocator, try self.getLocal(slot));
                },
                .set_local => {
                    const slot = self.readU16();
                    const v = try self.stack.pop();
                    try self.setLocal(slot, v);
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

test "push_local on an unset slot reports UndefinedLocal" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    try emitOp(&chunk, gpa, .push_local);
    try emitU16(&chunk, gpa, 0);

    var vm = VM.init(gpa, &chunk);
    defer vm.deinit();

    try testing.expectError(error.UndefinedLocal, vm.run());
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
