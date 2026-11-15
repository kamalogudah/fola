//! True end-to-end tests for the bytecode compiler: real Ruby source text,
//! parsed through Prism, translated to the Fola AST, compiled to bytecode,
//! and disassembled back to text — verifying the whole pipeline produces
//! the expected human-readable output.
//!
//! Every other test in `compiler.zig`/`disassembler.zig` builds its `Chunk`
//! from a manually-constructed AST (`ast.make*` helpers); these tests are
//! the only ones that go source text -> disassembly text.

const std = @import("std");
const testing = std.testing;
const ast = @import("ast");
const prism = @import("prism.zig");
const translator = @import("translator.zig");
const compiler = @import("compiler.zig");
const disassembler = @import("disassembler.zig");

/// Runs the full pipeline (Prism parse -> translate -> compile -> disassemble)
/// on `source` and returns the disassembled text, owned by `gpa`.
fn compileAndDisassemble(gpa: std.mem.Allocator, source: [:0]const u8) ![]u8 {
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
    try disassembler.disassemble(&c.chunk, &out.writer);
    return out.toOwnedSlice();
}

test "e2e: arithmetic on locals disassembles to push_local, push_const, add" {
    const gpa = testing.allocator;
    const text = try compileAndDisassemble(gpa, "x = 1\nx + 2\n");
    defer gpa.free(text);

    try testing.expectEqualStrings(
        \\0000    1 push_nil
        \\0001    | push_const 0 ; 1
        \\0006    | dup
        \\0007    | set_local 0
        \\0010    | pop
        \\0011    2 push_local 0
        \\0014    | push_const 1 ; 2
        \\0019    | add
        \\
    , text);
}

test "e2e: Integer-literal arithmetic is folded at compile time" {
    const gpa = testing.allocator;
    const text = try compileAndDisassemble(gpa, "1 + 2\n");
    defer gpa.free(text);

    try testing.expectEqualStrings(
        \\0000    1 push_const 0 ; 3
        \\
    , text);
}

test "e2e: variable assignment and access \"x = 9\\nx\" disassembles correctly" {
    const gpa = testing.allocator;
    const text = try compileAndDisassemble(gpa, "x = 9\nx\n");
    defer gpa.free(text);

    try testing.expectEqualStrings(
        \\0000    1 push_nil
        \\0001    | push_const 0 ; 9
        \\0006    | dup
        \\0007    | set_local 0
        \\0010    | pop
        \\0011    2 push_local 0
        \\
    , text);
}

test "e2e: method call \"puts 5\" disassembles to implicit push_self and call_method" {
    const gpa = testing.allocator;
    const text = try compileAndDisassemble(gpa, "puts 5\n");
    defer gpa.free(text);

    try testing.expectEqualStrings(
        \\0000    1 push_self
        \\0001    | push_const 0 ; 5
        \\0006    | call_method 1 ; :puts 1 self
        \\
    , text);
}

test "e2e: each instruction shows its source line; a def body its own lines" {
    const gpa = testing.allocator;
    const text = try compileAndDisassemble(gpa,
        \\def f(x)
        \\  x +
        \\    1
        \\end
        \\f(2)
        \\
    );
    defer gpa.free(text);

    // `x + 1` is one expression on line 2, though `1` is on line 3: its
    // `add` is the binary node's, back on line 2.
    try testing.expectEqualStrings(
        \\0000    1 jump 15
        \\0005    2 push_local 0
        \\0008    3 push_const 1 ; 1
        \\0013    2 add
        \\0014    1 return_op
        \\0015    | define_method 0 ; <def f> 0
        \\0021    | push_const 2 ; :f
        \\0026    | pop
        \\0027    5 push_self
        \\0028    | push_const 3 ; 2
        \\0033    | call_method 2 ; :f 1 self
        \\
    , text);
}
