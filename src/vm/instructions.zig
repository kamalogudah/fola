//! Bytecode instruction set for the Fola VM.
//!
//! Encoding: every instruction begins with a single opcode byte (`OpCode`,
//! backed by `u8`), optionally followed by fixed-width operand bytes —
//! variable only in the sense that different opcodes carry different
//! numbers/widths of operands, not that any single opcode's operand length
//! varies at runtime. `operands()` describes that per-opcode layout so a
//! future compiler/disassembler can encode/decode without a second,
//! hand-maintained switch.
//!
//! Index operands (constant pool slots, local/global slots, ivar slots,
//! jump offsets, method-name pool slots) are `u16`: a `u8` index would cap
//! constant pools and locals at 256 entries, too small even for a modest
//! script. Call arity (`argc`) and the `has_block` flag stay `u8` since
//! call arity realistically never exceeds 255.
//!
//! This module defines the instruction set only — no compiler (AST ->
//! bytecode) or VM execution loop lives here yet; see `fola_plan.md` Weeks
//! 9-11 for the planned pipeline.

const std = @import("std");

/// A single bytecode instruction. One byte on the wire (`@intFromEnum`).
pub const OpCode = enum(u8) {
    // -- Stack --

    /// Push `constants[idx]` (operand: u16 constant-pool index).
    push_const,
    /// Push the value of local slot `idx` (operand: u16 local index).
    push_local,
    /// Push the value of global `idx` (operand: u16 global-name pool index).
    push_global,
    /// Push the current method receiver (`self`). No operand.
    push_self,
    /// Push `nil`. No operand.
    push_nil,
    /// Push `true`. No operand.
    push_true,
    /// Push `false`. No operand.
    push_false,
    /// Pop and discard the top of stack. No operand.
    pop,
    /// Duplicate the top of stack (push a second copy). No operand.
    dup,
    /// Swap the top two stack values in place. No operand.
    swap,

    // -- Arithmetic --

    /// Pop b, a; push `a + b`. No operand.
    add,
    /// Pop b, a; push `a - b`. No operand.
    sub,
    /// Pop b, a; push `a * b`. No operand.
    mul,
    /// Pop b, a; push `a / b`. No operand. VM raises on division by zero.
    div,
    /// Pop b, a; push `a % b`. No operand. VM raises on division by zero.
    mod,
    /// Pop b, a; push `a ** b`. No operand.
    pow,
    /// Pop a; push `-a`. No operand.
    negate,

    // -- Comparison --

    /// Pop b, a; push `a == b`. No operand.
    eq,
    /// Pop b, a; push `a != b`. No operand.
    neq,
    /// Pop b, a; push `a < b`. No operand.
    lt,
    /// Pop b, a; push `a > b`. No operand.
    gt,
    /// Pop b, a; push `a <= b`. No operand.
    leq,
    /// Pop b, a; push `a >= b`. No operand.
    geq,

    // -- Logical --

    /// Pop b, a; push `a && b` (Ruby truthiness). No operand.
    and_op,
    /// Pop b, a; push `a || b` (Ruby truthiness). No operand.
    or_op,
    /// Pop a; push `!a` (Ruby truthiness). No operand.
    not_op,

    // -- Bitwise --

    /// Pop b, a; push `a & b`. Integers only. No operand.
    bit_and,
    /// Pop b, a; push `a | b`. Integers only. No operand.
    bit_or,
    /// Pop b, a; push `a ^ b`. Integers only. No operand.
    bit_xor,
    /// Pop b, a; push `a << b`. Integers only. No operand.
    lshift,
    /// Pop b, a; push `a >> b`. Integers only. No operand.
    rshift,

    // -- Control Flow --

    /// Unconditional jump (operand: u16 absolute bytecode offset).
    jump,
    /// Pop condition; jump if falsy (operand: u16 absolute bytecode offset).
    jump_if_false,
    /// Pop condition; jump if truthy (operand: u16 absolute bytecode offset).
    jump_if_true,
    /// Pop the return value and return from the current call frame. No operand.
    return_op,

    // -- Variables --

    /// Pop value; store into local slot `idx` (operand: u16 local index).
    set_local,
    /// Pop value; store into global `idx` (operand: u16 global-name pool index).
    set_global,
    /// Push instance variable `idx` of `self` (operand: u16 ivar-name pool index).
    get_ivar,
    /// Pop value; store into instance variable `idx` of `self` (operand: u16 ivar-name pool index).
    set_ivar,

    // -- Calls --

    /// Call a value on the stack directly (operands: u8 argc, u8 has_block).
    /// Pops `argc` args plus the callee, pushes the result.
    call,
    /// Dispatch a method call by name (operands: u16 name-pool index, u8 argc).
    /// Pops `argc` args plus the receiver, pushes the result.
    call_method,
    /// Yield to the current block (operand: u8 argc). Pops `argc` args, pushes the block's result.
    yield_op,
    /// Pop the return value and return from the current block frame. No operand.
    return_block,

    // -- Exceptions --
    //
    // Not part of fola_plan.md's Week 9 spec (hence past the original 43
    // opcodes) — added for Week 11's exception-handling slice. A `begin`
    // block's protected region is preceded by one `push_handler` per
    // `rescue` clause (in reverse source order, so the first-written clause
    // ends up nearest the top of the handler stack and is tried first) and
    // closed by one matching `pop_handler` per clause on the region's
    // normal-completion path. `ensure` is not a separate opcode: it's
    // compiled as a `push_handler` with a sentinel "catch everything" class
    // (see `VM.CATCH_ALL_CLASS`) whose handler body runs the `ensure` code
    // then re-`raise`s the same exception, plus a duplicate of that same
    // body inlined on the normal-completion path.

    /// Pop the top of stack as an exception value and unwind to the
    /// nearest handler (pushed by `push_handler`) whose class matches —
    /// walking the exception's class/superclass chain — discarding
    /// non-matching handlers along the way. Restores the operand stack and
    /// call-frame stack to their depths when that handler's `push_handler`
    /// ran, then pushes the exception value back and jumps to the
    /// handler's body. No operand. If no handler matches, the VM reports
    /// `error.UncaughtException`.
    raise,
    /// Register an exception handler for the protected region starting
    /// right after this instruction (operands: u16 class-pool index —
    /// `VM.CATCH_ALL_CLASS` matches any exception — and u16 absolute
    /// bytecode offset of the handler body).
    push_handler,
    /// Discard the nearest-pushed handler still on the handler stack (used
    /// on a protected region's normal-completion path, once its `rescue`
    /// clauses no longer apply). No operand.
    pop_handler,
    /// Re-enter the nearest handler's protected region from the top:
    /// restores the operand/frame stacks to that handler's entry depth,
    /// re-registers it, and jumps to its `push_handler`-time bytecode
    /// offset. No operand. Reports `error.InvalidRetry` outside a handler
    /// body.
    retry_op,

    // -- Classes & Modules --
    //
    // Added for issue #209 (compiling `class`/`module` from source). A
    // class body is compiled like a zero-argument function guarded by a
    // `jump` (the same layout as a `def` body); `define_class` /
    // `define_module` push the class, `exec_class_body` then runs that body
    // with the class as `self`, and every `def` inside it lowers to
    // `define_method`, which installs the method on the current `self`.

    /// Create or reopen the class named by `name_idx` (operands: u16
    /// name-pool index, a `.symbol` constant; u8 `has_superclass`). When
    /// `has_superclass` is set, pops the superclass (a `.class`) first.
    /// Reopening an existing class with a different superclass reports
    /// `error.SuperclassMismatch`. Pushes the class.
    define_class,
    /// Create or reopen the module named by `name_idx` (operand: u16
    /// name-pool index). Pushes the module.
    define_module,
    /// Pop a class/module and run the zero-argument bytecode function at
    /// constant `func_idx` with it as `self` (operand: u16 constant-pool
    /// index). Pushes the body's result once it returns.
    exec_class_body,
    /// Install the function at constant `func_idx` as a method named after
    /// the function on the current `self` (operands: u16 constant-pool
    /// index, u8 `singleton`). `self` must be a class/module, or `nil` (the
    /// top-level frame), where the method becomes a top-level method that
    /// any receiver can reach as a last resort. `singleton` installs it as
    /// a class method (`def self.foo`) instead. No stack effect.
    define_method,
    /// Push the named constant (operand: u16 name-pool index). Reports
    /// `error.UndefinedConstant` if no class/module of that name exists.
    push_constant,
};

