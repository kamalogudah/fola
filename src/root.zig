//! By convention, root.zig is the root source file when making a package.
const std = @import("std");

/// C bindings for the Prism Ruby parser.
pub const prism = @import("compiler/prism.zig");

/// Fola Abstract Syntax Tree definitions.
pub const ast = @import("ast");

/// Prism-to-Fola AST translator.
pub const translator = @import("compiler/translator.zig");

/// Runtime value system for the tree-walking interpreter.
pub const value = @import("value");

/// Environment/scope management for the tree-walking interpreter.
pub const env = @import("vm/env.zig");

/// Pure Array operations backing the Array builtin methods.
pub const array = @import("vm/array.zig");

/// Pure Hash operations backing the Hash builtin methods.
pub const hash = @import("vm/hash.zig");

/// Pure String operations backing the String builtin methods.
pub const string = @import("vm/string.zig");

/// Pure `Kernel#sprintf`/`Kernel#format` implementation.
pub const kernel = @import("vm/kernel.zig");

/// Tree-walking evaluator for the Fola AST.
pub const eval = @import("vm/eval.zig");

/// Bytecode instruction set for the Fola VM.
pub const instructions = @import("instructions");

/// AST -> bytecode compiler.
pub const compiler = @import("compiler/compiler.zig");

/// Constant pool backing `Chunk.constants` (interns strings/symbols).
pub const constant_pool = @import("constant_pool");

/// Bytecode disassembler for debugging compiled `Chunk`s.
pub const disassembler = @import("compiler/disassembler.zig");

/// Minimal operand stack over `Value`, verifying push/pop/dup/swap
/// semantics ahead of the Week 10 VM execution loop.
pub const stack = @import("vm/stack.zig");

/// Call frame representation (function, ip, bp, block, self).
pub const frame = @import("vm/frame.zig");

/// VM frame stack, bp-relative local variable storage, and the bytecode
/// execution engine that runs a compiled `Chunk` on a `Stack`.
pub const vm = @import("vm/vm.zig");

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

test "e2e: acceptance — if 1 > 0 evaluates to yes" {
    const gpa = std.testing.allocator;
    const source = "if 1 > 0\n  \"yes\"\nelse\n  \"no\"\nend\n";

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
    try std.testing.expectEqualStrings("yes", result.string);
}

test "e2e: if/elsif/else chain picks the matching branch" {
    const gpa = std.testing.allocator;
    const source = "x = 2\nif x == 1\n  \"one\"\nelsif x == 2\n  \"two\"\nelse\n  \"other\"\nend\n";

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
    try std.testing.expectEqualStrings("two", result.string);
}

test "e2e: while loop increments a counter" {
    const gpa = std.testing.allocator;
    const source = "i = 0\nwhile i < 3\n  i = i + 1\nend\nputs i\n";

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
    try std.testing.expectEqualStrings("3\n", w.buffered());
    try std.testing.expectEqual(@as(i64, 3), environment.get("i").?.integer);
}

test "e2e: until loop desugars to while-not and increments a counter" {
    const gpa = std.testing.allocator;
    const source = "i = 0\nuntil i == 3\n  i = i + 1\nend\nputs i\n";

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
    try std.testing.expectEqualStrings("3\n", w.buffered());
    try std.testing.expectEqual(@as(i64, 3), environment.get("i").?.integer);
}

test "e2e: nested if inside a while loop body" {
    const gpa = std.testing.allocator;
    const source =
        \\i = 0
        \\evens = 0
        \\while i < 4
        \\  if i % 2 == 0
        \\    evens = evens + 1
        \\  end
        \\  i = i + 1
        \\end
        \\puts evens
        \\
    ;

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
    try std.testing.expectEqualStrings("2\n", w.buffered());
}

test "e2e: acceptance — recursive factorial(5) evaluates to 120" {
    const gpa = std.testing.allocator;
    const source =
        \\def factorial(n)
        \\  if n <= 1
        \\    1
        \\  else
        \\    n * factorial(n - 1)
        \\  end
        \\end
        \\puts factorial(5)
        \\
    ;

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
    try std.testing.expectEqualStrings("120\n", w.buffered());
}

test "e2e: nested if/elsif/else inside a method classifies its argument" {
    const gpa = std.testing.allocator;
    const source =
        \\def classify(n)
        \\  if n < 0
        \\    "negative"
        \\  else
        \\    if n == 0
        \\      "zero"
        \\    else
        \\      "positive"
        \\    end
        \\  end
        \\end
        \\puts classify(-5)
        \\puts classify(0)
        \\puts classify(5)
        \\
    ;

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
    try std.testing.expectEqualStrings("negative\nzero\npositive\n", w.buffered());
}

