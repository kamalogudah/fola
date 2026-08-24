//! Bytecode execution engine for the Fola VM.
//!
//! `VM.run()` walks a compiled `Chunk`'s instruction stream (see
//! `compiler.zig`), dispatching each opcode via a `switch` and operating on
//! a `Stack` of `Value`s (see `stack.zig`). This is Week 10 Part 1's slice
//! of the opcode set — stack operations (`push_const`, `push_local`,
//! `push_self`, `set_local`, `pop`, `dup`, `swap`), `add`, method invocation
//! (`call`, `return_op`), and `puts`/`print` (via `call_method`). Every other valid
//! `OpCode` is not yet implemented and reports `error.InvalidOpcode`, same
//! as a raw byte that doesn't decode to any opcode at all; class-based
//! method dispatch, jumps, and globals land in later weeks (see
//! `fola_plan.md`).
//!
//! Locals for every in-flight call live in the same operand stack (see
//! `stack.zig`), each call claiming a window starting at its `CallFrame.bp`
//! (base pointer). `pushFrame`/`popFrame` open and close that window:
//! pushing captures the current stack depth as the new frame's `bp`;
//! popping discards everything from `bp` onward, so a callee's locals never
//! leak into its caller and are cleaned up automatically on return. `run()`
//! pushes an implicit top-level frame (bp = 0) before executing any
//! bytecode, since every `push_local`/`set_local` needs an active frame to
//! resolve against.
//!
//! `call` (see `execCall`) instead opens its callee's locals window
//! directly under its already-on-stack arguments (via `pushFrameAt`), so
//! params land in locals 0..argc-1 with no extra copying, and saves the
//! caller's resume point in the caller's (now second-from-top) frame's
//! `ip` field. `return_op` reverses this: pop the return value, pop the
//! callee's frame (which also discards its locals/args window down to its
//! `bp`), and — unless that was the implicit top-level frame — resume at
//! the new top frame's saved `ip` with the return value pushed back on.

const std = @import("std");
const value = @import("value");
const ast = @import("ast");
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
    /// A `call` supplied a different number of arguments than the callee's
    /// declared parameter count.
    ArityMismatch,
    /// A builtin (e.g. `puts`) failed to write to the VM's output writer.
    WriteFailed,
};

