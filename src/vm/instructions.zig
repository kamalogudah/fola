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
    try std.testing.expectEqual(@as(usize, 43), std.meta.fields(OpCode).len);
}