test "e2e: while loop inside a method sums 1..n" {
    const gpa = std.testing.allocator;
    const source =
        \\def sum_upto(n)
        \\  total = 0
        \\  i = 1
        \\  while i <= n
        \\    total = total + i
        \\    i = i + 1
        \\  end
        \\  total
        \\end
        \\puts sum_upto(5)
        \\
    ;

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
    try std.testing.expectEqualStrings("15\n", w.buffered());
}

test "e2e: calling an undefined method from within another method's body produces UnknownMethod" {
    const gpa = std.testing.allocator;
    const source =
        \\def caller
        \\  this_method_was_never_defined
        \\end
        \\caller
        \\
    ;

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

test "e2e: acceptance — class definition with initialize and Point.new(1, 2)" {
    const gpa = std.testing.allocator;
    const source =
        \\class Point
        \\  def initialize(x, y)
        \\    @x = x
        \\    @y = y
        \\  end
        \\end
        \\p = Point.new(1, 2)
        \\
    ;

    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var trans = translator.Translator.init(gpa, &fola_ast_obj, source);
    defer trans.deinit();
    const fola_ast = translator.translate(&trans, root);
    try std.testing.expect(!trans.hasErrors());
    try std.testing.expectEqual(@as(usize, 2), fola_ast.program.statements.len);

    var environment = env.Environment.init(gpa, null);
    defer environment.deinit();
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    _ = try eval.eval(fola_ast, &environment, gpa, &w);

    const p = environment.get("p") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Point", p.object.class.name);
    try std.testing.expectEqual(@as(i64, 1), p.object.ivars.get("@x").?.integer);
    try std.testing.expectEqual(@as(i64, 2), p.object.ivars.get("@y").?.integer);
}

test "e2e: acceptance — attr_accessor provides working getters and setters" {
    const gpa = std.testing.allocator;
    const source =
        \\class Point
        \\  attr_accessor :x, :y
        \\  def initialize(x, y)
        \\    @x = x
        \\    @y = y
        \\  end
        \\end
        \\p = Point.new(1, 2)
        \\p.x = 10
        \\p.x
        \\
    ;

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
    try std.testing.expectEqual(@as(i64, 10), result.integer);

    const p = environment.get("p") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 10), p.object.ivars.get("@x").?.integer);
    try std.testing.expectEqual(@as(i64, 2), p.object.ivars.get("@y").?.integer);
}

test "e2e: attr_reader exposes an instance variable getter" {
    const gpa = std.testing.allocator;
    const source =
        \\class Box
        \\  attr_reader :value
        \\  def initialize(v)
        \\    @value = v
        \\  end
        \\end
        \\b = Box.new(7)
        \\puts b.value
        \\
    ;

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
}

test "e2e: attr_writer setter updates an instance variable" {
    const gpa = std.testing.allocator;
    const source =
        \\class Box
        \\  attr_writer :value
        \\  def initialize(v)
        \\    @value = v
        \\  end
        \\end
        \\b = Box.new(1)
        \\b.value = 9
        \\
    ;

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

    const b = environment.get("b") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 9), b.object.ivars.get("@value").?.integer);
}

test "e2e: acceptance — Point class with initialize, accessors, and distance evaluates to 5.0" {
    const gpa = std.testing.allocator;
    const source =
        \\class Point
        \\  attr_accessor :x, :y
        \\  def initialize(x, y)
        \\    @x = x
        \\    @y = y
        \\  end
        \\  def distance(other)
        \\    dx = @x - other.x
        \\    dy = @y - other.y
        \\    Math.sqrt(dx*dx + dy*dy)
        \\  end
        \\end
        \\p1 = Point.new(0, 0)
        \\p2 = Point.new(3, 4)
        \\d = p1.distance(p2)
        \\puts d
        \\
    ;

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
    try std.testing.expectEqualStrings("5\n", w.buffered());

    const d = environment.get("d") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 5.0), d.float);
}

test "e2e: instance method calls — getters, setters, and multiple methods" {
    const gpa = std.testing.allocator;
    const source =
        \\class Pair
        \\  attr_accessor :left, :right
        \\  def initialize(l, r)
        \\    @left = l
        \\    @right = r
        \\  end
        \\end
        \\a = Pair.new(1, 2)
        \\puts a.left
        \\puts a.right
        \\a.right = 22
        \\puts a.right
        \\
    ;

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
    try std.testing.expectEqualStrings("1\n2\n22\n", w.buffered());

    const a = environment.get("a") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 1), a.object.ivars.get("@left").?.integer);
    try std.testing.expectEqual(@as(i64, 22), a.object.ivars.get("@right").?.integer);
}