pub const VM = struct {
    allocator: std.mem.Allocator,
    chunk: *const Chunk,
    ip: usize = 0,
    stack: Stack = .{},
    frames: std.ArrayListUnmanaged(CallFrame) = .empty,
    globals: std.StringHashMapUnmanaged(Value) = .empty,
    /// Output sink for builtins (`puts`/`print`).
    writer: *std.Io.Writer,

    pub fn init(allocator: std.mem.Allocator, chunk: *const Chunk, writer: *std.Io.Writer) VM {
        return .{ .allocator = allocator, .chunk = chunk, .writer = writer };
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
        try self.pushFrameAt(allocator, self.stack.len(), function, block, self_value);
    }

    /// Push a new call frame with an explicit `bp`, rather than one derived
    /// from the current stack depth. Used by `call` to reuse a callee's
    /// already-on-stack arguments as its locals 0..argc-1, instead of
    /// popping them and re-pushing.
    fn pushFrameAt(
        self: *VM,
        allocator: std.mem.Allocator,
        bp: usize,
        function: ?*value.UserFunction,
        block: ?*value.Closure,
        self_value: Value,
    ) Error!void {
        self.frames.append(allocator, .{
            .function = function,
            .bp = bp,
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

    /// Execute `call argc has_block`: invoke the function value sitting
    /// below its `argc` arguments on the operand stack.
    ///
    /// The callee slot is removed by shifting the arguments down over it
    /// (rather than popping args into a temporary buffer and re-pushing),
    /// so the arguments end up occupying exactly the callee frame's locals
    /// 0..argc-1 with no copying beyond the shift — `pushFrameAt` then opens
    /// the new frame's window right there. `self` is inherited from the
    /// caller's frame: this ISA slice has no receiver-based dispatch yet
    /// (see `execCallMethod`), so a plain function call doesn't rebind it.
    fn execCall(self: *VM) Error!void {
        const argc: usize = self.readByte();
        _ = self.readByte(); // has_block; blocks aren't supported by this ISA slice yet

        if (self.stack.len() < argc + 1) return error.StackUnderflow;
        const callee_idx = self.stack.len() - argc - 1;
        const callee = self.stack.items.items[callee_idx];
        const func = switch (callee) {
            .function => |f| f,
            else => return error.TypeMismatch,
        };
        if (func.params.len != argc) return error.ArityMismatch;
        const start = func.bytecode_start orelse return error.TypeMismatch;

        var i = callee_idx;
        while (i + 1 < self.stack.len()) : (i += 1) {
            self.stack.items.items[i] = self.stack.items.items[i + 1];
        }
        self.stack.items.shrinkRetainingCapacity(self.stack.len() - 1);

        const caller_self = self.currentFrame().?.self;
        self.frames.items[self.frames.items.len - 1].ip = self.ip;
        try self.pushFrameAt(self.allocator, callee_idx, func, null, caller_self);
        self.ip = start;
    }

    /// Execute `call_method name_idx argc`: dispatch a method call by name
    /// on the receiver sitting below its `argc` arguments.
    ///
    /// Only the `puts`/`print` builtins are handled — full method dispatch
    /// (walking a receiver's class/superclass chain) is Week 11 scope. Any
    /// other method name reports `InvalidOpcode`, same as an unimplemented
    /// opcode.
    fn execCallMethod(self: *VM) Error!void {
        const name_idx = self.readU16();
        const argc: usize = self.readByte();
        const method_name = self.chunk.constants.get(name_idx).symbol;

        if (self.stack.len() < argc + 1) return error.StackUnderflow;
        const receiver_idx = self.stack.len() - argc - 1;

        if (std.mem.eql(u8, method_name, "puts") or std.mem.eql(u8, method_name, "print")) {
            const newline = std.mem.eql(u8, method_name, "puts");
            const args = self.stack.items.items[receiver_idx + 1 ..];
            try self.execPuts(args, newline);
            self.stack.items.shrinkRetainingCapacity(receiver_idx);
            try self.stack.push(self.allocator, .{ .nil = {} });
            return;
        }

        return error.InvalidOpcode;
    }

    /// Ruby-ish rendering of `puts`/`print` output. Deliberately minimal
    /// (scalars only) — this ISA slice has no array/hash opcodes yet, so
    /// there's nothing richer to render.
    fn writeValue(self: *VM, val: Value) Error!void {
        switch (val) {
            .integer => |v| self.writer.print("{d}", .{v}) catch return error.WriteFailed,
            .float => |v| self.writer.print("{d}", .{v}) catch return error.WriteFailed,
            .string => |v| self.writer.writeAll(v) catch return error.WriteFailed,
            .symbol => |v| self.writer.writeAll(v) catch return error.WriteFailed,
            .boolean => |v| self.writer.writeAll(if (v) "true" else "false") catch return error.WriteFailed,
            .nil => {},
            else => self.writer.print("#<{s}>", .{val.typeName()}) catch return error.WriteFailed,
        }
    }

    fn execPuts(self: *VM, args: []const Value, newline: bool) Error!void {
        if (args.len == 0) {
            if (newline) self.writer.writeAll("\n") catch return error.WriteFailed;
            return;
        }
        for (args) |arg| {
            try self.writeValue(arg);
            if (newline) self.writer.writeAll("\n") catch return error.WriteFailed;
        }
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

                .return_op => {
                    const result = try self.stack.pop();
                    const frame = try self.popFrame();
                    if (frame.function == null) return result;
                    self.ip = self.currentFrame().?.ip;
                    try self.stack.push(self.allocator, result);
                },

                .call => try self.execCall(),
                .call_method => try self.execCallMethod(),
                .push_self => try self.stack.push(self.allocator, self.currentFrame().?.self),
                // Unconditional jump: needed at runtime so `call`-compiled
                // function bodies (guarded by a `jump` over them; see
                // `compiler.zig`'s `compileDef`) are stepped over rather
                // than fallen into during ordinary top-level execution.
                .jump => self.ip = self.readU16(),

                .push_global,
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
                .jump_if_false,
                .jump_if_true,
                .set_global,
                .get_ivar,
                .set_ivar,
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

fn emitByte(chunk: *Chunk, allocator: std.mem.Allocator, v: u8) !void {
    try chunk.code.append(allocator, v);
}

/// Compiles a bytecode function body inline into `chunk` (guarded by a
/// `jump` so it isn't fallen into), returning its constant-pool index. Lets
/// `call`-opcode tests build a callable `.function` value without going
/// through `compiler.zig`.
fn emitFunction(
    chunk: *Chunk,
    allocator: std.mem.Allocator,
    name: []const u8,
    params: []const ast.ParameterNode,
    body: []const struct { op: OpCode, u16_operand: ?u16 = null, u8_operands: []const u8 = &.{} },
) !u16 {
    try emitOp(chunk, allocator, .jump);
    const skip_operand = chunk.code.items.len;
    try emitU16(chunk, allocator, 0);

    const start_ip = chunk.code.items.len;
    for (body) |instr| {
        try emitOp(chunk, allocator, instr.op);
        if (instr.u16_operand) |v| try emitU16(chunk, allocator, v);
        for (instr.u8_operands) |b| try emitByte(chunk, allocator, b);
    }

    const after_body: u16 = @intCast(chunk.code.items.len);
    chunk.code.items[skip_operand] = @intCast((after_body >> 8) & 0xff);
    chunk.code.items[skip_operand + 1] = @intCast(after_body & 0xff);

    return chunk.constants.addFunction(allocator, .{
        .name = name,
        .params = params,
        .body = undefined,
        .bytecode_start = start_ip,
    });
}

fn positionalParam(name: []const u8) ast.ParameterNode {
    return .{ .loc = ast.Location.none(), .name = name, .default_value = null, .kind = .positional };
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

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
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

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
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

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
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

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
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

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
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

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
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

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 3), result.integer);
}

test "pop on an empty stack reports StackUnderflow" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    try emitOp(&chunk, gpa, .pop);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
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

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectError(error.StackUnderflow, vm.run());
}

test "a raw byte with no matching OpCode tag reports InvalidOpcode" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    try chunk.code.append(gpa, 0xff);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectError(error.InvalidOpcode, vm.run());
}

test "an unimplemented (but valid) opcode reports InvalidOpcode" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    try emitOp(&chunk, gpa, .push_nil);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectError(error.InvalidOpcode, vm.run());
}

