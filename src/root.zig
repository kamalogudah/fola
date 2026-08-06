//! By convention, root.zig is the root source file when making a package.
const std = @import("std");

/// C bindings for the Prism Ruby parser.
pub const prism = @import("compiler/prism.zig");

/// Fola Abstract Syntax Tree definitions.
pub const ast = @import("ast");

/// Prism-to-Fola AST translator.
pub const translator = @import("compiler/translator.zig");

/// Runtime value system for the tree-walking interpreter.
pub const value = @import("vm/value.zig");

/// Environment/scope management for the tree-walking interpreter.
pub const env = @import("vm/env.zig");

/// Tree-walking evaluator for the Fola AST.
pub const eval = @import("vm/eval.zig");

/// Basic math helper (placeholder from scaffold).
pub fn add(a: i32, b: i32) i32 {
    return a + b;
}

//------------------------------------------------------------------------------
// Re-exported tests
//------------------------------------------------------------------------------

test "basic add functionality" {
    try std.testing.expect(add(3, 7) == 10);
}

//------------------------------------------------------------------------------
// End-to-end tests: parse (Prism) -> translate (Fola AST) -> evaluate
//------------------------------------------------------------------------------

test "e2e: parses and evaluates \"1 + 2\"" {
    const gpa = std.testing.allocator;
    const source = "1 + 2\n";

    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var trans = translator.Translator.init(gpa, &fola_ast_obj, source);
    defer trans.deinit();
    const fola_ast = translator.translate(&trans, root);
    try std.testing.expect(!trans.hasErrors());

    var environment = env.Environment.init(gpa, null);
    defer environment.deinit();
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const result = try eval.eval(fola_ast, &environment, gpa, &w);
    try std.testing.expectEqual(@as(i64, 3), result.integer);
}

test "e2e: variable assignment and lookup" {
    const gpa = std.testing.allocator;
    const source = "x = 3\ny = 4\nputs x + y\n";

    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var trans = translator.Translator.init(gpa, &fola_ast_obj, source);
    defer trans.deinit();
    const fola_ast = translator.translate(&trans, root);
    try std.testing.expect(!trans.hasErrors());

    var environment = env.Environment.init(gpa, null);
    defer environment.deinit();
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    _ = try eval.eval(fola_ast, &environment, gpa, &w);
    try std.testing.expectEqualStrings("7\n", w.buffered());
    try std.testing.expectEqual(@as(i64, 3), environment.get("x").?.integer);
}

test "e2e: string concatenation" {
    const gpa = std.testing.allocator;
    const source = "\"foo\" + \"bar\"\n";

    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var trans = translator.Translator.init(gpa, &fola_ast_obj, source);
    defer trans.deinit();
    const fola_ast = translator.translate(&trans, root);
    try std.testing.expect(!trans.hasErrors());

    var environment = env.Environment.init(gpa, null);
    defer environment.deinit();
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const result = try eval.eval(fola_ast, &environment, gpa, &w);
    defer gpa.free(result.string);
    try std.testing.expectEqualStrings("foobar", result.string);
}

test "e2e: mixed types produce a TypeMismatch error" {
    const gpa = std.testing.allocator;
    const source = "1 + \"a\"\n";

    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var trans = translator.Translator.init(gpa, &fola_ast_obj, source);
    defer trans.deinit();
    const fola_ast = translator.translate(&trans, root);
    try std.testing.expect(!trans.hasErrors());

    var environment = env.Environment.init(gpa, null);
    defer environment.deinit();
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try std.testing.expectError(error.TypeMismatch, eval.eval(fola_ast, &environment, gpa, &w));
}

test "e2e: calling an undefined method produces an UnknownMethod error" {
    const gpa = std.testing.allocator;
    const source = "undefined_var\n";

    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var trans = translator.Translator.init(gpa, &fola_ast_obj, source);
    defer trans.deinit();
    const fola_ast = translator.translate(&trans, root);
    try std.testing.expect(!trans.hasErrors());

    var environment = env.Environment.init(gpa, null);
    defer environment.deinit();
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try std.testing.expectError(error.UnknownMethod, eval.eval(fola_ast, &environment, gpa, &w));
}