test "e2e: instance variables are isolated between objects of the same class" {
    const gpa = std.testing.allocator;
    const source =
        \\class Point
        \\  attr_accessor :x
        \\  def initialize(x)
        \\    @x = x
        \\  end
        \\end
        \\a = Point.new(100)
        \\b = Point.new(2)
        \\a.x = 200
        \\puts a.x
        \\puts b.x
        \\
    ;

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
    try std.testing.expectEqualStrings("200\n2\n", w.buffered());

    const a = environment.get("a") orelse return error.TestUnexpectedResult;
    const b = environment.get("b") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 200), a.object.ivars.get("@x").?.integer);
    try std.testing.expectEqual(@as(i64, 2), b.object.ivars.get("@x").?.integer);
}

test "e2e: method resolution dispatches to the receiver's class" {
    const gpa = std.testing.allocator;
    const source =
        \\class Alpha
        \\  def label
        \\    "alpha"
        \\  end
        \\end
        \\class Beta
        \\  def label
        \\    "beta"
        \\  end
        \\end
        \\a = Alpha.new
        \\b = Beta.new
        \\puts a.label
        \\puts b.label
        \\
    ;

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
    try std.testing.expectEqualStrings("alpha\nbeta\n", w.buffered());
}

//------------------------------------------------------------------------------
// Objects & Classes — Part 2: inheritance, modules, and method resolution
//------------------------------------------------------------------------------

test "e2e: module include composes methods and respects MRO precedence" {
    const gpa = std.testing.allocator;
    const source =
        "module Greetable\n  def greet\n    \"hello\"\n  end\nend\n" ++
        "module Formal\n  def greet\n    \"good day\"\n  end\nend\n" ++
        "module Composed\n  include Greetable\n  def farewell\n    \"bye\"\n  end\nend\n" ++
        "class Person\n  include Greetable\nend\n" ++
        "class Greeter\n  include Greetable\n  include Formal\nend\n" ++
        "class Custom\n  include Formal, Composed\n  def greet\n    \"custom\"\n  end\nend\n" ++
        "puts Person.new.greet\nputs Greeter.new.greet\n" ++
        "puts Custom.new.greet\nputs Custom.new.farewell\n";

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

    try std.testing.expectEqualStrings("hello\ngood day\ncustom\nbye\n", w.buffered());
    try std.testing.expect(environment.getConstant("Greetable").?.class.is_module);
    try std.testing.expectEqual(@as(usize, 2), environment.getConstant("Custom").?.class.included_modules.items.len);
}

// Objects & Classes — Part 2: inheritance and method resolution
//------------------------------------------------------------------------------

test "e2e: child method overrides an inherited method" {
    const gpa = std.testing.allocator;
    const source = "class Animal\n  def speak\n    \"some sound\"\n  end\nend\n" ++
        "class Dog < Animal\n  def speak\n    \"woof\"\n  end\nend\n" ++
        "dog = Dog.new\ndog.speak\n";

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

    try std.testing.expectEqualStrings("woof", result.string);
    const animal = environment.getConstant("Animal") orelse return error.TestUnexpectedResult;
    const dog_class = environment.getConstant("Dog") orelse return error.TestUnexpectedResult;
    try std.testing.expect(dog_class.class.superclass == animal.class);
}

test "e2e: MRO selects nearest method and inherits initialize" {
    const gpa = std.testing.allocator;
    const source = "class Grandparent\n  def initialize(name)\n    @name = name\n  end\n" ++
        "  def label\n    \"grandparent\"\n  end\nend\n" ++
        "class Parent < Grandparent\n  def label\n    \"parent\"\n  end\nend\n" ++
        "class Child < Parent\nend\nchild = Child.new(\"Rex\")\nchild.label\n";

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

    try std.testing.expectEqualStrings("parent", result.string);
    const child = environment.get("child") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Rex", child.object.ivars.get("@name").?.string);
}

test "e2e: invalid superclass definitions report errors" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { source: []const u8, expected: eval.EvalError }{
        .{ .source = "class Child < Missing\nend\n", .expected = error.UndefinedConstant },
        .{ .source = "class Child < 1\nend\n", .expected = error.TypeMismatch },
    };

    for (cases) |case| {
        var fola_ast_obj = ast.Ast.init(gpa);
        defer fola_ast_obj.deinit();
        const prism_arena = prism.pm_arena_new();
        defer prism.pm_arena_free(prism_arena);
        const root = prism.parse(prism_arena, case.source);
        var trans = translator.Translator.init(gpa, &fola_ast_obj, case.source);
        defer trans.deinit();
        const fola_ast = translator.translate(&trans, root);
        try std.testing.expect(!trans.hasErrors());

        var environment = env.Environment.init(gpa, null);
        defer environment.deinit();
        var buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try std.testing.expectError(case.expected, eval.eval(fola_ast, &environment, gpa, &w));
        try std.testing.expect(environment.getConstant("Child") == null);
    }
}