/// Width of a single operand value.
pub const OperandKind = enum { u8, u16 };

/// Operand layout for each opcode, in the order operands are encoded
/// immediately after the opcode byte. Empty for opcodes with no operands.
pub fn operands(op: OpCode) []const OperandKind {
    return switch (op) {
        .push_const,
        .push_local,
        .push_global,
        .set_local,
        .set_global,
        .get_ivar,
        .set_ivar,
        .jump,
        .jump_if_false,
        .jump_if_true,
        => &.{.u16},

        .yield_op => &.{.u8},

        .call => &.{ .u8, .u8 }, // argc, has_block
        .call_method => &.{ .u16, .u8 }, // name_idx, argc

        .push_handler => &.{ .u16, .u16 }, // class_idx, handler_ip

        .define_module,
        .exec_class_body,
        .push_constant,
        => &.{.u16},

        .define_class => &.{ .u16, .u8 }, // name_idx, has_superclass
        .define_method => &.{ .u16, .u8 }, // func_idx, singleton

        .push_self,
        .push_nil,
        .push_true,
        .push_false,
        .pop,
        .dup,
        .swap,
        .add,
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
        .return_op,
        .return_block,
        .raise,
        .pop_handler,
        .retry_op,
        => &.{},
    };
}

/// Debug mnemonic for an opcode (its Zig enum tag name, e.g. "push_const").
pub fn mnemonic(op: OpCode) []const u8 {
    return @tagName(op);
}