test "running on an empty chunk returns nil" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(Value{ .nil = {} }, result);
}

test "pushFrame: captures the current stack depth as bp" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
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
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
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
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectError(error.FrameUnderflow, vm.popFrame());
}

test "getLocal: an unwritten slot within the current frame reads as nil" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(gpa, null, null, .{ .nil = {} });
    try testing.expect(vm.getLocal(0) == .nil);
}

test "setLocal/getLocal: round-trips a value through the current frame" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(gpa, null, null, .{ .nil = {} });
    try vm.setLocal(gpa, 0, .{ .integer = 42 });

    try testing.expectEqual(@as(i64, 42), vm.getLocal(0).integer);
}

test "setLocal: writing a slot past the stack depth pads intervening slots with nil" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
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
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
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
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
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
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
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
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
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
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expect(vm.getLocal(0) == .nil);
    try testing.expectError(error.NoActiveFrame, vm.setLocal(gpa, 0, .{ .integer = 1 }));
}

//------------------------------------------------------------------------------
// call / return_op
//------------------------------------------------------------------------------

test "call: zero-arity function returns its constant body value" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const forty_two = try chunk.constants.addInteger(gpa, 42);
    const func_idx = try emitFunction(&chunk, gpa, "answer", &.{}, &.{
        .{ .op = .push_const, .u16_operand = forty_two },
        .{ .op = .return_op },
    });

    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, func_idx);
    try emitOp(&chunk, gpa, .call);
    try emitByte(&chunk, gpa, 0); // argc
    try emitByte(&chunk, gpa, 0); // has_block

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 42), result.integer);
    try testing.expectEqual(@as(usize, 0), vm.stack.len());
}