test "e2e: unknown method errors after exhausting inheritance chain" {
    const gpa = std.testing.allocator;
    const source = "class Parent\nend\nclass Child < Parent\nend\nChild.new.missing\n";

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

test "e2e: super delegation, singleton methods, and class instance variables" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const runtime_alloc = runtime_arena.allocator();
    const source =
        \\class Animal
        \\  def speak
        \\    "sound"
        \\  end
        \\end
        \\class Dog < Animal
        \\  def speak
        \\    super + " woof"
        \\  end
        \\end
        \\puts Dog.new.speak
        \\class Base
        \\  def label(value)
        \\    value + " base"
        \\  end
        \\  def no_args
        \\    "none"
        \\  end
        \\  def wrap(value)
        \\    yield value
        \\  end
        \\  def self.kind(value)
        \\    value + " parent"
        \\  end
        \\  def self.store(value)
        \\    @value = value
        \\  end
        \\  def self.value
        \\    @value
        \\  end
        \\end
        \\class Child < Base
        \\  def label(value)
        \\    super(value + " child")
        \\  end
        \\  def no_args(ignored)
        \\    super()
        \\  end
        \\  def wrap(value)
        \\    super
        \\  end
        \\  def self.kind(value)
        \\    super(value) + " child"
        \\  end
        \\end
        \\puts Child.new.label("start")
        \\puts Child.new.no_args("ignored")
        \\puts Child.new.wrap("ok") { |value| value + " block" }
        \\puts Child.kind("class")
        \\Child.store(7)
        \\puts Child.value
        \\puts Base.value
        \\
    ;

    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);
    var trans = translator.Translator.init(gpa, &fola_ast_obj, source);
    defer trans.deinit();
    const fola_ast = translator.translate(&trans, root);
    try std.testing.expect(!trans.hasErrors());

    var environment = env.Environment.init(runtime_alloc, null);
    defer environment.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    _ = try eval.eval(fola_ast, &environment, runtime_alloc, &w);

    try std.testing.expectEqualStrings(
        "sound woof\nstart child base\nnone\nok block\nclass parent child\n7\n\n",
        w.buffered(),
    );
    const base = environment.getConstant("Base").?.class;
    const child = environment.getConstant("Child").?.class;
    try std.testing.expect(base.ivars.get("@value") == null);
    try std.testing.expectEqual(@as(i64, 7), child.ivars.get("@value").?.integer);
}

test "e2e: super without a matching ancestor method is unknown" {
    const gpa = std.testing.allocator;
    const source = "class Parent\nend\nclass Child < Parent\n  def missing\n    super\n  end\nend\nChild.new.missing\n";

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
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.UnknownMethod, eval.eval(fola_ast, &environment, gpa, &w));
}

//------------------------------------------------------------------------------
// Standard Types & Operations: Arrays
//
// Runtime values are backed by an ArenaAllocator: array storage is
// heap-allocated and shared by reference, and `Value` has no `deinit`, so
// the arena reclaims everything in one shot.
//------------------------------------------------------------------------------

/// Parse, translate, and evaluate `source`, returning whatever it printed.
/// The arena (freed by the caller) owns every runtime value, including the
/// heap-allocated array storage.
fn evalPrinted(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: []const u8, buf: []u8) ![]const u8 {
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);
    var trans = translator.Translator.init(gpa, &fola_ast_obj, source);
    defer trans.deinit();
    const fola_ast = translator.translate(&trans, root);
    try std.testing.expect(!trans.hasErrors());

    var environment = env.Environment.init(arena, null);
    defer environment.deinit();
    var w: std.Io.Writer = .fixed(buf);
    _ = try eval.eval(fola_ast, &environment, arena, &w);
    return w.buffered();
}