test "mnemonic: every opcode maps to a non-empty name" {
    for (std.meta.tags(OpCode)) |op| {
        try std.testing.expect(mnemonic(op).len > 0);
    }
}

test "mnemonic: spot check" {
    try std.testing.expectEqualStrings("push_const", mnemonic(.push_const));
    try std.testing.expectEqualStrings("call_method", mnemonic(.call_method));
    try std.testing.expectEqualStrings("return_block", mnemonic(.return_block));
}

test "operands: no-operand opcodes" {
    try std.testing.expectEqual(@as(usize, 0), operands(.push_nil).len);
    try std.testing.expectEqual(@as(usize, 0), operands(.add).len);
}

test "operands: single u16 index operand" {
    const kinds = operands(.push_const);
    try std.testing.expectEqual(@as(usize, 1), kinds.len);
    try std.testing.expectEqual(OperandKind.u16, kinds[0]);
}

test "operands: call takes two u8 operands" {
    const kinds = operands(.call);
    try std.testing.expectEqualSlices(OperandKind, &.{ .u8, .u8 }, kinds);
}

test "operands: call_method takes a u16 name index and u8 argc" {
    const kinds = operands(.call_method);
    try std.testing.expectEqualSlices(OperandKind, &.{ .u16, .u8 }, kinds);
}

test "opcode fits in one byte and every variant has an operand layout" {
    try std.testing.expectEqual(@as(usize, @sizeOf(OpCode)), 1);
    for (std.meta.tags(OpCode)) |op| {
        _ = operands(op);
    }
}

test "instruction count: 43 opcodes transcribed from fola_plan.md's Week 9 spec" {
    try std.testing.expectEqual(@as(usize, 43), std.meta.fields(OpCode).len - 9);
}

test "instruction count: 4 exception-handling opcodes added for Week 11" {
    try std.testing.expectEqual(@as(usize, 47), std.meta.fields(OpCode).len - 5);
}

test "instruction count: 5 class/module opcodes added for issue #209" {
    try std.testing.expectEqual(@as(usize, 52), std.meta.fields(OpCode).len);
}

test "operands: define_class and define_method take a u16 index and a u8 flag" {
    try std.testing.expectEqualSlices(OperandKind, &.{ .u16, .u8 }, operands(.define_class));
    try std.testing.expectEqualSlices(OperandKind, &.{ .u16, .u8 }, operands(.define_method));
    try std.testing.expectEqualSlices(OperandKind, &.{.u16}, operands(.exec_class_body));
}

test "operands: push_handler takes a u16 class index and u16 handler offset" {
    const kinds = operands(.push_handler);
    try std.testing.expectEqualSlices(OperandKind, &.{ .u16, .u16 }, kinds);
}

test "operands: raise/pop_handler/retry_op take no operands" {
    try std.testing.expectEqual(@as(usize, 0), operands(.raise).len);
    try std.testing.expectEqual(@as(usize, 0), operands(.pop_handler).len);
    try std.testing.expectEqual(@as(usize, 0), operands(.retry_op).len);
}