test "acceptance: def add(a, b); a + b; end; add(3, 4) returns 7 and resumes the caller" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const params = [_]ast.ParameterNode{ positionalParam("a"), positionalParam("b") };
    const func_idx = try emitFunction(&chunk, gpa, "add", &params, &.{
        .{ .op = .push_local, .u16_operand = 0 },
        .{ .op = .push_local, .u16_operand = 1 },
        .{ .op = .add },
        .{ .op = .return_op },
    });

    const three = try chunk.constants.addInteger(gpa, 3);
    const four = try chunk.constants.addInteger(gpa, 4);
    const hundred = try chunk.constants.addInteger(gpa, 100);

    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, func_idx);
    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, three);
    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, four);
    try emitOp(&chunk, gpa, .call);
    try emitByte(&chunk, gpa, 2); // argc
    try emitByte(&chunk, gpa, 0); // has_block
    // Prove the caller resumes right after the call (rather than the VM
    // just returning the callee's value straight out of `run`) by using
    // the result in one more instruction.
    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, hundred);
    try emitOp(&chunk, gpa, .add);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 107), result.integer);
    try testing.expectEqual(@as(usize, 0), vm.stack.len());
    try testing.expectEqual(@as(usize, 0), vm.frames.items.len);
}

test "call: a call from inside a function body nests correctly (various arities)" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const add_params = [_]ast.ParameterNode{ positionalParam("a"), positionalParam("b") };
    const add_idx = try emitFunction(&chunk, gpa, "add", &add_params, &.{
        .{ .op = .push_local, .u16_operand = 0 },
        .{ .op = .push_local, .u16_operand = 1 },
        .{ .op = .add },
        .{ .op = .return_op },
    });

    // double(x) = add(x, x) -- a one-arg function whose body itself calls
    // the two-arg `add`, exercising nested frames and mixed arities.
    const double_params = [_]ast.ParameterNode{positionalParam("x")};
    const double_idx = try emitFunction(&chunk, gpa, "double", &double_params, &.{
        .{ .op = .push_const, .u16_operand = add_idx },
        .{ .op = .push_local, .u16_operand = 0 },
        .{ .op = .push_local, .u16_operand = 0 },
        .{ .op = .call, .u8_operands = &.{ 2, 0 } },
        .{ .op = .return_op },
    });

    const five = try chunk.constants.addInteger(gpa, 5);
    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, double_idx);
    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, five);
    try emitOp(&chunk, gpa, .call);
    try emitByte(&chunk, gpa, 1); // argc
    try emitByte(&chunk, gpa, 0); // has_block

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expectEqual(@as(i64, 10), result.integer);
    try testing.expectEqual(@as(usize, 0), vm.stack.len());
    try testing.expectEqual(@as(usize, 0), vm.frames.items.len);
}

test "call: argc mismatched against the callee's declared arity reports ArityMismatch" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const params = [_]ast.ParameterNode{ positionalParam("a"), positionalParam("b") };
    const func_idx = try emitFunction(&chunk, gpa, "add", &params, &.{
        .{ .op = .push_local, .u16_operand = 0 },
        .{ .op = .push_local, .u16_operand = 1 },
        .{ .op = .add },
        .{ .op = .return_op },
    });

    const one = try chunk.constants.addInteger(gpa, 1);
    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, func_idx);
    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, one);
    try emitOp(&chunk, gpa, .call);
    try emitByte(&chunk, gpa, 1); // argc: only 1, but add wants 2
    try emitByte(&chunk, gpa, 0);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectError(error.ArityMismatch, vm.run());
}