test "e2e: array indexing and element assignment" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\arr = [10, 20, 30]
        \\puts arr[0]
        \\puts arr[-1]
        \\puts arr[5]
        \\arr[1] = 99
        \\puts arr
        \\arr[4] = 50
        \\puts arr
        \\arr[-1] = 55
        \\puts arr.last
        \\
    ;

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "10\n30\n\n[10, 99, 30]\n[10, 99, 30, nil, 50]\n55\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: array push, pop, shift, unshift, and size queries" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\arr = [2, 3]
        \\arr.push(4)
        \\arr << 5
        \\puts arr
        \\puts arr.pop
        \\puts arr.shift
        \\arr.unshift(0, 1)
        \\puts arr
        \\puts arr.length
        \\puts arr.size
        \\puts arr.empty?
        \\puts [].empty?
        \\puts arr.first
        \\puts arr.last
        \\puts arr.first(2)
        \\puts arr.last(2)
        \\
    ;

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "[2, 3, 4, 5]\n5\n2\n[0, 1, 3, 4]\n4\n4\nfalse\ntrue\n0\n4\n[0, 1]\n[3, 4]\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: array each, map, select, reject, and find with blocks" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts [1, 2, 3].map { |n| n * 2 }
        \\puts [1, 2, 3, 4].select { |n| n % 2 == 0 }
        \\puts [1, 2, 3, 4].reject { |n| n % 2 == 0 }
        \\puts [1, 2, 3, 4].find { |n| n > 2 }
        \\puts [1, 2, 3].find { |n| n > 9 }
        \\out = []
        \\[1, 2, 3].each { |n| out.push(n + 10) }
        \\puts out
        \\puts [1, 2].each { |n| n }
        \\
    ;

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "[2, 4, 6]\n[2, 4]\n[1, 3]\n3\n\n[11, 12, 13]\n[1, 2]\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: array sort, reverse, uniq, compact, flatten, and membership" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts [3, 1, 2].sort
        \\puts [3, 1, 2].sort { |a, b| b - a }
        \\puts [1, 2, 3].reverse
        \\puts [1, 2, 1, 3, 1].uniq
        \\puts [1, nil, 2, nil].compact
        \\puts [[1, [2, 3]], 4].flatten
        \\puts [[1, [2, 3]], 4].flatten(1)
        \\puts [1, 2, 3].include?(2)
        \\puts [1, 2, 3].include?(9)
        \\puts [1, 2, 3].index(3)
        \\puts [1, 2, 3].index(9)
        \\puts [10, 20, 30].index { |n| n > 10 }
        \\
    ;

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "[1, 2, 3]\n[3, 2, 1]\n[3, 2, 1]\n[1, 2, 3]\n[1, 2]\n[1, 2, 3, 4]\n[1, [2, 3], 4]\ntrue\nfalse\n2\n\n1\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: array join, split, and string elements" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts [1, 2, 3].join(", ")
        \\puts [1, 2, 3].join
        \\puts [1, [2, 3]].join("-")
        \\puts [[1, 2], "x", nil].join(",")
        \\puts [1, 0, 2, 0, 3].split(0)
        \\puts ["a", "b"].map { |s| s + "!" }
        \\puts ["x", nil, 1]
        \\
    ;

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "1, 2, 3\n123\n1-2-3\n1,2,x,\n[[1], [2], [3]]\n[\"a!\", \"b!\"]\n[\"x\", nil, 1]\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: array reduce and inject accumulate with a block" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts [1, 2, 3, 4].reduce(0) { |acc, n| acc + n }
        \\puts [1, 2, 3, 4].inject { |acc, n| acc * n }
        \\puts [].reduce(5) { |acc, n| acc + n }
        \\puts [5].reduce { |acc, n| acc + n }
        \\
    ;

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "10\n24\n5\n5\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: Week 8 milestone — select/map/join chaining" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\arr = [1, 2, 3, 4, 5]
        \\result = arr.select { |n| n > 2 }.map { |n| n * n }.join(", ")
        \\puts result
        \\
    ;

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "9, 16, 25\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

//------------------------------------------------------------------------------
// Standard Types & Operations: Hashes
//
// Hash values share the same reference-semantics story as arrays: the backing
// map is heap-allocated and shared by `Value` copies, and the runtime arena
// (freed by the caller) reclaims it in one shot.
//------------------------------------------------------------------------------

