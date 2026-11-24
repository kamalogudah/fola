//! Bytecode disassembler for debugging compiled `Chunk`s.
//!
//! Walks `chunk.code` using `instructions.operands()` to know each
//! instruction's operand layout (so this never duplicates that hand
//! -maintained switch) and `instructions.mnemonic()` for opcode names.
//! `u16` slots, `u32` jump and handler targets, and `u32` pool indices are decoded
//! big-endian, matching `compiler.zig`'s
//! `emitU16`. Constant-pool index operands (`push_const`, and
//! `call_method`'s name index) also print a short preview of the
//! referenced constant, e.g.:
//!
//! ```
//! 0000 push_const 0 ; 42
//! 0003 push_const 1 ; 2
//! 0006 add
//! ```
//!
//! A chunk compiled from source (with a line table, see `Chunk.lines`)
//! also shows each instruction's source line after its offset, or `|`
//! for an instruction on the same line as the one before it:
//!
//! ```
//! 0000    1 push_const 0 ; 42
//! 0003    | push_const 1 ; 2
//! 0006    2 add
//! ```

const std = @import("std");
const instructions = @import("instructions");
const compiler = @import("compiler.zig");
const value = @import("value");

const OpCode = instructions.OpCode;
const Chunk = compiler.Chunk;
const Value = value.Value;


fn writeConstantPreview(v: Value, writer: *std.Io.Writer) !void {
    switch (v) {
        .integer => |n| try writer.print("{d}", .{n}),
        .float => |f| try writer.print("{d}", .{f}),
        .string => |s| try writer.print("\"{s}\"", .{s}),
        .symbol => |s| try writer.print(":{s}", .{s}),
        .function => |f| try writer.print("<def {s}>", .{f.name}),
        .closure => try writer.writeAll("<block>"),
        else => try writer.writeAll("<const>"),
    }
}

/// Disassembles the single instruction starting at `offset`, writing its
/// text form (without a trailing newline handled by the caller — this
/// function writes its own) to `writer`. Returns the offset of the next
/// instruction. `previous` is the offset of the instruction before it, if
/// any, whose line it shows `|` for sharing.
pub fn disassembleInstruction(chunk: *const Chunk, offset: usize, previous: ?usize, writer: *std.Io.Writer) !usize {
    const code = chunk.code.items;
    const op: OpCode = @enumFromInt(code[offset]);
    try writer.print("{d:0>4} ", .{offset});
    if (chunk.lines.items.len > 0) {
        const line = chunk.lineAt(offset);
        if (previous != null and chunk.lineAt(previous.?) == line) {
            try writer.writeAll("   | ");
        } else try writer.print("{d:>4} ", .{line});
    }
    try writer.writeAll(instructions.mnemonic(op));

    var cur = offset + 1;
    const kinds = instructions.operands(op);
    for (kinds, 0..) |kind, i| {
        switch (kind) {
            .u8 => {
                // A `call_method`'s argc carries the `IMPLICIT_SELF` flag.
                const is_call_argc = op == .call_method or op == .call_method_block;
                if (is_call_argc and code[cur] & instructions.IMPLICIT_SELF != 0) {
                    try writer.print(" {d} self", .{code[cur] & ~instructions.IMPLICIT_SELF});
                } else try writer.print(" {d}", .{code[cur]});
                cur += 1;
            },
            .u32 => {
                // A jump or handler target: an absolute bytecode offset.
                try writer.print(" {d}", .{std.mem.readInt(u32, code[cur..][0..4], .big)});
                cur += 4;
            },
            .u16 => {
                try writer.print(" {d}", .{std.mem.readInt(u16, code[cur..][0..2], .big)});
                cur += 2;
            },
            .pool => {
                const idx = std.mem.readInt(u32, code[cur..][0..4], .big);
                try writer.print(" {d}", .{idx});
                cur += 4;

                const is_const_index = i == 0 and switch (op) {
                    .push_const, .call_method, .call_method_block, .get_ivar, .set_ivar, .push_constant, .define_class, .define_module, .exec_class_body, .define_method, .define_singleton_on => true,
                    .set_constant, .push_scoped_constant, .push_class_var, .set_class_var => true,
                    else => false,
                };
                if (is_const_index) {
                    try writer.writeAll(" ; ");
                    try writeConstantPreview(chunk.constants.get(idx), writer);
                }
            },
        }
    }
    try writer.writeAll("\n");
    return cur;
}

/// Disassembles the whole chunk to human-readable text, one instruction
/// per line.
pub fn disassemble(chunk: *const Chunk, writer: *std.Io.Writer) !void {
    var offset: usize = 0;
    var previous: ?usize = null;
    while (offset < chunk.code.items.len) {
        const next = try disassembleInstruction(chunk, offset, previous, writer);
        previous = offset;
        offset = next;
    }
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;
const ast = @import("ast");

test "disassemble: \"1 + 2\" is folded to one push_const with a constant preview" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = compiler.Compiler.init(gpa);
    defer c.deinit();

    const expr = ast.makeBinary(arena, .add, ast.makeInteger(arena, 1), ast.makeInteger(arena, 2));
    try c.compileProgram(expr);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try disassemble(&c.chunk, &out.writer);

    // Integer-literal arithmetic is folded: `1 + 2` is the constant 3.
    try testing.expectEqualStrings(
        \\0000 push_const 0 ; 3
        \\
    , out.written());
}

test "disassemble: call_method prints its name-index preview and argc" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = compiler.Compiler.init(gpa);
    defer c.deinit();

    const args = arena.alloc(ast.Node, 1);
    args[0] = ast.makeInteger(arena, 5);
    try c.compileProgram(ast.makeCall(arena, null, "puts", args, null));

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try disassemble(&c.chunk, &out.writer);

    try testing.expectEqualStrings(
        \\0000 push_self
        \\0001 push_const 0 ; 5
        \\0006 call_method 1 ; :puts 1 self
        \\
    , out.written());
}

test "disassemble: no-operand and local-index opcodes format without a constant preview" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = compiler.Compiler.init(gpa);
    defer c.deinit();

    const statements = arena.alloc(ast.Node, 2);
    statements[0] = ast.makeLocalVarWrite(arena, "x", ast.makeInteger(arena, 9));
    statements[1] = ast.makeLocalVarRead(arena, "x");
    try c.compileProgram(ast.makeProgram(arena, statements));

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try disassemble(&c.chunk, &out.writer);

    try testing.expectEqualStrings(
        \\0000 push_nil
        \\0001 push_const 0 ; 9
        \\0006 dup
        \\0007 set_local 0
        \\0010 pop
        \\0011 push_local 0
        \\
    , out.written());
}

test "disassemble: build_range prints its exclusive flag; append_splat has no operand" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const arena = fola_ast.toArena();

    var c = compiler.Compiler.init(gpa);
    defer c.deinit();

    const elements = arena.alloc(ast.Node, 1);
    elements[0] = ast.makeSplat(arena, ast.makeRange(arena, ast.makeInteger(arena, 1), ast.makeInteger(arena, 3), false));
    try c.compileProgram(ast.makeNode(arena, ast.ArrayLiteralNode{ .loc = ast.Location.none(), .elements = elements }));

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try disassemble(&c.chunk, &out.writer);

    try testing.expectEqualStrings(
        \\0000 build_array 0
        \\0003 push_const 0 ; 1
        \\0008 push_const 1 ; 3
        \\0013 build_range 1
        \\0015 append_splat
        \\
    , out.written());
}