test "call: calling a non-function value reports TypeMismatch" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const five = try chunk.constants.addInteger(gpa, 5);
    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, five);
    try emitOp(&chunk, gpa, .call);
    try emitByte(&chunk, gpa, 0);
    try emitByte(&chunk, gpa, 0);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectError(error.TypeMismatch, vm.run());
}

test "call: self is inherited from the caller's frame (receiver binding)" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const func_idx = try chunk.constants.addFunction(gpa, .{
        .name = "whoami",
        .params = &.{},
        .body = undefined,
        .bytecode_start = 0,
    });
    // The two operand bytes `execCall` reads (argc, has_block); its opcode
    // byte is assumed already consumed by `run`'s dispatch, so this drives
    // `execCall` directly rather than going through a full `.call` opcode.
    try chunk.code.append(gpa, 0);
    try chunk.code.append(gpa, 0);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try vm.pushFrame(gpa, null, null, .{ .integer = 99 });
    try vm.stack.push(gpa, chunk.constants.get(func_idx));
    try vm.execCall();

    try testing.expectEqual(@as(i64, 99), vm.currentFrame().?.self.integer);
}

//------------------------------------------------------------------------------
// call_method: puts/print
//------------------------------------------------------------------------------

test "call_method: puts writes each arg on its own line and returns nil" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const name_idx = try chunk.constants.addSymbol(gpa, "puts");
    const seven = try chunk.constants.addInteger(gpa, 7);
    const hi = try chunk.constants.addString(gpa, "hi");

    try emitOp(&chunk, gpa, .push_self);
    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, seven);
    try emitOp(&chunk, gpa, .push_const);
    try emitU16(&chunk, gpa, hi);
    try emitOp(&chunk, gpa, .call_method);
    try emitU16(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 2); // argc

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var vm = VM.init(gpa, &chunk, &out.writer);
    defer vm.deinit();

    const result = try vm.run();
    try testing.expect(result == .nil);
    try testing.expectEqualStrings("7\nhi\n", out.written());
}

test "call_method: an unimplemented method name reports InvalidOpcode" {
    const gpa = testing.allocator;
    var chunk: Chunk = .{};
    defer chunk.deinit(gpa);

    const name_idx = try chunk.constants.addSymbol(gpa, "frobnicate");

    try emitOp(&chunk, gpa, .push_self);
    try emitOp(&chunk, gpa, .call_method);
    try emitU16(&chunk, gpa, name_idx);
    try emitByte(&chunk, gpa, 0);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var vm = VM.init(gpa, &chunk, &discard.writer);
    defer vm.deinit();

    try testing.expectError(error.InvalidOpcode, vm.run());
}

//------------------------------------------------------------------------------
// Full pipeline acceptance test (issue #10's acceptance criteria)
//------------------------------------------------------------------------------

test "acceptance: \"def add(a, b)\\n a + b\\nend\\nputs add(3, 4)\" compiles and runs, printing 7" {
    const gpa = testing.allocator;
    const prism = @import("../compiler/prism.zig");
    const translator = @import("../compiler/translator.zig");
    const source = "def add(a, b)\n  a + b\nend\nputs add(3, 4)\n";

    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);
    var trans = translator.Translator.init(gpa, &fola_ast, source);
    defer trans.deinit();
    const fola_node = translator.translate(&trans, root);
    try testing.expect(!trans.hasErrors());

    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(fola_node);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var machine = VM.init(gpa, &c.chunk, &out.writer);
    defer machine.deinit();

    const result = try machine.run();
    try testing.expect(result == .nil); // `puts`'s return value, matching Ruby
    try testing.expectEqualStrings("7\n", out.written());
}