test "e2e: hash literals, indexing, and element assignment" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\h = {a: 1, "b" => 2}
        \\puts h[:a]
        \\puts h["b"]
        \\puts h[:z]
        \\h[:c] = 3
        \\puts h[:c]
        \\h["b"] = 20
        \\puts h["b"]
        \\puts h.length
        \\puts h.size
        \\puts h.empty?
        \\e = {}
        \\puts e.empty?
        \\
    ;

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "1\n2\n\n3\n20\n3\n3\nfalse\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: hash keys, values, to_a, to_h, and each family with blocks" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\h = {a: 1, b: 2}
        \\puts h.keys
        \\puts h.values
        \\puts h.to_a
        \\puts h.keys.length
        \\puts h.to_h.length
        \\out = []
        \\h.each { |k, v| out.push(k); out.push(v) }
        \\puts out
        \\ks = []
        \\h.each_key { |k| ks.push(k) }
        \\puts ks
        \\vs = []
        \\h.each_value { |v| vs.push(v) }
        \\puts vs
        \\
    ;

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "[:a, :b]\n[1, 2]\n[[:a, 1], [:b, 2]]\n2\n2\n[:a, 1, :b, 2]\n[:a, :b]\n[1, 2]\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: hash has_key?, has_value?, and delete" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\h = {a: 1, b: 2}
        \\puts h.has_key?(:a)
        \\puts h.has_key?(:z)
        \\puts h.key?(:b)
        \\puts h.has_value?(1)
        \\puts h.has_value?(9)
        \\puts h.value?(2)
        \\puts h.delete(:a)
        \\puts h.delete(:z)
        \\puts h
        \\puts h.length
        \\
    ;

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\nfalse\ntrue\ntrue\nfalse\ntrue\n1\n\n{:b=>2}\n1\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: hash merge, merge!, and clear" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\a = {x: 1, y: 2}
        \\b = {y: 20, z: 3}
        \\puts a.merge(b)
        \\puts a
        \\puts a.merge({x: 9}, {w: 4})
        \\puts a.merge(b) { |k, old, new| old + new }
        \\puts a.merge!(b)
        \\puts a
        \\puts a.merge!({y: 100}) { |k, old, new| old + new }
        \\puts a
        \\a.clear
        \\puts a
        \\puts a.empty?
        \\puts a.length
        \\
    ;

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{:x=>1, :y=>20, :z=>3}\n{:x=>1, :y=>2}\n{:x=>9, :y=>2, :w=>4}\n{:x=>1, :y=>22, :z=>3}\n{:x=>1, :y=>20, :z=>3}\n{:x=>1, :y=>20, :z=>3}\n{:x=>1, :y=>120, :z=>3}\n{:x=>1, :y=>120, :z=>3}\n{}\ntrue\n0\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: hash fetch with defaults and block fallback" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\h = {a: 1}
        \\puts h.fetch(:a)
        \\puts h.fetch(:z, 99)
        \\puts h.fetch(:z, 100) { |k| k }
        \\puts h.fetch(:z) { |k| k }
        \\puts h.fetch("a", 7)
        \\
    ;

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "1\n99\nz\nz\n7\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: hash dig descends nested hashes, missing steps are nil" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\h = {a: {b: {c: 42}}}
        \\puts h.dig(:a, :b, :c)
        \\puts h.dig(:a, :b)
        \\puts h.dig(:a, :b, :nope)
        \\puts h.dig(:a, :nope)
        \\puts h.dig(:nope, :b)
        \\puts h
        \\nested = {a: {b: 1}, c: [1, 2]}
        \\puts nested
        \\
    ;

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "42\n{:c=>42}\n\n\n\n{:a=>{:b=>{:c=>42}}}\n{:a=>{:b=>1}, :c=>[1, 2]}\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: hash iteration accumulation and combined methods" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\h = {b: 2, a: 1, c: 3}
        \\out = []
        \\h.each { |k, v| out.push(v) }
        \\puts out
        \\puts out.reduce(0) { |acc, v| acc + v }
        \\puts h.keys.length + h.values.length
        \\puts h.merge({d: 4}).length
        \\puts h.has_key?(:a)
        \\puts h.has_value?(3)
        \\
    ;

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "[2, 1, 3]\n6\n6\n4\ntrue\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: hash merge and access chained in a single pipeline" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\prices = {apple: 1, banana: 2}
        \\updated = prices.merge({cherry: 3, apple: 10})
        \\puts updated.keys
        \\puts updated.values
        \\puts updated.to_a.select { |pair| pair[1] > 2 }.map { |pair| pair[0] }
        \\puts updated.fetch(:banana) + updated.fetch(:cherry)
        \\
    ;

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "[:apple, :banana, :cherry]\n[10, 2, 3]\n[:apple, :cherry]\n5\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

//------------------------------------------------------------------------------
// Standard Types & Operations: Strings
//
// Strings are immutable `[]const u8` slices (see src/vm/string.zig), so every
// transform below returns a fresh buffer or a sub-slice; the runtime arena
// reclaims them in one shot.
//------------------------------------------------------------------------------

test "e2e: string concatenation, repetition, and append" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts "foo" + "bar"
        \\puts "ab" * 3
        \\puts "ab" * 0
        \\puts "foo" << "bar"
        \\puts "x" * 2 + "y" * 2
        \\
    ;

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "foobar\nababab\n\nfoobar\nxxyy\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: string upcase, downcase, capitalize, length, and empty" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts "Hello World".upcase
        \\puts "Hello World".downcase
        \\puts "hELLO world".capitalize
        \\puts "ups".length
        \\puts "ups".size
        \\puts "".empty?
        \\puts "x".empty?
        \\
    ;

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "HELLO WORLD\nhello world\nHello world\n3\n3\ntrue\nfalse\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: string strip, lstrip, and rstrip" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts "  hi  ".strip
        \\puts "  hi  ".lstrip
        \\puts "  hi  ".rstrip
        \\
    ;

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "hi\nhi  \n  hi\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: string indexing, slicing, and element assignment" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts "hello"[1]
        \\puts "hello"[-1]
        \\puts "hello"[9]
        \\puts "hello"[1, 3]
        \\puts "hello"[-2, 2]
        \\puts "hello"[4, 0]
        \\puts "hello"[9, 3]
        \\s = "hello"
        \\puts(s[1] = "E")
        \\puts(s[0, 2] = "XX")
        \\
    ;

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "e\no\n\nell\nlo\n\n\nE\nXX\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: string split with separators, whitespace, and limits" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts "a,b,c".split(",")
        \\puts "a,b,,c,".split(",")
        \\puts "  a b c ".split
        \\puts "a,b,c".split(",", 2)
        \\
    ;

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "[\"a\", \"b\", \"c\"]\n[\"a\", \"b\", \"\", \"c\"]\n[\"a\", \"b\", \"c\"]\n[\"a\", \"b,c\"]\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: string include?, start_with?, and end_with?" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts "hello world".include?("lo w")
        \\puts "hello world".include?("xyz")
        \\puts "hello".start_with?("he")
        \\puts "hello".start_with?("lo")
        \\puts "hello".start_with?("h", "x")
        \\puts "hello".end_with?("llo")
        \\puts "hello".end_with?("lo")
        \\puts "hello".end_with?("x", "lo")
        \\
    ;

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\nfalse\ntrue\nfalse\ntrue\ntrue\ntrue\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: string gsub and sub with string and block replacements" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts "bob and bob".gsub("bob", "Rob")
        \\puts "bob and bob".sub("bob", "Rob")
        \\puts "abc".gsub("x", "-")
        \\puts "one two two three".gsub("two") { |m| m.upcase }
        \\puts "bob".sub("b") { |m| m.upcase }
        \\
    ;

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Rob and Rob\nRob and bob\nabc\none TWO TWO three\nBob\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: string reverse, to_i, to_f, to_s, inspect, and intern" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts "hello".reverse
        \\puts "42abc".to_i
        \\puts "-42".to_i
        \\puts "abc".to_i
        \\puts "0x1A".to_i(0)
        \\puts "11".to_i(2)
        \\puts "3.14xyz".to_f
        \\puts "-2.5".to_f
        \\puts "5".to_f
        \\puts "abc".to_f
        \\puts "hi".to_s
        \\puts "hi".inspect
        \\puts "a\nb".inspect
        \\puts "name".intern == :name
        \\
    ;

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "olleh\n42\n-42\n0\n26\n3\n3.14\n-2.5\n5\n0\nhi\n\"hi\"\n\"a\\nb\"\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: string manipulation pipeline — chained transforms" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts "  Hello World  ".strip.downcase.gsub("o", "0").reverse
        \\puts "the quick brown fox".split(" ").map { |w| w.capitalize }.join(" ")
        \\puts "a-b-c".split("-").map { |s| s.upcase }.join("_")
        \\
    ;

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "dlr0w 0lleh\nThe Quick Brown Fox\nA_B_C\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

//------------------------------------------------------------------------------
// Standard Types & Operations: Symbols
//
// Symbols are interned identifiers (`Value.symbol`, a `[]const u8`). They
// support literal creation, structural equality, and use as Hash keys, but
// — unlike Array/Hash/String — have no method dispatch yet: `eval.zig`'s
// receiver switch only special-cases array/hash/string/object/class, so a
// call like `:x.to_s` raises `UnknownMethod`. This test covers what's
// actually implemented today.
//------------------------------------------------------------------------------

test "e2e: symbol literals, equality, and hash keys" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts :name
        \\puts [:name]
        \\puts :name == :name
        \\puts :name == :other
        \\puts :name == "name"
        \\puts :name == "name".intern
        \\h = {name: "Ada", role: :engineer}
        \\puts h[:name]
        \\puts h[:role]
        \\puts h.keys
        \\
    ;

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "name\n[:name]\ntrue\nfalse\nfalse\ntrue\nAda\nengineer\n[:name, :role]\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

//------------------------------------------------------------------------------
// Kernel module (issue #101): p/pp, sprintf/format, raise/fail, exit/abort,
// rand/srand, warn, catch/throw. Available in any scope without explicit
// import, matching `puts`/`print`'s existing bare-call dispatch in
// `evalCall`. `loop`, `open`, `sleep`, `eval`, `binding`, and `caller` are
// tracked separately (issue #198) — they need infrastructure (a `break`/
// iteration protocol, file I/O, runtime compilation, call-frame source
// tracking) this evaluator doesn't have yet.
//------------------------------------------------------------------------------

test "e2e: p prints inspect form and returns its argument(s)" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\p nil
        \\p "hi"
        \\x = p(42)
        \\puts x
        \\y = p(1, "two")
        \\puts y
        \\
    ;

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        // `p(1, "two")` itself prints each argument's inspect form on its
        // own line ("1", "\"two\"") before `puts y` prints the array it
        // returned in bracketed form.
        "nil\n\"hi\"\n42\n42\n1\n\"two\"\n[1, \"two\"]\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: pp behaves like p" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\pp :sym
        \\
    ;

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(":sym\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: sprintf and format render a formatted string" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts sprintf("%s is %d", "Ada", 36)
        \\puts format("%.2f", 3.14159)
        \\
    ;

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Ada is 36\n3.14\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: raise with a String propagates a RuntimeError with that message" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source = "raise \"boom\"\n";

    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root_node = prism.parse(prism_arena, source);
    var trans = translator.Translator.init(gpa, &fola_ast_obj, source);
    defer trans.deinit();
    const fola_ast = translator.translate(&trans, root_node);
    try std.testing.expect(!trans.hasErrors());

    var environment = env.Environment.init(runtime_arena.allocator(), null);
    defer environment.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try std.testing.expectError(error.RaisedException, eval.eval(fola_ast, &environment, runtime_arena.allocator(), &w));
    try std.testing.expectEqualStrings("RuntimeError", environment.pending_exception.object.class.name);
    try std.testing.expectEqualStrings("boom", environment.pending_exception.object.ivars.get("@message").?.string);
}

test "e2e: raise with a custom exception class carries the given message" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source = "class MyError\nend\nraise MyError, \"custom\"\n";

    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root_node = prism.parse(prism_arena, source);
    var trans = translator.Translator.init(gpa, &fola_ast_obj, source);
    defer trans.deinit();
    const fola_ast = translator.translate(&trans, root_node);
    try std.testing.expect(!trans.hasErrors());

    var environment = env.Environment.init(runtime_arena.allocator(), null);
    defer environment.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try std.testing.expectError(error.RaisedException, eval.eval(fola_ast, &environment, runtime_arena.allocator(), &w));
    try std.testing.expectEqualStrings("MyError", environment.pending_exception.object.class.name);
    try std.testing.expectEqualStrings("custom", environment.pending_exception.object.ivars.get("@message").?.string);
}

test "e2e: raise with just a class defaults the message to the class name" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source = "class MyError\nend\nraise MyError\n";

    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root_node = prism.parse(prism_arena, source);
    var trans = translator.Translator.init(gpa, &fola_ast_obj, source);
    defer trans.deinit();
    const fola_ast = translator.translate(&trans, root_node);
    try std.testing.expect(!trans.hasErrors());

    var environment = env.Environment.init(runtime_arena.allocator(), null);
    defer environment.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try std.testing.expectError(error.RaisedException, eval.eval(fola_ast, &environment, runtime_arena.allocator(), &w));
    try std.testing.expectEqualStrings("MyError", environment.pending_exception.object.ivars.get("@message").?.string);
}

test "e2e: fail is a plain alias for raise" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source = "fail \"nope\"\n";

    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root_node = prism.parse(prism_arena, source);
    var trans = translator.Translator.init(gpa, &fola_ast_obj, source);
    defer trans.deinit();
    const fola_ast = translator.translate(&trans, root_node);
    try std.testing.expect(!trans.hasErrors());

    var environment = env.Environment.init(runtime_arena.allocator(), null);
    defer environment.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try std.testing.expectError(error.RaisedException, eval.eval(fola_ast, &environment, runtime_arena.allocator(), &w));
    try std.testing.expectEqualStrings("nope", environment.pending_exception.object.ivars.get("@message").?.string);
}

test "e2e: rand(n) stays within [0, n) and srand reseeds deterministically" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\srand(42)
        \\a = rand(100)
        \\srand(42)
        \\b = rand(100)
        \\puts a == b
        \\puts a >= 0
        \\puts a < 100
        \\
    ;

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\ntrue\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: warn writes its arguments like puts" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source = "warn \"careful\"\n";

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("careful\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: catch/throw with a matching tag returns the thrown value" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\result = catch(:done) do
        \\  throw(:done, 42)
        \\  99
        \\end
        \\puts result
        \\
    ;

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("42\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: catch with no throw returns the block's normal result" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\result = catch(:tag) do
        \\  1 + 1
        \\end
        \\puts result
        \\
    ;

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("2\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: throw with a non-matching tag propagates past an inner catch to an outer one" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\result = catch(:outer) do
        \\  catch(:inner) do
        \\    throw(:outer, "escaped")
        \\  end
        \\  "unreached"
        \\end
        \\puts result
        \\
    ;

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("escaped\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: throw with no enclosing catch reports Thrown" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source = "throw(:nobody_listening)\n";

    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root_node = prism.parse(prism_arena, source);
    var trans = translator.Translator.init(gpa, &fola_ast_obj, source);
    defer trans.deinit();
    const fola_ast = translator.translate(&trans, root_node);
    try std.testing.expect(!trans.hasErrors());

    var environment = env.Environment.init(runtime_arena.allocator(), null);
    defer environment.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try std.testing.expectError(error.Thrown, eval.eval(fola_ast, &environment, runtime_arena.allocator(), &w));
}
