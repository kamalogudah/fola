//! By convention, root.zig is the root source file when making a package.
const std = @import("std");

/// C bindings for the Prism Ruby parser.
pub const prism = @import("compiler/prism.zig");

/// Fola Abstract Syntax Tree definitions.
pub const ast = @import("ast");

/// RDoc/YARD comments associated with AST definitions.
pub const doc_parser = @import("compiler/doc_parser.zig");
pub const doc_generator = @import("compiler/doc_generator.zig");

test {
    _ = @import("spec_test.zig");
    _ = wasi;
    _ = crypto;
    _ = js;
    _ = profiler;
    _ = wasm;
    _ = native;
    _ = doc_parser;
    _ = doc_generator;
    _ = security;
    _ = i18n;
    _ = icu;
    _ = aot_loader;
}

/// Parser for the type expressions used by optional annotations.
pub const type_syntax = @import("compiler/type_syntax.zig");

/// Best-effort type inference for Fola AST expressions and local bindings.
pub const type_inference = @import("compiler/type_inference.zig");

/// Conservative whole-program summaries for native specialization.
pub const whole_program_analysis = @import("compiler/whole_program_analysis.zig");

/// Compile-time validation of annotated Fola AST nodes.
pub const type_checker = @import("compiler/type_checker.zig");

/// Prism-to-Fola AST translator.
pub const translator = @import("compiler/translator.zig");

/// Source parsing for `require`/`load` and `__END__` detection for `DATA`.
pub const loader = @import("compiler/loader.zig");

/// Program-wide static dependency loader for AOT compilation units.
pub const aot_loader = @import("compiler/aot_loader.zig");

/// Runtime value system for the tree-walking interpreter.
pub const value = @import("value");

/// Environment/scope management for the tree-walking interpreter.
pub const env = @import("vm/env.zig");

/// Pure Array operations backing the Array builtin methods.
pub const array = @import("vm/array.zig");

/// Pure Hash operations backing the Hash builtin methods.
pub const hash = @import("vm/hash.zig");

/// Cryptographic hashes, HMAC, Argon2 password derivation, and secure random.
pub const crypto = @import("vm/crypto.zig");

/// CLDR plural rules, locale tags and negotiation, and the built-in
/// localization data behind `I18n`.
pub const i18n = @import("vm/i18n.zig");

/// ICU collation and normalization (loaded with `dlopen`) behind
/// `I18n.compare`, `I18n.sort` and `I18n.normalize`.
pub const icu = @import("vm/icu.zig");

/// Pure String operations backing the String builtin methods.
pub const string = @import("vm/string.zig");

/// Pure `Kernel#sprintf`/`Kernel#format` implementation.
pub const kernel = @import("vm/kernel.zig");

/// Path helpers and filesystem wrappers backing the File builtin class.
pub const file = @import("vm/file.zig");

/// Globbing, directory listing, and tree operations backing the Dir,
/// FileUtils, and Tempfile builtins.
pub const dir = @import("vm/dir.zig");

/// Networking wrappers backing the TCPSocket, TCPServer, UDPSocket, and
/// Socket builtins.
pub const socket = @import("vm/socket.zig");

/// URI parsing, formatting, and escaping backing the URI builtins.
pub const uri = @import("vm/uri.zig");

/// SQLite binding (loaded at runtime) backing the `SQLite3` builtins.
pub const sqlite = @import("vm/sqlite.zig");

/// The Redis wire protocol backing the `Redis` builtin client.
pub const redis = @import("vm/redis.zig");

/// The HTTP client and response-class table backing Net::HTTP.
pub const http = @import("vm/http.zig");

/// Calendar math, time zones, and formatting backing the Time builtin.
pub const time = @import("vm/time.zig");

/// Parsing and validation backing the Date and DateTime builtins.
pub const date = @import("vm/date.zig");

/// Process ids, fork, wait, kill, and wait statuses backing Process.
pub const process = @import("vm/process.zig");

/// WASI system calls backing the `WASI` builtin module.
pub const wasi = @import("vm/wasi.zig");

/// The JavaScript bridge backing the `JS` builtin module (browser runtime).
pub const js = @import("vm/js.zig");

/// WebAssembly binary reading/writing and `fola build`'s WASI bundler.
pub const wasm = @import("compiler/wasm.zig");
/// Standalone native executables: a prebuilt runtime plus the program.
pub const native = @import("compiler/native.zig");

/// Tree-walking evaluator for the Fola AST.
pub const eval = @import("vm/eval.zig");
/// Sandbox mode, the filesystem jail, network allow lists and `$SAFE`.
pub const security = @import("vm/security.zig");

/// Conservative mark-and-sweep heap the `run` command evaluates on.
pub const gc_heap = @import("vm/gc_heap.zig");

/// The built-in CPU and memory profiler behind `require 'profile'`.
pub const profiler = @import("vm/profiler.zig");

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
pub const vm_bridge = @import("vm/vm_bridge.zig");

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

test "e2e: unannotated assignment infers Integer" {
    const source = "x = 10\n";
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const parsed = prism.parse(prism_arena, source);
    var trans = translator.Translator.init(std.testing.allocator, &tree, source);
    defer trans.deinit();
    const program = translator.translate(&trans, parsed);
    try std.testing.expect(!trans.hasErrors());

    var inference = type_inference.Engine.init(std.testing.allocator);
    defer inference.deinit();
    _ = try inference.infer(program);
    const inferred = inference.local("x") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Integer", inferred.named.name);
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

test "e2e: calling an undefined method raises NoMethodError" {
    const gpa = std.testing.allocator;
    // Exceptions outlive `eval`: run in an arena.
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    var buf: [128]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), "undefined_var\n", &buf, error.RaisedException);
    defer environment.deinit();
    try expectRaised(&environment, "NoMethodError", "undefined method 'undefined_var' for main");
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

test "e2e: calling an undefined method from within another method's body raises NoMethodError" {
    const gpa = std.testing.allocator;
    // Exceptions outlive `eval`: run in an arena.
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    var buf: [128]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), "def caller\n  this_method_was_never_defined\nend\ncaller\n", &buf, error.RaisedException);
    defer environment.deinit();
    try expectRaised(&environment, "NoMethodError", "undefined method 'this_method_was_never_defined' for main");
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
        .{ .source = "class Child < Missing\nend\n", .expected = error.RaisedException },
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

        // A raised `NameError` outlives `eval`: run in an arena.
        var runtime_arena = std.heap.ArenaAllocator.init(gpa);
        defer runtime_arena.deinit();
        const rt = runtime_arena.allocator();
        var environment = env.Environment.init(rt, null);
        defer environment.deinit();
        var buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try std.testing.expectError(case.expected, eval.eval(fola_ast, &environment, rt, &w));
        try std.testing.expect(environment.getConstant("Child") == null);
    }
}

test "e2e: unknown method raises NoMethodError after exhausting inheritance chain" {
    const gpa = std.testing.allocator;
    // Exceptions outlive `eval`: run in an arena.
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    var buf: [128]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), "class Parent\nend\nclass Child < Parent\nend\nChild.new.missing\n", &buf, error.RaisedException);
    defer environment.deinit();
    try expectRaised(&environment, "NoMethodError", "undefined method 'missing' for an instance of Child");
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

test "e2e: super without a matching ancestor method raises NoMethodError" {
    const gpa = std.testing.allocator;
    // Exceptions outlive `eval`: run in an arena.
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    var buf: [128]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), "class Parent\nend\nclass Child < Parent\n  def missing\n    super\n  end\nend\nChild.new.missing\n", &buf, error.RaisedException);
    defer environment.deinit();
    try expectRaised(&environment, "NoMethodError", "super: no superclass method 'missing' for an instance of Child");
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

    if (gcStressInterval()) |interval| return evalPrintedOnGcHeap(fola_ast, interval, buf);

    var environment = env.Environment.init(arena, null);
    defer environment.deinit();
    loader.install(&environment);
    var w: std.Io.Writer = .fixed(buf);
    _ = try eval.eval(fola_ast, &environment, arena, &w);
    return w.buffered();
}

/// `FOLA_GC_STRESS=N` runs the `evalPrinted` tests on a collecting heap that
/// collects every `N` allocations, as `fola run` would with the same setting,
/// to catch values the collector fails to see.
fn gcStressInterval() ?usize {
    const setting = std.c.getenv("FOLA_GC_STRESS") orelse return null;
    const interval = std.fmt.parseInt(usize, std.mem.span(setting), 10) catch return null;
    return if (interval == 0) null else interval;
}

fn evalPrintedOnGcHeap(fola_ast: ast.Node, interval: usize, buf: []u8) ![]const u8 {
    // Threads or FFI in an earlier test block collection process-wide.
    gc_heap.unblockCollectionForTesting();
    const heap = try gc_heap.Heap.create(std.testing.allocator, @frameAddress());
    defer heap.destroy();
    heap.stress_interval = interval;
    const runtime = heap.allocator();

    var environment = env.Environment.init(runtime, null);
    defer environment.deinit();
    environment.objects_allocator = std.testing.allocator;
    heap.after_sweep = .{ .context = &environment, .func = struct {
        fn prune(context: *anyopaque, h: *gc_heap.Heap) void {
            const e: *env.Environment = @ptrCast(@alignCast(context));
            e.pruneObjects(h, struct {
                fn isLive(heap_context: *anyopaque, ptr: *const anyopaque) bool {
                    return @as(*gc_heap.Heap, @ptrCast(@alignCast(heap_context))).isAllocated(ptr);
                }
            }.isLive);
        }
    }.prune };
    loader.install(&environment);
    var w: std.Io.Writer = .fixed(buf);
    _ = try eval.eval(fola_ast, &environment, runtime, &w);
    return w.buffered();
}

/// Parse, translate, and evaluate `source`, asserting it fails with
/// `expected` — returning the `Environment` (still owned by the caller, who
/// must `deinit()` it) so callers can inspect `pending_exception`/
/// `pending_throw_tag` afterward, the way the `raise`/`throw` tests do.
/// Checks the exception `eval` left pending in `environment` is a
/// `class_name` with `message`.
fn expectRaised(environment: *env.Environment, class_name: []const u8, message: []const u8) !void {
    const exc = environment.pending_exception;
    try std.testing.expect(exc == .object);
    try std.testing.expectEqualStrings(class_name, exc.object.class.name);
    try std.testing.expectEqualStrings(message, exc.object.ivars.get("@message").?.string);
}

fn evalExpectError(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: []const u8, buf: []u8, expected: anyerror) !env.Environment {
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
    loader.install(&environment);
    var w: std.Io.Writer = .fixed(buf);
    try std.testing.expectError(expected, eval.eval(fola_ast, &environment, arena, &w));
    return environment;
}

/// Parse, translate, and evaluate `source`, returning the resulting `Value`
/// directly instead of printed output — for assertions that need to inspect
/// the value itself (e.g. class identity, pointer distinctness after `dup`)
/// rather than its printed form.
fn evalValue(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: []const u8) !value.Value {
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
    var buf: [16]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    return try eval.eval(fola_ast, &environment, arena, &w);
}

test "e2e: case/in literal, bindings, wildcard, alternatives, and arrays" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { source: []const u8, expected: bool }{
        .{ .source = "case [0, 1]\nin [a, b]\n  a + b == 1\nend", .expected = true },
        .{ .source = "case 1\nin 1\n  true\nelse\n  false\nend", .expected = true },
        .{ .source = "case 2\nin 1\n  true\nelse\n  false\nend", .expected = false },
        .{ .source = "case 2\nin 1 | 2\n  true\nend", .expected = true },
        .{ .source = "case [3, 4]\nin [_, x]\n  x == 4\nend", .expected = true },
        .{ .source = "case [1, 2, 3]\nin [a, b]\n  false\nelse\n  true\nend", .expected = true },
    };
    for (cases) |case| {
        const result = try evalValue(gpa, arena, case.source);
        try std.testing.expect(result == .boolean);
        try std.testing.expectEqual(case.expected, result.boolean);
    }
}

test "e2e: case/in without a match raises NoMatchingPatternError" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [16]u8 = undefined;
    var environment = try evalExpectError(gpa, arena_state.allocator(), "case 2\nin 1\n  true\nend", &buf, error.RaisedException);
    defer environment.deinit();
    try std.testing.expectEqualStrings("NoMatchingPatternError", environment.pending_exception.object.class.name);
}

test "e2e: advanced case/in patterns and guards" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { source: []const u8, expected: bool }{
        .{ .source = "case {x: 1, y: 2}\nin {x:, y:}\n  x + y == 3\nend", .expected = true },
        .{ .source = "case {x: 1}\nin {x:, y:}\n  false\nelse\n  true\nend", .expected = true },
        .{ .source = "case [1, 2, 3, 4]\nin [a, *rest, z]\n  rest == [2, 3]\nend", .expected = true },
        .{ .source = "case [1, 2, 3]\nin [a, b, *rest]\n  rest == [3]\nend", .expected = true },
        .{ .source = "case [1, 2, 3, 4]\nin [*pre, 3, *post]\n  [pre, post] == [[1, 2], [4]]\nend", .expected = true },
        .{ .source = "case [1, 2, 3, 4]\nin [*, 2, x, *] if x == 3\n  true\nelse\n  false\nend", .expected = true },
        .{ .source = "case [1, 2, 3]\nin [*, 9, *]\n  false\nelse\n  true\nend", .expected = true },
        // Like Ruby, a failed guard does not backtrack into the find pattern: x binds to 1.
        .{ .source = "case [1, 2, 3]\nin [*, x, *] if x == 2\n  false\nin [*, 2, y] if y == 3\n  true\nend", .expected = true },
        .{ .source = "case [1, 2]\nin [a, b, *rest]\n  rest == []\nend", .expected = true },
        .{ .source = "case [1]\nin [a, b, *rest]\n  false\nelse\n  true\nend", .expected = true },
        .{ .source = "case {x: 1, y: 2, z: 3}\nin {x: 1, y:}\n  y == 2\nend", .expected = true },
        .{ .source = "case [1, 2]\nin {x:}\n  false\nelse\n  true\nend", .expected = true },
        .{ .source = "case {outer: [1, {x: 2}]}\nin {outer: [a, {x:}]} if a < x\n  x == 2\nend", .expected = true },
        .{ .source = "case [0, 2]\nin [a, b] if a > 0\n  false\nin [a, b] if b > 0\n  true\nend", .expected = true },
    };
    for (cases) |case| {
        const result = try evalValue(gpa, arena, case.source);
        try std.testing.expect(result == .boolean);
        try std.testing.expectEqual(case.expected, result.boolean);
    }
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

test "e2e: lazy enumerator streams infinite range" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts (1..Float::INFINITY).lazy.map { |n| n * n }.select { |n| n > 100 }.first(5)
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("[121, 144, 169, 196, 225]\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: lazy map, select, reject, flat_map, zip, take, and drop" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\seq = [1, 2, 3, 4].lazy
        \\puts seq.class == Enumerator::Lazy
        \\puts seq.map { |n| n * 2 }.reject { |n| n == 4 }.take(2).force
        \\puts seq.select { |n| n > 2 }.flat_map { |n| [n, n * 10] }.to_a
        \\puts seq.drop(1).zip([8, 9]).first(3)
        \\puts seq.first(2)
        \\puts seq.first(2)
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("true\n[2, 6]\n[3, 30, 4, 40]\n[[2, 8], [3, 9], [4, nil]]\n[1, 2]\n[1, 2]\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: lazy stages defer blocks and pull only requested values" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\seen = []
        \\seq = (1..Float::INFINITY).lazy.map { |n| seen.push(n); n }.drop(2).take(2)
        \\puts seen
        \\puts seq.force
        \\puts seen
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("[]\n[3, 4]\n[1, 2, 3, 4]\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Enumerable acceptance criteria for Array, Hash and Range" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\p [3, 1, 2].min == 1 && [3, 1, 2].sort_by { |x| -x } == [3, 2, 1]
        \\p({a: 1, b: 2}.select { |k, v| v > 1 } == {b: 2})
        \\p [1, 2].each_with_index.to_a == [[1, 0], [2, 1]]
        \\p (1..4).each_slice(2).to_a == [[1, 2], [3, 4]]
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("true\ntrue\ntrue\ntrue\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Array min, max, sorting, grouping and selection" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\a = [3, 1, 2]
        \\p a.min, a.max, a.min(2), a.max(2), a.minmax, [].min
        \\p a.max { |x, y| y <=> x }, a.min_by { |x| -x }, a.max_by(2) { |x| -x }
        \\p %w[bb a ccc].sort_by { |s| s.size }, [1, 2, 3, 4].partition { |x| x.even? }
        \\p %w[a b a].tally
        \\p [1, 2, 4, 9, 10].chunk_while { |x, y| y == x + 1 }, [1, 2, 4].slice_when { |x, y| y > x + 1 }
        \\p a.filter { |x| x > 1 }, a.find_all { |x| x > 1 }, a.detect { |x| x < 3 }, a.collect { |x| x * 2 }
        \\p a.filter_map { |x| x * 10 if x.odd? }, a.flat_map { |x| [x, x] }, a.collect_concat { |x| [x] }
        \\p [1, "a", :b, 2.5].grep(Integer), %w[apple kiwi].grep(/pp/), (1..9).grep(3..4) { |x| x * 2 }, [1, "a"].grep_v(String)
        \\p a.take(2), a.drop(2), a.take_while { |x| x > 1 }, a.drop_while { |x| x > 1 }
        \\p a.to_a, a.entries, [[1, :x]].to_h, a.to_h { |x| [x, x * x] }, a.inspect, a.to_s
        \\p a.to_set.to_a, -a.first, -(2.5)
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\1
        \\3
        \\[1, 2]
        \\[3, 2]
        \\[1, 3]
        \\nil
        \\1
        \\3
        \\[1, 2]
        \\["a", "bb", "ccc"]
        \\[[2, 4], [1, 3]]
        \\{"a"=>2, "b"=>1}
        \\[[1, 2], [4], [9, 10]]
        \\[[1, 2], [4]]
        \\[3, 2]
        \\[3, 2]
        \\1
        \\[6, 2, 4]
        \\[30, 10]
        \\[3, 3, 1, 1, 2, 2]
        \\[3, 1, 2]
        \\[1]
        \\["apple"]
        \\[6, 8]
        \\[1]
        \\[3, 1]
        \\[2]
        \\[3]
        \\[1, 2]
        \\[3, 1, 2]
        \\[3, 1, 2]
        \\{1=>:x}
        \\{3=>9, 1=>1, 2=>4}
        \\"[3, 1, 2]"
        \\"[3, 1, 2]"
        \\[1, 2, 3]
        \\-3
        \\-2.5
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Array iteration methods and block destructuring" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\out = []
        \\[:a, :b].each_with_index { |x, i| out << [x, i] }
        \\[1, 2, 3].each_slice(2) { |s| out << s }
        \\[1, 2, 3].each_cons(2) { |x, y| out << x + y }
        \\[7, 8].each_index { |i| out << i }
        \\[1, 2].reverse_each { |x| out << x }
        \\[1, 2].each_entry { |x| out << x }
        \\p [1, 2].cycle(2) { |x| out << x }
        \\p out
        \\p [1, 2].each_with_object([]) { |x, memo| memo << x * 3 }
        \\[[1, :a], [2, :b]].each { |n, s| print n, s, " " }
        \\puts
        \\p [[1, 2], [3, 4]].map { |x, y| x * y }, [[1, 2]].map { |pair| pair }
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\nil
        \\[[:a, 0], [:b, 1], [1, 2], [3], 3, 5, 0, 1, 2, 1, 1, 2, 1, 2, 1, 2]
        \\[3, 6]
        \\1a 2b 
        \\[2, 12]
        \\[[1, 2]]
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: block-less iteration methods return Enumerators" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\p [1, 2].each.to_a, [1, 2].each_with_index.to_a
        \\p [1, 2].map.with_index { |x, i| [x, i] }, [1, 2].map.with_index(1).to_a
        \\p [1, 2].each_slice(2).to_a, [1, 2, 3].each_cons(2).to_a, [1, 2].each_slice(2)
        \\p [1, 2, 3].each_with_index.map { |x, i| x * i }, [1, 2, 3].each_slice(2).map(&:sum)
        \\p [1, 2].map.each { |x| x * 2 }, [1, 2, 3].select.with_index { |x, i| i > 0 }
        \\p [5, 6].each.with_object([]) { |x, memo| memo << x }, [1, 2].cycle.first(5), [1, 2].cycle.size
        \\p [1, 2, 3].reverse_each.to_a, [4, 5].each_index.to_a, [3, 1].sort_by.with_index { |x, i| -i }
        \\e = [1, 2].each
        \\p e.next, e.peek, e.next, e.size, e.class == Enumerator
        \\begin
        \\  e.next
        \\rescue StopIteration => err
        \\  p err.message
        \\end
        \\e.rewind
        \\p e.next, e.lazy.map { |x| x * 3 }.to_a
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\[1, 2]
        \\[[1, 0], [2, 1]]
        \\[[1, 0], [2, 1]]
        \\[[1, 1], [2, 2]]
        \\[[1, 2]]
        \\[[1, 2], [2, 3]]
        \\#<Enumerator: [1, 2]:each_slice(2)>
        \\[0, 2, 6]
        \\[3, 3]
        \\[2, 4]
        \\[2, 3]
        \\[5, 6]
        \\[1, 2, 1, 2, 1]
        \\inf
        \\[3, 2, 1]
        \\[0, 1]
        \\[1, 3]
        \\1
        \\2
        \\2
        \\2
        \\true
        \\"iteration reached an end"
        \\1
        \\[3, 6]
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Hash Enumerable methods yield key and value" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\h = {a: 1, b: 2, c: 3}
        \\p h.select { |k, v| v.odd? }, h.filter { |k, v| k == :b }, h.reject { |k, v| v.odd? }
        \\p h.map { |k, v| [k, v * 2] }, h.flat_map { |k, v| [k] }, h.filter_map { |k, v| k if v > 1 }
        \\p h.find { |k, v| v == 2 }, h.detect { |k, v| v > 5 }, h.sum { |k, v| v }
        \\p h.min_by { |k, v| -v }, h.max_by { |k, v| -v }, h.sort_by { |k, v| -v }, h.partition { |k, v| v > 1 }
        \\p h.reduce(0) { |sum, pair| sum + pair[1] }, h.inject { |memo, pair| memo }
        \\h.each_with_index { |pair, i| print pair, i, " " }
        \\puts
        \\p h.each_with_object([]) { |pair, keys| keys << pair[0] }, h.each_slice(2).to_a, {x: 1, y: 1}.map { |k, v| v }.tally
        \\p h.inspect, h.to_s, h.to_h { |k, v| [v, k] }
        \\h.each { |pair| print pair }
        \\h.each_pair { |k, v| print k, v }
        \\puts
        \\p h.each.to_a, h.select.with_index { |pair, i| i > 0 }, h.map.with_index { |pair, i| i }
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\{:a=>1, :c=>3}
        \\{:b=>2}
        \\{:b=>2}
        \\[[:a, 2], [:b, 4], [:c, 6]]
        \\[:a, :b, :c]
        \\[:b, :c]
        \\[:b, 2]
        \\nil
        \\6
        \\[:c, 3]
        \\[:a, 1]
        \\[[:c, 3], [:b, 2], [:a, 1]]
        \\[[[:b, 2], [:c, 3]], [[:a, 1]]]
        \\6
        \\[:a, 1]
        \\[:a, 1]0 [:b, 2]1 [:c, 3]2 
        \\[:a, :b, :c]
        \\[[[:a, 1], [:b, 2]], [[:c, 3]]]
        \\{1=>2}
        \\"{:a=>1, :b=>2, :c=>3}"
        \\"{:a=>1, :b=>2, :c=>3}"
        \\{1=>:a, 2=>:b, 3=>:c}
        \\[:a, 1][:b, 2][:c, 3]a1b2c3
        \\[[:a, 1], [:b, 2], [:c, 3]]
        \\{:b=>2, :c=>3}
        \\[0, 1, 2]
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: finite Ranges answer the new Enumerable methods" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\r = (1..4)
        \\p r.each.to_a, r.map.with_index { |x, i| x * i }, r.each_cons(3).to_a, r.each_with_index.to_a.last
        \\p r.min, r.max { |a, b| b <=> a }, r.minmax, r.min_by { |x| -x }, r.sort_by { |x| -x }
        \\p r.partition(&:even?), r.tally.size, r.take(2), r.drop(3), r.take_while { |x| x < 3 }
        \\p r.each_with_object([]) { |x, memo| memo << x }, r.reverse_each.to_a, r.grep(2..3), r.filter_map { |x| x if x.odd? }
        \\p r.to_h { |x| [x, x] }.size, r.cycle.first(6), r.chunk_while { |a, b| b == a + 1 }, r.to_set.to_a
        \\p (1..Float::INFINITY).each.first(2)
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\[1, 2, 3, 4]
        \\[0, 2, 6, 12]
        \\[[1, 2, 3], [2, 3, 4]]
        \\[4, 3]
        \\1
        \\1
        \\[1, 4]
        \\4
        \\[4, 3, 2, 1]
        \\[[2, 4], [1, 3]]
        \\4
        \\[1, 2]
        \\[4]
        \\[1, 2]
        \\[1, 2, 3, 4]
        \\[4, 3, 2, 1]
        \\[2, 3]
        \\[1, 3]
        \\4
        \\[1, 2, 3, 4, 1, 2]
        \\[[1, 2, 3, 4]]
        \\[1, 2, 3, 4]
        \\[1, 2]
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: min, max, and block-ordered heaps" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\h = MinHeap.new([5, 3, 8])
        \\h << 1
        \\h.push(9, 0)
        \\p h
        \\puts h.pop, h.peek, h.size, h.include?(8), h.empty?
        \\puts h.to_a
        \\puts h.size
        \\puts MaxHeap.new([5, 3, 8]).pop
        \\puts MaxHeap.new.is_a?(Heap)
        \\words = Heap.new(["pear", "fig", "banana", "kiwi"]) { |a, b| a.length < b.length }
        \\puts words.to_a
        \\desc = Heap.new { |a, b| b <=> a }
        \\desc.push(1, 7, 3)
        \\puts desc.pop
        \\p Heap.new.pop
        \\puts h.clear.size
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\#<MinHeap size=6 top=0>
        \\0
        \\1
        \\5
        \\true
        \\false
        \\[1, 3, 5, 8, 9]
        \\5
        \\8
        \\true
        \\["fig", "pear", "kiwi", "banana"]
        \\7
        \\nil
        \\0
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: priority queue pops by priority, ties first in first out" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\pq = PriorityQueue.new
        \\pq.push("low", 1)
        \\pq.push("high", 10)
        \\pq.push("high2", 10)
        \\p pq
        \\puts pq.pop, pq.pop_with_priority, pq.peek_priority, pq.size
        \\jobs = PriorityQueue.new(:min)
        \\jobs.push("b", 2)
        \\jobs.push("a", 1)
        \\jobs.push("c", 3)
        \\puts jobs.to_a
        \\puts jobs.pop, jobs.peek
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\#<PriorityQueue size=3 top="high">
        \\high
        \\["high2", 10]
        \\1
        \\1
        \\["a", "b", "c"]
        \\a
        \\b
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: sorted set keeps unique elements in order" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\s = SortedSet.new([5, 1, 3, 1])
        \\s << 4
        \\s.add(2.5)
        \\puts s
        \\puts s.include?(3), s.include?("x"), s.size
        \\puts s.first, s.last(2), s.min, s.max
        \\puts s.floor(2), s.ceil(4.5), s.between(2, 4)
        \\p s.floor(0)
        \\s.each { |x| print x, " " }
        \\puts
        \\p s.add?(3)
        \\puts s.shift, s.pop, s.to_a
        \\puts s.delete(3).to_a
        \\words = SortedSet.new(["pear", "apple", "fig"])
        \\puts words.to_a
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\#<SortedSet: {1, 2.5, 3, 4, 5}>
        \\true
        \\false
        \\5
        \\1
        \\[4, 5]
        \\1
        \\5
        \\1
        \\5
        \\[2.5, 3, 4]
        \\nil
        \\1 2.5 3 4 5 
        \\nil
        \\1
        \\5
        \\[2.5, 3, 4]
        \\[2.5, 4]
        \\["apple", "fig", "pear"]
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: sorted map orders entries by key" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\m = SortedMap.new({ "b" => 2, "d" => 4 })
        \\m["a"] = 1
        \\m["c"] = 3
        \\m["b"] = 20
        \\p m
        \\puts m["b"], m.keys, m.values, m.size
        \\puts m.first, m.last, m.min_key, m.max_key
        \\puts m.floor("bb"), m.ceil("bb"), m.between("b", "c")
        \\puts m.fetch("z", 0), m.fetch("z") { |k| k * 2 }, m.key?("a"), m.key?(1)
        \\m.each { |k, v| print k, v, " " }
        \\puts
        \\puts m.delete("a"), m.to_h
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\#<SortedMap: {"a"=>1, "b"=>20, "c"=>3, "d"=>4}>
        \\20
        \\["a", "b", "c", "d"]
        \\[1, 20, 3, 4]
        \\4
        \\["a", 1]
        \\["d", 4]
        \\a
        \\d
        \\["b", 20]
        \\["c", 3]
        \\[["b", 20], ["c", 3]]
        \\0
        \\zz
        \\true
        \\false
        \\a1 b20 c3 d4 
        \\1
        \\{"b"=>20, "c"=>3, "d"=>4}
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: LRU cache evicts the least recently used entry" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\c = LRUCache.new(2)
        \\c[:a] = 1
        \\c[:b] = 2
        \\c[:a]
        \\c[:c] = 3
        \\p c
        \\puts c.key?(:b), c.keys, c.size, c.capacity
        \\c.peek(:c)
        \\puts c.getset(:d) { |k| k.to_s * 2 }, c.to_a
        \\puts c.fetch(:zz, 0), c.fetch(:d)
        \\c.max_size = 1
        \\p c
        \\puts c.delete(:d), c.empty?
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\#<LRUCache capacity=2: {:c=>3, :a=>1}>
        \\false
        \\[:c, :a]
        \\2
        \\2
        \\dd
        \\[[:d, "dd"], [:c, 3]]
        \\0
        \\dd
        \\#<LRUCache capacity=1: {:d=>"dd"}>
        \\dd
        \\true
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: trie stores words and answers prefix queries" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\t = Trie.new(["car", "cart", "care", "cat", "dog"])
        \\t["do"] = 42
        \\p t
        \\puts t.include?("car"), t.include?("ca"), t.start_with?("ca"), t.start_with?("cow")
        \\puts t.with_prefix("car"), t.count_prefix("ca"), t["do"], t.longest_prefix("cartoon")
        \\p t.longest_prefix("c")
        \\puts t.delete("cart"), t.size, t.with_prefix("car")
        \\t << "zebra"
        \\t.insert("ant", 1)
        \\puts t.words
        \\t.each { |word, val| print word, "=", val, " " if word.start_with?("d") }
        \\puts
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\#<Trie: {"car"=>true, "care"=>true, "cart"=>true, "cat"=>true, "do"=>42, "dog"=>true}>
        \\true
        \\false
        \\true
        \\false
        \\["car", "care", "cart"]
        \\4
        \\42
        \\cart
        \\nil
        \\true
        \\5
        \\["car", "care"]
        \\["ant", "car", "care", "cat", "do", "dog", "zebra"]
        \\do=42 dog=true 
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: collections stay correct at scale" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    // 20k pseudo-random heap pushes come out sorted; a 20k-operation LRU
    // keeps exactly its capacity, most recent first; and a SortedSet and a
    // Trie with thousands of entries answer lookups.
    const source =
        \\h = MinHeap.new
        \\x = 7
        \\20000.times { x = (x * 1103515245 + 12345) % 2147483648; h << x }
        \\last = -1
        \\ok = true
        \\until h.empty?
        \\  v = h.pop
        \\  ok = false if v < last
        \\  last = v
        \\end
        \\puts ok
        \\c = LRUCache.new(100)
        \\20000.times { |i| c[i] = i * i; c[i - 50] }
        \\puts c.size, c.keys.first, c[19950]
        \\s = SortedSet.new
        \\5000.times { |i| s << (i * 7919) % 5000 }
        \\puts s.size, s.first, s.last, s.floor(2500)
        \\t = Trie.new
        \\3000.times { |i| t << "key" + i.to_s }
        \\puts t.size, t.count_prefix("key29"), t.include?("key2999")
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("true\n100\n19949\n398002500\n5000\n0\n4999\n2500\n3000\n111\ntrue\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: bad collection arguments raise ArgumentError" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const Case = struct { body: []const u8, message: []const u8 };
    const cases = [_]Case{
        .{ .body = "MinHeap.new([1, \"a\"])\n", .message = "comparison of String with Integer failed" },
        .{ .body = "SortedSet.new([1]) << \"a\"\n", .message = "comparison of Integer with String failed" },
        .{ .body = "LRUCache.new(0)\n", .message = "capacity must be positive" },
        .{ .body = "PriorityQueue.new(:middle)\n", .message = "order must be :min or :max" },
    };
    for (cases) |case| {
        var buf: [16]u8 = undefined;
        var environment = try evalExpectError(gpa, arena, case.body, &buf, error.RaisedException);
        defer environment.deinit();
        const exc = environment.pending_exception.object;
        try std.testing.expectEqualStrings("ArgumentError", exc.class.name);
        try std.testing.expectEqualStrings(case.message, exc.ivars.get("@message").?.string);
    }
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

test "e2e: Regexp and MatchData integration" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\m = "hello world".match(/(\w+) (\w+)/)
        \\puts m.captures == ["hello", "world"]
        \\puts m[0]
        \\puts m[1]
        \\puts m.begin(2)
        \\puts m.end(2)
        \\puts "hello world" =~ /world/
        \\puts /(?<word>cat)\k<word>/.match("catcat")[:word]
        \\puts "foobar".match(/foo(?=bar)/)[0]
        \\puts "foobar".match(/(?<=foo)bar/)[0]
        \\puts "catcat".match(/(cat)\1/)[0]
        \\puts "a1 b2".gsub(/(\w)(\d)/, "\\2\\1")
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\nhello world\nhello\n6\n11\n6\ncat\nfoo\nbar\ncatcat\n1a 2b\n",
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
// `evalCall`. `loop`, `open`, `sleep`, and `eval` are tracked
// separately (issue #198) — they need infrastructure this evaluator doesn't
// have yet, split across follow-up tickets by shared dependency:
//   A. `loop`, plus a `break`/`next` control-flow protocol (also needed by
//      `while`, which has no way to exit early today).
//   B. `open` (file I/O) and `sleep` (thread sleep) — no shared infra with
//      each other beyond needing `std.fs`/`std.Thread` wrappers.
// `caller` and `caller_locations` now use the evaluator's source call frames.
// `binding` (and `Binding#local_variables`/`#receiver`) shipped in a later
// session — see the "Class introspection & meta-objects" test block below.
// `Binding#eval` now parses and runs code in its captured scope. General
// `Kernel#eval` still needs a live-scope path rather than a Binding snapshot.
// `exit`/`abort` call `std.process.exit` directly, so they're covered by a
// subprocess test in `main.zig` instead of the in-process tests below.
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
    const source = "class MyError < StandardError\nend\nraise MyError, \"custom\"\n";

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
    const source = "class MyError < StandardError\nend\nraise MyError\n";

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

test "e2e: throw with no enclosing catch raises UncaughtThrowError" {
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

    try std.testing.expectError(error.RaisedException, eval.eval(fola_ast, &environment, runtime_arena.allocator(), &w));
}

test "e2e: Kernel builtins are callable from any scope without explicit import" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\def greet
        \\  puts "hi from a top-level def"
        \\end
        \\greet
        \\class Greeter
        \\  def hello
        \\    puts "hi from an instance method"
        \\  end
        \\end
        \\Greeter.new.hello
        \\catch(:done) do
        \\  puts "hi from a block"
        \\end
        \\
    ;

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "hi from a top-level def\nhi from an instance method\nhi from a block\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: p with no arguments returns nil and writes nothing" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source = "puts p()\n";

    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: sprintf with no arguments is an ArgumentError" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    var buf: [16]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), "sprintf()\n", &buf, error.ArgumentError);
    defer environment.deinit();
}

test "e2e: sprintf with a non-string format is a TypeMismatch" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    var buf: [16]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), "sprintf(5)\n", &buf, error.TypeMismatch);
    defer environment.deinit();
}

test "e2e: raise with more than two arguments is an ArgumentError" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    var buf: [16]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), "raise(\"a\", \"b\", \"c\")\n", &buf, error.ArgumentError);
    defer environment.deinit();
}

test "e2e: raise with an already-built instance propagates it as-is" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class MyError < StandardError
        \\end
        \\e = MyError.new
        \\raise e
        \\
    ;
    var buf: [16]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), source, &buf, error.RaisedException);
    defer environment.deinit();
    try std.testing.expectEqualStrings("MyError", environment.pending_exception.object.class.name);
    // `Exception.new` without a message defaults it to the class name.
    try std.testing.expectEqualStrings("MyError", environment.pending_exception.object.ivars.get("@message").?.string);
}

test "e2e: rand with a Float argument stays within [0, n)" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\srand(1)
        \\a = rand(2.0)
        \\puts a >= 0.0
        \\puts a < 2.0
        \\
    ;
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("true\ntrue\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: rand with a non-positive Integer argument falls back to [0, 1)" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\srand(1)
        \\a = rand(0)
        \\puts a >= 0.0
        \\puts a < 1.0
        \\
    ;
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("true\ntrue\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: srand returns the previous seed" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\srand(42)
        \\prev = srand(99)
        \\puts prev
        \\
    ;
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("42\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: warn writes each of multiple arguments on its own line" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source = "warn(\"a\", \"b\")\n";

    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a\nb\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: catch with the wrong number of arguments is an ArgumentError" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    var buf: [16]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), "catch(:a, :b) do\nend\n", &buf, error.ArgumentError);
    defer environment.deinit();
}

test "e2e: catch with no block is a NoBlockGiven error" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    var buf: [16]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), "catch(:tag)\n", &buf, error.NoBlockGiven);
    defer environment.deinit();
}

test "e2e: throw with no arguments is an ArgumentError" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    var buf: [16]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), "throw()\n", &buf, error.ArgumentError);
    defer environment.deinit();
}

//------------------------------------------------------------------------------
// Object base class (issue #13 part 2): class/singleton_class/nil?,
// is_a?/kind_of?/instance_of?, tap/then/yield_self, dup/clone/freeze/
// frozen?, methods/singleton_methods/instance_variables, send/__send__/
// public_send/respond_to?. Available on every value without an explicit
// import (`evalObjectBuiltin` in eval.zig is checked as a fallback in
// `evalReceiverCall` for every receiver type, including primitives that
// previously couldn't have any method called on them at all). VM (`vm.zig`)
// parity beyond its pre-existing `instance_variable_get` special case is a
// follow-up ticket, since `vm.zig`'s dispatch is entirely separate from
// `eval.zig`'s.
//------------------------------------------------------------------------------

test "e2e: class returns a cached pseudo-class for primitives and the real class for objects" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Animal
        \\end
        \\a = Animal.new
        \\puts 5.class == 5.class
        \\puts 5.class == "x".class
        \\puts a.class == Animal
        \\puts nil.class == false.class
        \\
    ;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\nfalse\ntrue\nfalse\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: is_a?/kind_of? walk the superclass and included-module chain; instance_of? doesn't" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\module Flyable
        \\end
        \\class Animal
        \\end
        \\class Bird < Animal
        \\  include Flyable
        \\end
        \\b = Bird.new
        \\puts b.is_a?(Bird)
        \\puts b.is_a?(Animal)
        \\puts b.kind_of?(Flyable)
        \\puts b.is_a?(Object)
        \\puts b.instance_of?(Animal)
        \\puts b.instance_of?(Bird)
        \\
    ;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\ntrue\ntrue\ntrue\nfalse\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: nil? is true only for nil, including for false" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source = "puts nil.nil?\nputs false.nil?\nputs 0.nil?\n";
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("true\nfalse\nfalse\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: tap yields the receiver and returns it regardless of the block's result" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source = "puts 5.tap { |x| x + 100 }\n";
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("5\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: then/yield_self return the block's result, chainable with tap" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source = "puts 5.tap { |x| x }.then { |x| x + 1 }.yield_self { |x| x * 2 }\n";
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("12\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: dup makes an independent array copy; clone additionally preserves frozen state" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\a = [1, 2, 3]
        \\d = a.dup
        \\d.push(4)
        \\puts a.length
        \\puts d.length
        \\a.freeze
        \\puts a.frozen?
        \\puts d.frozen?
        \\c = a.clone
        \\puts c.frozen?
        \\
    ;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "3\n4\ntrue\nfalse\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: dup/freeze/frozen? on a value type are no-ops that always report frozen" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source = "puts 5.dup\nputs 5.freeze\nputs 5.frozen?\nputs \"hi\".frozen?\n";
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("5\n5\ntrue\ntrue\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: methods/singleton_methods/instance_variables reflect a user-defined class" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Widget
        \\  def self.make
        \\    1
        \\  end
        \\  def initialize
        \\    @label = "w"
        \\  end
        \\  def area
        \\    0
        \\  end
        \\end
        \\w = Widget.new
        \\puts w.methods.include?(:area)
        \\puts w.methods.include?(:class)
        \\puts Widget.singleton_methods.include?(:make)
        \\puts w.instance_variables.include?(:@label)
        \\
    ;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\ntrue\ntrue\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: def obj.name defines singleton methods on objects, classes and modules" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Foo; def hi; "hi"; end; end
        \\a = Foo.new
        \\b = Foo.new
        \\def a.hi; "single"; end
        \\module M; end
        \\def M.util; "util"; end
        \\puts a.hi
        \\puts b.hi
        \\puts M.util
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("single\nhi\nutil\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: class << self and class << obj define singleton methods" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Foo
        \\  class << self
        \\    attr_accessor :count
        \\    def make; new; end
        \\  end
        \\end
        \\Foo.count = 3
        \\puts Foo.count
        \\puts Foo.make.class
        \\o = Object.new
        \\class << o
        \\  def hi; "hi"; end
        \\end
        \\puts o.hi
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("3\nFoo\nhi\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: singleton_class is lazily created and cached per receiver" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Thing
        \\end
        \\t = Thing.new
        \\puts t.singleton_class == t.singleton_class
        \\
    ;
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("true\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: send/__send__/public_send reach user methods, universal methods, and native methods" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Greeter
        \\  def greet(name)
        \\    "hi " + name
        \\  end
        \\end
        \\g = Greeter.new
        \\puts g.send(:greet, "Ada")
        \\puts g.__send__(:greet, "Bob")
        \\puts g.public_send(:greet, "Cy")
        \\puts g.send(:class) == Greeter
        \\puts [1, 2].send(:push, 3)
        \\puts "hi".send(:upcase)
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "hi Ada\nhi Bob\nhi Cy\ntrue\n[1, 2, 3]\nHI\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: respond_to? is true for universal, native, and user methods, false otherwise" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Greeter
        \\  def greet
        \\    "hi"
        \\  end
        \\end
        \\g = Greeter.new
        \\puts g.respond_to?(:greet)
        \\puts g.respond_to?(:bogus)
        \\puts g.respond_to?(:is_a?)
        \\puts [1, 2].respond_to?(:push)
        \\puts Greeter.respond_to?(:new)
        \\
    ;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\nfalse\ntrue\ntrue\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: is_a? with a non-class argument is a TypeMismatch" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    var buf: [16]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), "5.is_a?(5)\n", &buf, error.TypeMismatch);
    defer environment.deinit();
}

test "e2e: tap/then with no block is a NoBlockGiven error" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    var buf: [16]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), "5.tap\n", &buf, error.NoBlockGiven);
    defer environment.deinit();
}

test "e2e: send to an undefined method raises NoMethodError naming it" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    var buf: [16]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), "5.send(:bogus)\n", &buf, error.RaisedException);
    defer environment.deinit();
    try expectRaised(&environment, "NoMethodError", "undefined method 'bogus' for an instance of Integer");
}

test "e2e: Object methods work in a class body, a class method, and a block without any import" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Box
        \\  def describe
        \\    puts self.class == Box
        \\  end
        \\  def self.kind
        \\    puts self.is_a?(Object)
        \\  end
        \\end
        \\Box.new.describe
        \\Box.kind
        \\catch(:done) do
        \\  puts 1.tap { |x| x }.nil?
        \\end
        \\
    ;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\ntrue\nfalse\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: dup returns the same instance value for value types (no identity to copy)" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const result = try evalValue(gpa, runtime_arena.allocator(), "5.dup\n");
    try std.testing.expectEqual(@as(i64, 5), result.integer);
}

//------------------------------------------------------------------------------
// Class introspection & meta-objects (issue #13 part 3): Class#new (already
// covered above)/#allocate/#superclass/#ancestors, #instance_methods/
// #method_defined?, Method/UnboundMethod (`obj.method(:foo)`,
// `SomeClass.instance_method(:foo)`, `#call`/`#unbind`/`#bind`), and Binding
// capture/introspection (`Kernel#binding`, `#local_variables`, `#receiver`).
// Every class now implicitly descends from a lazily-created `Object`
// pseudo-class (see `getBuiltinClass` in eval.zig) so `superclass`/
// `ancestors`/`is_a?(Object)` are meaningful instead of stopping immediately
// — `String`/`Integer`/etc. are resolvable as bare constants for exactly
// this reason (`isBuiltinClassName` in eval.zig). VM (`vm.zig`) parity is a
// follow-up ticket, same as the rest of the Kernel/Object work above.
//------------------------------------------------------------------------------

test "e2e: superclass chains to Object for both user classes and builtin pseudo-classes" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Animal
        \\end
        \\class Dog < Animal
        \\end
        \\puts Dog.superclass == Animal
        \\puts Animal.superclass == Object
        \\puts Integer.superclass == Numeric
        \\puts Numeric.superclass == Object
        \\puts Object.superclass
        \\
    ;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\ntrue\ntrue\ntrue\n\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: allocate skips initialize; new doesn't" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Point
        \\  def initialize
        \\    @x = 0
        \\  end
        \\end
        \\a = Point.allocate
        \\b = Point.new
        \\puts a.instance_variables.length
        \\puts b.instance_variables.length
        \\
    ;
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("0\n1\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: ancestors lists self, included modules, superclasses, and Object in MRO order" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\module Flyable
        \\end
        \\class Animal
        \\end
        \\class Bird < Animal
        \\  include Flyable
        \\end
        \\anc = Bird.ancestors
        \\puts anc.length
        \\puts anc.include?(Bird)
        \\puts anc.include?(Flyable)
        \\puts anc.include?(Animal)
        \\puts anc.include?(Object)
        \\
    ;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "4\ntrue\ntrue\ntrue\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: instance_methods/method_defined? see inherited methods" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Animal
        \\  def speak
        \\    "..."
        \\  end
        \\end
        \\class Dog < Animal
        \\end
        \\puts Dog.instance_methods.include?(:speak)
        \\puts Dog.method_defined?(:speak)
        \\puts Dog.method_defined?(:bogus)
        \\
    ;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\ntrue\nfalse\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: obj.method(:name) returns a bound Method callable via .call" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Greeter
        \\  def greet(name)
        \\    "hi " + name
        \\  end
        \\  def self.shout
        \\    "LOUD"
        \\  end
        \\end
        \\g = Greeter.new
        \\m = g.method(:greet)
        \\puts m.call("Ada")
        \\puts m.name
        \\puts m.owner == Greeter
        \\puts m.receiver == g
        \\sm = Greeter.method(:shout)
        \\puts sm.call
        \\
    ;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "hi Ada\ngreet\ntrue\ntrue\nLOUD\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: unbind/bind round-trip an UnboundMethod onto a compatible receiver" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Greeter
        \\  def greet(name)
        \\    "hi " + name
        \\  end
        \\end
        \\g1 = Greeter.new
        \\m1 = g1.method(:greet)
        \\um = m1.unbind
        \\g2 = Greeter.new
        \\m2 = um.bind(g2)
        \\puts m2.call("Bob")
        \\im = Greeter.instance_method(:greet)
        \\puts im.name
        \\
    ;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("hi Bob\ngreet\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: calling an unbound Method directly, or .receiver on it, is a TypeMismatch" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Greeter
        \\  def greet
        \\    "hi"
        \\  end
        \\end
        \\im = Greeter.instance_method(:greet)
        \\im.call
        \\
    ;
    var buf: [16]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), source, &buf, error.TypeMismatch);
    defer environment.deinit();
}

test "e2e: bind onto an incompatible receiver is a TypeMismatch" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Greeter
        \\  def greet
        \\    "hi"
        \\  end
        \\end
        \\class Other
        \\end
        \\im = Greeter.instance_method(:greet)
        \\im.bind(Other.new)
        \\
    ;
    var buf: [16]u8 = undefined;
    var environment = try evalExpectError(gpa, runtime_arena.allocator(), source, &buf, error.TypeMismatch);
    defer environment.deinit();
}

test "e2e: binding captures locals and self at the point it's called" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\x = 1
        \\y = 2
        \\b = binding
        \\puts b.local_variables.include?(:x)
        \\puts b.local_variables.include?(:y)
        \\
        \\def foo
        \\  a = 10
        \\  binding
        \\end
        \\inner = foo
        \\puts inner.local_variables.include?(:a)
        \\puts inner.local_variables.include?(:x)
        \\
        \\class Greeter
        \\  def hello
        \\    binding
        \\  end
        \\end
        \\g = Greeter.new
        \\gb = g.hello
        \\puts gb.receiver == g
        \\
    ;
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\ntrue\ntrue\nfalse\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: binding eval reads captured locals" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("42\n", try evalPrinted(gpa, runtime_arena.allocator(),
        \\def sample
        \\  x = 40
        \\  binding.eval("x + 2")
        \\end
        \\puts sample
    , &buf));
}

//------------------------------------------------------------------------------
// Integer & the Numeric hierarchy (issue #14): conversions (`to_i`/`to_f`/
// `to_s`/`to_sym`/`chr`/`ord`), rounding (`ceil`/`floor`/`truncate`/`round`),
// predicates (`even?`/`odd?`/`zero?`/`positive?`/`negative?`/…), division
// family (`divmod`/`fdiv`/`modulo`/`remainder`/`div`/`gcd`/`lcm`), and
// iteration (`upto`/`downto`/`times`/`step`). `+`/`-`/`*`/`/`/`%`/`**` and
// the bitwise `<<`/`>>`/`&`/`|`/`^` operators already work as `BinaryNode`s
// (see `evalBinary` in eval.zig) so they aren't re-tested here. `Integer`
// now sits under a lazily-created `Numeric` pseudo-class instead of chaining
// straight to `Object` (see `getBuiltinClass`).
//------------------------------------------------------------------------------

test "e2e: Integer conversions - to_i, to_f, to_s, to_s(base), to_sym, chr, ord" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts 5.to_i
        \\puts 5.to_f
        \\puts 255.to_s
        \\puts 255.to_s(16)
        \\puts 5.to_sym
        \\puts 65.chr
        \\puts 65.ord
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "5\n5\n255\nff\n5\nA\n65\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: Integer rounding - ceil, floor, truncate, round with negative ndigits" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts 1234.ceil(-2)
        \\puts 1234.floor(-2)
        \\puts 1284.round(-2)
        \\puts 1234.truncate(-2)
        \\puts 7.ceil
        \\puts 7.abs
        \\n = 0 - 7
        \\puts n.abs
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "1300\n1200\n1300\n1200\n7\n7\n7\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: Integer predicates - even?, odd?, zero?, nonzero?, positive?, negative?" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts 4.even?
        \\puts 4.odd?
        \\puts 0.zero?
        \\puts 0.nonzero?.nil?
        \\puts 3.nonzero?
        \\puts 5.positive?
        \\puts(-5.negative?)
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\nfalse\ntrue\ntrue\n3\ntrue\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: Integer division family - divmod, fdiv, modulo, remainder, div, gcd, lcm" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts 13.divmod(4)
        \\puts 13.fdiv(4)
        \\puts(-7.modulo(3))
        \\puts(-7.remainder(3))
        \\puts(-7.div(3))
        \\puts 12.gcd(18)
        \\puts 4.lcm(6)
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "[3, 1]\n3.25\n2\n-1\n-3\n6\n12\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: Integer iteration - upto, downto, times, step" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\up = []
        \\1.upto(3) { |i| up.push(i) }
        \\puts up
        \\
        \\down = []
        \\3.downto(1) { |i| down.push(i) }
        \\puts down
        \\
        \\counted = []
        \\5.times { |i| counted.push(i) }
        \\puts counted
        \\
        \\stepped = []
        \\0.step(10, 3) { |i| stepped.push(i) }
        \\puts stepped
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "[1, 2, 3]\n[3, 2, 1]\n[0, 1, 2, 3, 4]\n[0, 3, 6, 9]\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: Numeric is Integer's superclass, and Integer bitwise ops still work" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts Integer.superclass == Numeric
        \\puts 5.is_a?(Numeric)
        \\puts(6 & 3)
        \\puts(6 | 1)
        \\puts(5 ^ 1)
        \\puts(1 << 4)
        \\puts(16 >> 2)
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\ntrue\n2\n7\n4\n16\n4\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

//------------------------------------------------------------------------------
// Float & the Math module (issue #14 part 2): conversions (`to_i`/`to_f`/
// `to_s`/`to_r`), rounding (`ceil`/`floor`/`truncate`/`round`, including
// `Float::INFINITY`/`NAN`-adjacent predicates `finite?`/`infinite?`/`nan?`),
// and `Math`'s constants (`PI`/`E`) and functions (`sqrt`/`cbrt`/`exp`/`log`/
// trig/hyperbolic/`gamma`/`frexp`/`ldexp`/…). See `evalFloatCall`/
// `evalMathModuleCall` in eval.zig.
//------------------------------------------------------------------------------

test "e2e: Float conversions - to_i, to_f, to_s, to_r" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts 3.9.to_i
        \\puts 3.to_f
        \\puts 5.0.to_s
        \\puts 3.14.to_s
        \\puts 0.5.to_r
        \\puts 3.5.to_r
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "3\n3\n5.0\n3.14\n[1, 2]\n[7, 2]\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: Float rounding - ceil, floor, truncate, round, abs" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts 3.2.ceil
        \\puts 3.8.floor
        \\puts 3.8.truncate
        \\puts 3.456.round(2)
        \\puts 3.5.round
        \\n = 0.0 - 2.5
        \\puts n.abs
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "4\n3\n3\n3.46\n4\n2.5\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: Float predicates - finite?, infinite?, nan?, zero?, positive?, negative?" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts 1.0.finite?
        \\big = 10.0 ** 400
        \\puts big.infinite?
        \\puts big.finite?
        \\nan = big - big
        \\puts nan.nan?
        \\puts 0.0.zero?
        \\puts 2.5.positive?
        \\n = 0.0 - 2.5
        \\puts n.negative?
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\n1\nfalse\ntrue\ntrue\ntrue\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: Float division family - divmod, modulo, quo/fdiv" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts 7.5.divmod(2)
        \\puts 7.5.modulo(2)
        \\puts 7.5.quo(2)
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "[3, 1.5]\n1.5\n3.75\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "acceptance: Math.sqrt(16) returns 4.0 and Math.sin(Math.PI/2) returns 1.0" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts Math.sqrt(16) == 4.0
        \\puts Math.sin(Math.PI / 2) == 1.0
        \\
    ;
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: Math constants and functions - PI, E, sqrt, cbrt, exp, log, trig" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts Math.PI
        \\puts Math.E
        \\puts Math.sqrt(16)
        \\puts Math.cbrt(27)
        \\puts Math.exp(0)
        \\puts Math.log(1)
        \\puts Math.log(8, 2)
        \\puts Math.log2(8)
        \\puts Math.log10(100)
        \\puts Math.cos(0)
        \\puts Math.hypot(3, 4)
        \\puts Math.atan2(0, 1)
        \\
    ;
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "3.141592653589793\n2.718281828459045\n4\n3\n1\n0\n3\n3\n2\n1\n5\n0\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

//------------------------------------------------------------------------------
// File & Directory I/O: File
//------------------------------------------------------------------------------

/// A fresh temp directory plus a `dir = "<its cwd-relative path>"` line to
/// prepend to a script, so `File` tests touch only their own scratch space.
const FileTestDir = struct {
    tmp: std.testing.TmpDir,
    prelude: []const u8,

    fn init(arena: std.mem.Allocator) !FileTestDir {
        const tmp = std.testing.tmpDir(.{});
        const prelude = try std.fmt.allocPrint(arena, "dir = \".zig-cache/tmp/{s}\"\n", .{tmp.sub_path});
        return .{ .tmp = tmp, .prelude = prelude };
    }

    fn script(self: FileTestDir, arena: std.mem.Allocator, body: []const u8) ![]const u8 {
        return std.mem.concat(arena, u8, &.{ self.prelude, body });
    }

    fn deinit(self: *FileTestDir) void {
        self.tmp.cleanup();
    }
};

test "acceptance: File.write(\"test.txt\", \"hello\") and File.read(\"test.txt\") round-trip" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\path = File.join(dir, "test.txt")
        \\puts File.write(path, "hello")
        \\puts File.read(path)
        \\
    );
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("5\nhello\n", try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: File predicates, size, stat, and ftype" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\path = File.join(dir, "a.txt")
        \\empty = File.join(dir, "empty.txt")
        \\File.write(path, "abc")
        \\File.write(empty, "")
        \\puts File.exist?(path)
        \\puts File.exists?(File.join(dir, "missing"))
        \\puts File.file?(path)
        \\puts File.file?(dir)
        \\puts File.directory?(dir)
        \\puts File.readable?(path)
        \\puts File.writable?(path)
        \\puts File.size(path)
        \\p File.size?(empty)
        \\puts File.zero?(empty)
        \\puts File.empty?(path)
        \\puts File.ftype(path)
        \\puts File.ftype(dir)
        \\s = File.stat(path)
        \\puts s.size
        \\puts s.file?
        \\puts s.directory?
        \\puts File.mtime(path) == s.mtime
        \\puts s.mtime > 0
        \\
    );
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\nfalse\ntrue\nfalse\ntrue\ntrue\ntrue\n3\nnil\ntrue\nfalse\nfile\ndirectory\n3\ntrue\nfalse\ntrue\ntrue\n",
        try evalPrinted(gpa, arena, source, &buf),
    );
}

test "e2e: File.rename, delete, truncate, chmod, and append mode" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\a = File.join(dir, "a.txt")
        \\b = File.join(dir, "b.txt")
        \\File.write(a, "hello")
        \\puts File.write(a, " world", {mode: "a"})
        \\puts File.read(a)
        \\puts File.rename(a, b)
        \\puts File.exist?(a)
        \\puts File.truncate(b, 5)
        \\puts File.read(b)
        \\puts File.chmod(0600, b)
        \\puts File.stat(b).mode.to_s(8)
        \\puts File.delete(b)
        \\puts File.exist?(b)
        \\
    );
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "6\nhello world\n0\nfalse\n0\nhello\n1\n100600\n1\nfalse\n",
        try evalPrinted(gpa, arena, source, &buf),
    );
}

test "e2e: File.symlink, symlink?, readlink, lstat, and realpath" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\target = File.join(dir, "target.txt")
        \\link = File.join(dir, "link.txt")
        \\File.write(target, "x")
        \\File.symlink("target.txt", link)
        \\puts File.symlink?(link)
        \\puts File.symlink?(target)
        \\puts File.readlink(link)
        \\puts File.ftype(link)
        \\puts File.lstat(link).symlink?
        \\puts File.stat(link).file?
        \\puts File.realpath(link) == File.realpath(target)
        \\
    );
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\nfalse\ntarget.txt\nlink\ntrue\ntrue\ntrue\n",
        try evalPrinted(gpa, arena, source, &buf),
    );
}

test "e2e: File path helpers - basename, dirname, extname, split, join, expand_path" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts File.basename("/a/b/c.rb")
        \\puts File.basename("/a/b/c.rb", ".rb")
        \\puts File.basename("/a/b/c.rb", ".*")
        \\puts File.dirname("/a/b/c.rb")
        \\puts File.dirname("c.rb")
        \\puts File.extname("x.tar.gz")
        \\p File.extname(".bashrc")
        \\p File.split("/a/b")
        \\puts File.join("a", ["b", "c"], "d.txt")
        \\puts File.expand_path("../x", "/tmp/y")
        \\puts File.absolute_path("~", "/w")
        \\puts File.absolute_path?("/x")
        \\puts File.absolute_path?("x")
        \\puts File::SEPARATOR
        \\puts File.superclass == IO
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "c.rb\nc\nc\n/a/b\n.\n.gz\n\"\"\n[\"/a\", \"b\"]\na/b/c/d.txt\n/tmp/x\n/w/~\ntrue\nfalse\n/\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: File.open with a block writes, reads line by line, and closes" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\path = File.join(dir, "lines.txt")
        \\opened = File.open(path, "w") do |f|
        \\  f.puts "one"
        \\  f.print "two\n"
        \\  f.write("three\n", "four\n")
        \\  f << "five"
        \\  f
        \\end
        \\puts opened.closed?
        \\File.open(path) do |f|
        \\  print f.gets
        \\  print f.readline
        \\  puts f.pos
        \\  f.each_line { |l| print "> ", l }
        \\  print "\n"
        \\  puts f.eof?
        \\  p f.gets
        \\  f.rewind
        \\  puts f.read(3)
        \\  f.seek(-4, :END)
        \\  puts f.read
        \\end
        \\puts File.readlines(path).size
        \\File.foreach(path) { |l| print l.upcase }
        \\print "\n"
        \\
    );
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\none\ntwo\n8\n> three\n> four\n> five\ntrue\nnil\none\nfive\n5\nONE\nTWO\nTHREE\nFOUR\nFIVE\n",
        try evalPrinted(gpa, arena, source, &buf),
    );
}

test "e2e: File.new modes - append writes at the end, r+ overwrites in place" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\path = File.join(dir, "m.txt")
        \\File.write(path, "abc")
        \\f = File.new(path, "a+")
        \\puts f.read
        \\f.write("def")
        \\puts f.size
        \\f.close
        \\f = File.new(path, "r+")
        \\f.pos = 1
        \\f.write("XY")
        \\f.rewind
        \\puts f.read
        \\puts f.path == path
        \\f.close
        \\puts File.read(path)
        \\
    );
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "abc\n6\naXYdef\ntrue\naXYdef\n",
        try evalPrinted(gpa, arena, source, &buf),
    );
}

test "e2e: File.read of a missing file raises Errno::ENOENT" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena, "File.read(File.join(dir, \"missing.txt\"))\n");
    var buf: [16]u8 = undefined;
    var environment = try evalExpectError(gpa, arena, source, &buf, error.RaisedException);
    defer environment.deinit();
    const exc = environment.pending_exception.object;
    try std.testing.expectEqualStrings("Errno::ENOENT", exc.class.name);
    try std.testing.expect(std.mem.startsWith(u8, exc.ivars.get("@message").?.string, "No such file or directory - "));
}

test "e2e: IO on a closed or read-only File raises IOError" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const cases = [_]struct { body: []const u8, message: []const u8 }{
        .{ .body = "p = File.join(dir, \"x\")\nFile.write(p, \"\")\nf = File.open(p)\nf.close\nf.read\n", .message = "closed stream" },
        .{ .body = "p = File.join(dir, \"x\")\nFile.write(p, \"\")\nf = File.open(p)\nf.write(\"a\")\n", .message = "not opened for writing" },
        .{ .body = "p = File.join(dir, \"x\")\nf = File.open(p, \"w\")\nf.read\n", .message = "not opened for reading" },
    };
    for (cases) |case| {
        var buf: [16]u8 = undefined;
        var environment = try evalExpectError(gpa, arena, try tmp.script(arena, case.body), &buf, error.RaisedException);
        defer environment.deinit();
        const exc = environment.pending_exception.object;
        try std.testing.expectEqualStrings("IOError", exc.class.name);
        try std.testing.expectEqualStrings(case.message, exc.ivars.get("@message").?.string);
    }
}

test "e2e: a user-defined class File keeps its own methods" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class File
        \\  def self.read(path)
        \\    "mine"
        \\  end
        \\end
        \\puts File.read("anything")
        \\
    ;
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("mine\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

//------------------------------------------------------------------------------
// File & Directory I/O: Dir, FileTest, FileUtils, Pathname, Tempfile
//------------------------------------------------------------------------------

test "acceptance: Dir.entries(\".\").include?(\"test.txt\") after File.write" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    // `Dir.chdir` with a block restores the working directory afterward, so
    // the script can use the acceptance criteria's bare relative paths.
    const source = try tmp.script(arena,
        \\Dir.chdir(dir) do
        \\  File.write("test.txt", "hello")
        \\  puts File.read("test.txt")
        \\  puts Dir.entries(".").include?("test.txt")
        \\end
        \\puts File.exist?("test.txt")
        \\
    );
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("hello\ntrue\nfalse\n", try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Dir.mkdir, entries, children, each_child, exist?, empty?, and rmdir" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\sub = File.join(dir, "sub")
        \\puts Dir.mkdir(sub)
        \\puts Dir.exist?(sub)
        \\puts Dir.exist?(File.join(dir, "missing"))
        \\puts Dir.empty?(sub)
        \\File.write(File.join(sub, "b.txt"), "b")
        \\File.write(File.join(sub, "a.txt"), "a")
        \\puts Dir.empty?(sub)
        \\p Dir.entries(sub).sort
        \\p Dir.children(sub).sort
        \\names = []
        \\Dir.each_child(sub) { |name| names << name }
        \\p names.sort
        \\File.delete(File.join(sub, "a.txt"), File.join(sub, "b.txt"))
        \\puts Dir.rmdir(sub)
        \\puts Dir.exist?(sub)
        \\puts Dir.pwd == File.expand_path(".")
        \\
    );
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "0\ntrue\nfalse\ntrue\nfalse\n[\".\", \"..\", \"a.txt\", \"b.txt\"]\n[\"a.txt\", \"b.txt\"]\n[\"a.txt\", \"b.txt\"]\n0\nfalse\ntrue\n",
        try evalPrinted(gpa, arena, source, &buf),
    );
}

test "e2e: Dir.glob and Dir[] - wildcards, **, braces, hidden files, and blocks" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\Dir.chdir(dir) do
        \\  Dir.mkdir("lib")
        \\  Dir.mkdir("lib/nested")
        \\  File.write("main.rb", "")
        \\  File.write("notes.txt", "")
        \\  File.write(".hidden.rb", "")
        \\  File.write("lib/util.rb", "")
        \\  File.write("lib/nested/deep.rb", "")
        \\  p Dir.glob("*.rb")
        \\  p Dir.glob("**/*.rb")
        \\  p Dir.glob("*.{rb,txt}")
        \\  p Dir.glob("*.rb", File::FNM_DOTMATCH)
        \\  p Dir["lib/*", "*.txt"]
        \\  p Dir.glob(["m*", "n?tes.txt"])
        \\  p Dir.glob("*/")
        \\  p Dir.glob("missing/*")
        \\  Dir.glob("lib/**/*.rb") { |path| puts File.basename(path) }
        \\end
        \\
    );
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\["main.rb"]
        \\["lib/nested/deep.rb", "lib/util.rb", "main.rb"]
        \\["main.rb", "notes.txt"]
        \\[".hidden.rb", "main.rb"]
        \\["lib/nested", "lib/util.rb", "notes.txt"]
        \\["main.rb", "notes.txt"]
        \\["lib/"]
        \\[]
        \\deep.rb
        \\util.rb
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Dir.mktmpdir removes its directory after the block" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\made = Dir.mktmpdir("work", dir) do |path|
        \\  File.write(File.join(path, "x.txt"), "x")
        \\  puts File.basename(path).start_with?("work")
        \\  puts Dir.exist?(path)
        \\  path
        \\end
        \\puts Dir.exist?(made)
        \\kept = Dir.mktmpdir(nil, dir)
        \\puts File.basename(kept).start_with?("d")
        \\puts Dir.exist?(kept)
        \\
    );
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("true\ntrue\nfalse\ntrue\ntrue\n", try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Dir errors raise Errno exceptions" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const cases = [_]struct { body: []const u8, class_name: []const u8 }{
        .{ .body = "Dir.entries(File.join(dir, \"missing\"))\n", .class_name = "Errno::ENOENT" },
        .{ .body = "Dir.mkdir(dir)\n", .class_name = "Errno::EEXIST" },
        .{ .body = "File.write(File.join(dir, \"f\"), \"\")\nDir.rmdir(dir)\n", .class_name = "Errno::ENOTEMPTY" },
    };
    for (cases) |case| {
        var buf: [16]u8 = undefined;
        var environment = try evalExpectError(gpa, arena, try tmp.script(arena, case.body), &buf, error.RaisedException);
        defer environment.deinit();
        try std.testing.expectEqualStrings(case.class_name, environment.pending_exception.object.class.name);
    }
}

test "e2e: FileTest predicates mirror File's" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\path = File.join(dir, "f.txt")
        \\empty = File.join(dir, "e.txt")
        \\File.write(path, "abcd")
        \\File.write(empty, "")
        \\puts FileTest.exist?(path)
        \\puts FileTest.exist?(File.join(dir, "missing"))
        \\puts FileTest.file?(path)
        \\puts FileTest.directory?(dir)
        \\puts FileTest.directory?(path)
        \\puts FileTest.size(path)
        \\puts FileTest.size?(path)
        \\p FileTest.size?(empty)
        \\puts FileTest.zero?(empty)
        \\puts FileTest.readable?(path)
        \\puts FileTest.symlink?(path)
        \\puts FileTest.class == Module
        \\
    );
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\nfalse\ntrue\ntrue\nfalse\n4\n4\nnil\ntrue\ntrue\nfalse\ntrue\n",
        try evalPrinted(gpa, arena, source, &buf),
    );
}

test "e2e: FileUtils mkdir_p, touch, cp, cp_r, mv, ln_s, rm, and rm_rf" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\require "fileutils"
        \\Dir.chdir(dir) do
        \\  p FileUtils.mkdir_p("a/b/c")
        \\  FileUtils.mkdir_p("a/b/c")
        \\  puts Dir.exist?("a/b/c")
        \\  p FileUtils.touch(["a/one.txt", "a/two.txt"])
        \\  File.write("a/one.txt", "1")
        \\  FileUtils.cp("a/one.txt", "a/b")
        \\  puts File.read("a/b/one.txt")
        \\  FileUtils.cp("a/one.txt", "copy.txt")
        \\  puts FileUtils.compare_file("a/one.txt", "copy.txt")
        \\  puts FileUtils.identical?("a/one.txt", "a/two.txt")
        \\  FileUtils.cp_r("a", "backup")
        \\  p Dir.glob("backup/**/*")
        \\  FileUtils.mv("copy.txt", "moved.txt")
        \\  puts File.exist?("copy.txt")
        \\  FileUtils.mv(["moved.txt", "a/two.txt"], "a/b/c")
        \\  p Dir.children("a/b/c").sort
        \\  FileUtils.ln_s("a/one.txt", "link.txt")
        \\  puts File.symlink?("link.txt")
        \\  FileUtils.ln_sf("backup/one.txt", "link.txt")
        \\  puts File.readlink("link.txt")
        \\  p FileUtils.rm("link.txt")
        \\  FileUtils.rm_f("never-existed")
        \\  FileUtils.rm_r("backup")
        \\  FileUtils.rm_rf(["a", "also-missing"])
        \\  p Dir.children(".")
        \\  FileUtils.mkdir("m", {mode: 0700})
        \\  bits = File.stat("m").mode & 0777
        \\  puts bits.to_s(8)
        \\  FileUtils.rmdir("m")
        \\  puts FileUtils.pwd == Dir.pwd
        \\end
        \\
    );
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\["a/b/c"]
        \\true
        \\["a/one.txt", "a/two.txt"]
        \\1
        \\true
        \\false
        \\["backup/b", "backup/b/c", "backup/b/one.txt", "backup/one.txt", "backup/two.txt"]
        \\false
        \\["moved.txt", "two.txt"]
        \\true
        \\backup/one.txt
        \\["link.txt"]
        \\[]
        \\700
        \\true
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: FileUtils errors - rm and rm_r of a missing path, cp of many to a file" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const cases = [_]struct { body: []const u8, class_name: []const u8 }{
        .{ .body = "FileUtils.rm(File.join(dir, \"missing\"))\n", .class_name = "Errno::ENOENT" },
        .{ .body = "FileUtils.rm_r(File.join(dir, \"missing\"))\n", .class_name = "Errno::ENOENT" },
        .{ .body = "f = File.join(dir, \"f\")\nFile.write(f, \"\")\nFileUtils.cp([f, f], f)\n", .class_name = "Errno::ENOTDIR" },
    };
    for (cases) |case| {
        var buf: [16]u8 = undefined;
        var environment = try evalExpectError(gpa, arena, try tmp.script(arena, case.body), &buf, error.RaisedException);
        defer environment.deinit();
        try std.testing.expectEqualStrings(case.class_name, environment.pending_exception.object.class.name);
    }
}

test "e2e: Pathname join, absolute?, relative?, and path decomposition" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require "pathname"
        \\pn = Pathname.new("/usr/local")
        \\puts pn.join("lib", "ruby.rb")
        \\puts pn + "bin"
        \\puts pn / "../share"
        \\puts pn + "/etc"
        \\p Pathname("a") + ".."
        \\puts pn.absolute?
        \\puts pn.relative?
        \\puts Pathname("a/b").relative?
        \\puts Pathname("/").root?
        \\puts pn.root?
        \\p Pathname("x/y.tar.gz").basename
        \\puts Pathname("x/y.tar.gz").basename(".gz")
        \\puts Pathname("x/y.tar.gz").dirname
        \\puts Pathname("x/y.tar.gz").extname
        \\puts Pathname("x/y.rb").sub_ext(".py")
        \\puts Pathname("a/b").parent
        \\puts Pathname("a").parent
        \\p Pathname("/a/b").split
        \\puts Pathname("a/./b/../c//d").cleanpath
        \\Pathname("/usr/bin/ruby").each_filename { |part| print part, " " }
        \\print "\n"
        \\puts Pathname("a") == Pathname("a")
        \\puts Pathname("a") != Pathname("b")
        \\puts Pathname("a") == "a"
        \\puts Pathname.new(Pathname("a/b")).to_s
        \\puts Pathname("a").inspect
        \\puts Pathname("a").is_a?(Pathname)
        \\puts Pathname.new("rel").expand_path("/base")
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\/usr/local/lib/ruby.rb
        \\/usr/local/bin
        \\/usr/share
        \\/etc
        \\#<Pathname:.>
        \\true
        \\false
        \\true
        \\true
        \\false
        \\#<Pathname:y.tar.gz>
        \\y.tar
        \\x
        \\.gz
        \\x/y.py
        \\a
        \\.
        \\[#<Pathname:/a>, #<Pathname:b>]
        \\a/c/d
        \\usr bin ruby 
        \\true
        \\true
        \\false
        \\a/b
        \\#<Pathname:a>
        \\true
        \\/base/rel
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Pathname filesystem methods - write, read, children, glob, mkpath, rmtree" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\root = Pathname.new(dir)
        \\tree = root + "tree"
        \\sub = tree / "sub"
        \\sub.mkpath
        \\notes = tree + "notes.txt"
        \\puts notes.write("one\ntwo\n")
        \\puts notes.exist?
        \\puts notes.file?
        \\puts tree.directory?
        \\puts notes.size
        \\print notes.read
        \\notes.each_line { |l| print "> ", l }
        \\puts notes.readlines.size
        \\p tree.children.map { |c| c.basename.to_s }.sort
        \\p tree.children(false).map { |c| c.to_s }.sort
        \\p tree.entries.size
        \\p tree.glob("*.txt").map { |c| c.basename.to_s }
        \\p Pathname.glob(tree + "*").size
        \\puts sub.empty?
        \\puts File.exist?(notes)
        \\notes.open("a") { |f| f.write("three\n") }
        \\puts notes.readlines.size
        \\notes.rename(tree + "renamed.txt")
        \\puts notes.exist?
        \\renamed = tree + "renamed.txt"
        \\puts renamed.stat.size
        \\tree.rmtree
        \\puts tree.exist?
        \\
    );
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\8
        \\true
        \\true
        \\true
        \\8
        \\one
        \\two
        \\> one
        \\> two
        \\2
        \\["notes.txt", "sub"]
        \\["notes.txt", "sub"]
        \\4
        \\["notes.txt"]
        \\2
        \\true
        \\true
        \\3
        \\false
        \\14
        \\false
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Tempfile.new writes, rewinds, reads, closes, and unlinks" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\require "tempfile"
        \\t = Tempfile.new(["report", ".csv"], dir)
        \\path = t.path
        \\puts File.basename(path).start_with?("report")
        \\puts File.extname(path)
        \\puts File.dirname(path) == dir
        \\bits = File.stat(path).mode & 0777
        \\puts bits.to_s(8)
        \\t.puts "a,b"
        \\t << "1,2\n"
        \\puts t.size
        \\t.rewind
        \\print t.gets
        \\print t.read
        \\t.close
        \\puts t.closed?
        \\puts File.read(path).size
        \\t.open
        \\print t.readline
        \\t.close!
        \\puts File.exist?(path)
        \\p t.path
        \\
    );
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\n.csv\ntrue\n600\n8\na,b\n1,2\ntrue\n8\na,b\nfalse\nnil\n",
        try evalPrinted(gpa, arena, source, &buf),
    );
}

test "e2e: Tempfile.open closes and Tempfile.create deletes after the block" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\opened = Tempfile.open("o", dir) do |t|
        \\  t.write("kept")
        \\  t
        \\end
        \\puts opened.closed?
        \\puts File.read(opened.path)
        \\opened.unlink
        \\created = Tempfile.create("c", dir) do |f|
        \\  f.write("gone")
        \\  puts f.class == File
        \\  f.path
        \\end
        \\puts File.exist?(created)
        \\t = Tempfile.new
        \\puts File.dirname(t.path) == Dir.tmpdir
        \\t.close(true)
        \\p Dir.children(dir)
        \\
    );
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\nkept\ntrue\nfalse\ntrue\n[]\n",
        try evalPrinted(gpa, arena, source, &buf),
    );
}

test "e2e: require accepts the builtin file libraries and raises LoadError otherwise" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\ntrue\ntrue\ntrue\n",
        try evalPrinted(gpa, arena, "puts require(\"fileutils\")\nputs require(\"pathname\")\nputs require(\"tempfile\")\nputs require(\"tmpdir\")\n", &buf),
    );
    var environment = try evalExpectError(gpa, arena, "require \"nokogiri\"\n", &buf, error.RaisedException);
    defer environment.deinit();
    const exc = environment.pending_exception.object;
    try std.testing.expectEqualStrings("LoadError", exc.class.name);
    try std.testing.expectEqualStrings("cannot load such file -- nokogiri", exc.ivars.get("@message").?.string);
}

//------------------------------------------------------------------------------
// Loading code: require, load, $LOAD_PATH, $LOADED_FEATURES, DATA
//
// Each test writes the files it loads into a fresh temp dir from the script
// itself (`File.write`), then puts that dir on `$LOAD_PATH`.
//------------------------------------------------------------------------------

test "acceptance: require \"json\" finds and loads the JSON module from the load path" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\File.write(File.join(dir, "json.fola"), "module JSON\n  def self.generate(n)\n    \"[\" + n.to_s + \"]\"\n  end\nend\nputs \"loaded\"\n")
        \\$LOAD_PATH.unshift(dir)
        \\puts require("json")
        \\puts JSON.generate(1)
        \\puts require("json")
        \\puts $LOADED_FEATURES.length
        \\puts $LOADED_FEATURES[0] == File.realpath(File.join(dir, "json.fola"))
        \\
    );
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("loaded\ntrue\n[1]\nfalse\n1\ntrue\n", try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: require resolves .fola then .rb, explicit extensions, subdirectories, and ./ paths" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\Dir.mkdir(File.join(dir, "lib"))
        \\Dir.mkdir(File.join(dir, "lib/util"))
        \\File.write(File.join(dir, "lib/both.fola"), "puts \"both.fola\"\n")
        \\File.write(File.join(dir, "lib/both.rb"), "puts \"both.rb\"\n")
        \\File.write(File.join(dir, "lib/plain.rb"), "puts \"plain.rb\"\n")
        \\File.write(File.join(dir, "lib/util/deep.fola"), "puts \"deep\"\n")
        \\File.write(File.join(dir, "local.fola"), "puts \"local\"\n")
        \\$: << File.join(dir, "lib")
        \\require "both"
        \\require "both.rb"
        \\require "plain"
        \\puts require("plain.rb")
        \\require "util/deep"
        \\Dir.chdir(dir) do
        \\  require "./local"
        \\  puts require("./local.fola")
        \\end
        \\puts $LOADED_FEATURES.length
        \\
    );
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "both.fola\nboth.rb\nplain.rb\nfalse\ndeep\nlocal\nfalse\n5\n",
        try evalPrinted(gpa, arena, source, &buf),
    );
}

test "e2e: a required file shares its methods and classes but not its locals" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\File.write(File.join(dir, "shapes.fola"), "require \"sizes\"\nclass Square\n  def initialize(n)\n    @n = n\n  end\n  def area\n    square(@n)\n  end\nend\ndef square(n)\n  times(n, n)\nend\nsecret = 1\nputs Square.new(2).area\n")
        \\File.write(File.join(dir, "sizes.fola"), "class Limit\n  def self.value\n    10\n  end\nend\ndef times(a, b)\n  a * b\nend\n")
        \\$LOAD_PATH << dir
        \\secret = "main"
        \\require "shapes"
        \\puts Square.new(3).area
        \\puts Limit.value
        \\puts secret
        \\puts $LOADED_FEATURES.length
        \\
    );
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("4\n9\n10\nmain\n2\n", try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: load runs a file every time, searching $LOAD_PATH then the current directory" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\Dir.mkdir(File.join(dir, "lib"))
        \\File.write(File.join(dir, "lib/tick.rb"), "puts \"tick\"\n")
        \\File.write(File.join(dir, "here.fola"), "puts \"here\"\n")
        \\$LOAD_PATH << File.join(dir, "lib")
        \\puts load("tick.rb")
        \\load "tick.rb"
        \\load File.join(dir, "here.fola")
        \\Dir.chdir(dir) { load "here.fola" }
        \\puts $LOADED_FEATURES.length
        \\
    );
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("tick\ntrue\ntick\nhere\nhere\n0\n", try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: a user-defined load method takes precedence over Kernel#load" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\class Config
        \\  def load(name)
        \\    "config " + name
        \\  end
        \\  def run
        \\    load("app")
        \\  end
        \\end
        \\puts Config.new.run
        \\def load(x)
        \\  "top " + x
        \\end
        \\puts load("y")
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("config app\ntop y\n", try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: require and load raise LoadError for a missing file" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var buf: [64]u8 = undefined;
    const cases = [_]struct { source: []const u8, message: []const u8 }{
        .{ .source = "require \"no/such/lib\"\n", .message = "cannot load such file -- no/such/lib" },
        .{ .source = "require \"./nope\"\n", .message = "cannot load such file -- ./nope" },
        .{ .source = "load \"nope.rb\"\n", .message = "cannot load such file -- nope.rb" },
    };
    for (cases) |case| {
        var environment = try evalExpectError(gpa, arena, case.source, &buf, error.RaisedException);
        defer environment.deinit();
        const exc = environment.pending_exception.object;
        try std.testing.expectEqualStrings("LoadError", exc.class.name);
        try std.testing.expectEqualStrings(case.message, exc.ivars.get("@message").?.string);
    }
}

test "e2e: requiring a file with a syntax error raises SyntaxError and leaves it unrecorded" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    var buf: [64]u8 = undefined;

    const broken = try tmp.script(arena,
        \\File.write(File.join(dir, "broken.fola"), "puts 1\ndef (\n")
        \\$LOAD_PATH << dir
        \\require "broken"
        \\
    );
    var environment = try evalExpectError(gpa, arena, broken, &buf, error.RaisedException);
    defer environment.deinit();
    const exc = environment.pending_exception.object;
    try std.testing.expectEqualStrings("SyntaxError", exc.class.name);
    const message = exc.ivars.get("@message").?.string;
    try std.testing.expect(std.mem.indexOf(u8, message, "broken.fola:2: ") != null);
    // Not recorded, so a later `require` tries the file again.
    try std.testing.expectEqual(@as(usize, 0), environment.loaded_features.?.items.len);
}

test "e2e: $LOAD_PATH starts from the embedder's lib paths and $: / $-I alias it" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\p $LOAD_PATH
        \\$: << "c"
        \\$-I.unshift("z")
        \\p $LOAD_PATH
        \\p $LOADED_FEATURES == $"
        \\p $0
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

    var environment = env.Environment.init(arena, null);
    defer environment.deinit();
    environment.lib_paths = &.{ "a", "b" };
    environment.script_path = "main.fola";
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    _ = try eval.eval(fola_ast, &environment, arena, &w);
    try std.testing.expectEqualStrings(
        "[\"a\", \"b\"]\n[\"z\", \"a\", \"b\", \"c\"]\ntrue\n\"main.fola\"\n",
        w.buffered(),
    );
}

test "e2e: require records builtin libraries in $LOADED_FEATURES once" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\nfalse\nfalse\n[\"time.rb\"]\n",
        try evalPrinted(gpa, arena, "puts require(\"time\")\nputs require(\"time\")\nputs require(\"time.rb\")\np $LOADED_FEATURES\n", &buf),
    );
}

/// Run the script file at `path` the way `fola run` does: with `$0` set and
/// `DATA` reading whatever follows its `__END__` line.
fn evalScriptFile(gpa: std.mem.Allocator, arena: std.mem.Allocator, path: []const u8, buf: []u8) ![]const u8 {
    const source = try file.readFile(file.defaultIo(), arena, path);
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
    loader.install(&environment);
    environment.script_path = path;
    environment.data_offset = loader.dataOffsetOf(source, root);
    var w: std.Io.Writer = .fixed(buf);
    _ = try eval.eval(fola_ast, &environment, arena, &w);
    return w.buffered();
}

test "acceptance: DATA reads the main script's text after __END__" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const io = file.defaultIo();
    var buf: [128]u8 = undefined;

    const with_data = try file.join(arena, &.{ tmp_path, "data.fola" });
    _ = try file.writeFile(io, with_data,
        \\print DATA.gets
        \\DATA.each_line { |line| print line.upcase }
        \\puts DATA.eof?
        \\puts DATA.rewind
        \\print DATA.gets
        \\__END__
        \\first
        \\second
        \\third
        \\
    , false);
    try std.testing.expectEqualStrings(
        "first\nSECOND\nTHIRD\ntrue\n0\nprint DATA.gets\n",
        try evalScriptFile(gpa, arena, with_data, &buf),
    );

    // A required file's own `__END__` doesn't define `DATA`.
    const main_path = try file.join(arena, &.{ tmp_path, "main.fola" });
    const lib_path = try file.join(arena, &.{ tmp_path, "lib.fola" });
    _ = try file.writeFile(io, lib_path, "puts \"lib\"\n__END__\nignored\n", false);
    _ = try file.writeFile(io, main_path, try std.fmt.allocPrint(arena, "require \"{s}\"\nputs DATA\n", .{try file.realPath(io, arena, lib_path)}), false);
    const no_data = evalScriptFile(gpa, arena, main_path, &buf);
    try std.testing.expectError(error.RaisedException, no_data);
}

//------------------------------------------------------------------------------
// Network I/O: TCPSocket, TCPServer, UDPSocket, Socket
//
// Every test talks to itself over the loopback interface. The evaluator is
// single-threaded, so a script connects before it accepts (the kernel
// completes the handshake from the listen backlog) and writes before the
// other side reads.
//------------------------------------------------------------------------------

test "acceptance: a TCP client connects to a TCP server on localhost and exchanges data" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require "socket"
        \\server = TCPServer.new("localhost", 0)
        \\client = TCPSocket.new("localhost", server.addr[1])
        \\conn = server.accept
        \\client.puts "hello server"
        \\print conn.gets
        \\conn.puts "hello client"
        \\print client.gets
        \\client.close
        \\conn.close
        \\server.close
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("hello server\nhello client\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: TCPSocket reads, writes, addresses, and half-close" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    var buf: [512]u8 = undefined;
    // The client half-closes before the server reads, so `readlines` and a
    // bare `read` see the end of the stream instead of blocking.
    const source =
        \\server = TCPServer.new("127.0.0.1", 0)
        \\port = server.addr[1]
        \\p server.addr[0]
        \\client = TCPSocket.new("127.0.0.1", port.to_s)
        \\conn = server.accept
        \\puts conn.class == TCPSocket
        \\puts client.peeraddr[1] == port
        \\puts conn.peeraddr[1] == client.addr[1]
        \\p conn.peeraddr[2]
        \\puts client.write("ab")
        \\client << "cd" << "\n"
        \\client.print "e", "f\n"
        \\client.send("line1\nline2\ntail", 0)
        \\client.close_write
        \\puts conn.read(3).inspect
        \\puts conn.readpartial(3).inspect
        \\puts conn.gets.inspect
        \\puts conn.readlines.join("|").inspect
        \\p conn.read
        \\p conn.read(1)
        \\p conn.recv(5)
        \\puts conn.eof?
        \\conn.puts ["x", "y"]
        \\conn.shutdown
        \\lines = []
        \\client.each_line { |l| lines << l }
        \\puts lines.join("|").inspect
        \\client.close
        \\conn.close
        \\server.close
        \\puts client.closed?
        \\p client.inspect
        \\
    ;
    try std.testing.expectEqualStrings(
        \\"AF_INET"
        \\true
        \\true
        \\true
        \\"127.0.0.1"
        \\2
        \\"abc"
        \\"d\ne"
        \\"f\n"
        \\"line1\n|line2\n|tail"
        \\""
        \\nil
        \\""
        \\true
        \\"x\n|y\n"
        \\true
        \\"#<TCPSocket:(closed)>"
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: open and Socket.tcp blocks close the socket afterward" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\server = TCPServer.open(0)
        \\port = server.addr[1]
        \\kept = TCPSocket.open("127.0.0.1", port) do |s|
        \\  s.write("one")
        \\  s
        \\end
        \\puts kept.closed?
        \\conn = server.accept
        \\puts conn.read
        \\conn.close
        \\reply = Socket.tcp("127.0.0.1", port) do |s|
        \\  s.puts "two"
        \\  s.class == Socket
        \\end
        \\puts reply
        \\conn = server.accept
        \\print conn.gets
        \\conn.close
        \\closed_server = TCPServer.open("127.0.0.1", 0) { |srv| srv }
        \\puts closed_server.closed?
        \\server.close
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("true\none\ntrue\ntwo\ntrue\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: UDPSocket bind, send, recv, recvfrom, and connect" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\server = UDPSocket.new
        \\puts server.bind("127.0.0.1", 0)
        \\port = server.addr[1]
        \\client = UDPSocket.new(Socket::AF_INET)
        \\puts client.send("ping", 0, "127.0.0.1", port)
        \\got = server.recvfrom(16)
        \\puts got[0]
        \\sender = got[1]
        \\p sender[0]
        \\p sender[2]
        \\puts sender[1] == client.addr[1]
        \\server.connect("127.0.0.1", sender[1])
        \\puts server.peeraddr[1] == client.addr[1]
        \\server.send("pong!", 0)
        \\puts client.recv(4)
        \\client.close
        \\server.close
        \\puts client.closed?
        \\
    ;
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "0\n4\nping\n\"AF_INET\"\n\"127.0.0.1\"\ntrue\ntrue\npong\ntrue\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: require \"socket\", the class hierarchy, and Socket constants" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts require("socket")
        \\puts TCPServer.superclass == TCPSocket
        \\puts TCPSocket.superclass == IPSocket
        \\puts UDPSocket.superclass == IPSocket
        \\puts IPSocket.superclass == BasicSocket
        \\puts Socket.superclass == BasicSocket
        \\puts BasicSocket.superclass == IO
        \\puts Socket::AF_INET
        \\puts Socket::AF_INET6
        \\puts Socket::SOCK_STREAM
        \\puts Socket::SOCK_DGRAM
        \\puts Socket.gethostname.size > 0
        \\puts Socket.getaddress("localhost")
        \\
    ;
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "true\ntrue\ntrue\ntrue\ntrue\ntrue\ntrue\n2\n10\n1\n2\ntrue\n127.0.0.1\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

test "e2e: socket failures raise Errno::ECONNREFUSED, SocketError, and IOError" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const Case = struct { body: []const u8, class_name: []const u8, message_prefix: []const u8 };
    const cases = [_]Case{
        // A port that was just released has nothing listening on it.
        .{ .body = "s = TCPServer.new(\"127.0.0.1\", 0)\nport = s.addr[1]\ns.close\nTCPSocket.new(\"127.0.0.1\", port)\n", .class_name = "Errno::ECONNREFUSED", .message_prefix = "Connection refused - connect(2) for \"127.0.0.1\" port " },
        .{ .body = "TCPSocket.new(\"not a host!\", 80)\n", .class_name = "SocketError", .message_prefix = "getaddrinfo: " },
        .{ .body = "s = TCPServer.new(\"127.0.0.1\", 0)\ns.close\ns.accept\n", .class_name = "IOError", .message_prefix = "closed stream" },
        .{ .body = "s = TCPServer.new(\"127.0.0.1\", 0)\nc = TCPSocket.new(\"127.0.0.1\", s.addr[1])\nc.close\nc.write(\"x\")\n", .class_name = "IOError", .message_prefix = "closed stream" },
        .{ .body = "s = TCPServer.new(\"127.0.0.1\", 0)\nc = TCPSocket.new(\"127.0.0.1\", s.addr[1])\nc.close_write\ns.accept.readpartial(1)\n", .class_name = "EOFError", .message_prefix = "end of file reached" },
        .{ .body = "UDPSocket.new.send(\"x\", 0)\n", .class_name = "Errno::EDESTADDRREQ", .message_prefix = "Destination address required" },
    };
    for (cases) |case| {
        var buf: [16]u8 = undefined;
        var environment = try evalExpectError(gpa, arena, case.body, &buf, error.RaisedException);
        defer environment.deinit();
        const exc = environment.pending_exception.object;
        try std.testing.expectEqualStrings(case.class_name, exc.class.name);
        try std.testing.expect(std.mem.startsWith(u8, exc.ivars.get("@message").?.string, case.message_prefix));
    }
}

//------------------------------------------------------------------------------
// Network I/O: URI and Net::HTTP
//
// The Net::HTTP tests talk to `MockHttpServer`, a loopback server on a
// background thread (the evaluator is single-threaded, so a script can't
// serve its own requests). Each script starts with `port = <n>` so it can
// reach the server.
//------------------------------------------------------------------------------

test "acceptance: URI.parse splits a URI and puts uri.host prints the host" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\uri = URI.parse("https://example.com/path?q=1")
        \\puts uri.host
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("example.com\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: URI components, to_s, inspect, setters, and classes" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts require("uri")
        \\uri = URI.parse("https://example.com/path?q=1")
        \\p uri
        \\puts uri
        \\puts uri.scheme, uri.port, uri.path, uri.query, uri.request_uri
        \\p uri.fragment
        \\p uri.userinfo
        \\puts uri.class == URI::HTTPS
        \\puts uri.is_a?(URI::HTTP)
        \\puts uri.is_a?(URI::Generic)
        \\u = URI("HTTP://user:pw@Example.com:8080/a/b?x=1#top")
        \\puts u.scheme, u.user, u.password, u.host, u.port, u.fragment
        \\u.path = "/c"
        \\u.port = 80
        \\u.fragment = nil
        \\puts u.to_s
        \\puts URI(u) == u
        \\v6 = URI("http://[::1]:3000/")
        \\puts v6.host, v6.hostname
        \\puts URI("http://example.com").request_uri
        \\puts URI("http://example.com").path.empty?
        \\mail = URI("mailto:someone@example.com")
        \\puts mail.class == URI::Generic
        \\puts mail.opaque
        \\p mail.path
        \\p mail.port
        \\puts URI("/relative?x").relative?
        \\puts URI("http://a.com").absolute?
        \\puts URI::HTTPS.build({host: "h.com", path: "/p", query: "a=1"})
        \\puts URI::HTTP.build({host: "h.com", port: 8080}).port
        \\puts URI::HTTPS.default_port
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\true
        \\#<URI::HTTPS https://example.com/path?q=1>
        \\https://example.com/path?q=1
        \\https
        \\443
        \\/path
        \\q=1
        \\/path?q=1
        \\nil
        \\nil
        \\true
        \\true
        \\true
        \\http
        \\user
        \\pw
        \\Example.com
        \\8080
        \\top
        \\http://user:pw@Example.com/c?x=1
        \\true
        \\[::1]
        \\::1
        \\/
        \\true
        \\true
        \\someone@example.com
        \\nil
        \\nil
        \\true
        \\true
        \\https://h.com/p?a=1
        \\8080
        \\443
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: URI escaping, form encoding, join, merge, and equality" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts URI.encode_www_form_component("a b&c=d/é")
        \\puts URI.decode_www_form_component("a+b%26c")
        \\puts URI.encode_uri_component("a b")
        \\puts URI.decode_uri_component("a+b%20c")
        \\puts URI.encode("http://x.com/a b?q=\"1\"")
        \\puts URI.escape("a b")
        \\puts URI.decode("a%20b%zz")
        \\puts URI.unescape("%41")
        \\puts URI.encode_www_form({q: "ruby zig", page: 2, tag: ["a", "b"], flag: nil})
        \\puts URI.encode_www_form([["x", "1"], ["y", "2"]])
        \\p URI.decode_www_form("q=ruby+zig&page=2&empty")
        \\puts URI.join("http://a/b/c/d;p?q", "../g")
        \\puts URI.join("http://a/b/", "c/", "d")
        \\base = URI("https://example.com/docs/index.html")
        \\puts base + "guide.html"
        \\puts base.merge("/about?x=1")
        \\puts base + "//cdn.example.com/lib.js"
        \\puts URI("HTTP://EXAMPLE.com") == URI("http://example.com/")
        \\puts URI("http://a.com/x") != URI("http://a.com/y")
        \\puts URI("HTTP://EXAMPLE.com").normalize
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\a+b%26c%3Dd%2F%C3%A9
        \\a b&c
        \\a%20b
        \\a+b c
        \\http://x.com/a%20b?q=%221%22
        \\a%20b
        \\a b%zz
        \\A
        \\q=ruby+zig&page=2&tag=a&tag=b&flag
        \\x=1&y=2
        \\[["q", "ruby zig"], ["page", "2"], ["empty", ""]]
        \\http://a/b/g
        \\http://a/b/c/d
        \\https://example.com/docs/guide.html
        \\https://example.com/about?x=1
        \\https://cdn.example.com/lib.js
        \\true
        \\true
        \\http://example.com/
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: URI failures raise URI::InvalidURIError, URI::BadURIError, and ArgumentError" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const Case = struct { body: []const u8, class_name: []const u8, message: []const u8 };
    const cases = [_]Case{
        .{ .body = "URI.parse(\"http://exa mple.com\")\n", .class_name = "URI::InvalidURIError", .message = "bad URI (is not URI?): \"http://exa mple.com\"" },
        .{ .body = "URI(\"http://a.com:port/\")\n", .class_name = "URI::InvalidURIError", .message = "bad URI (is not URI?): \"http://a.com:port/\"" },
        .{ .body = "URI.join(\"/relative\", \"x\")\n", .class_name = "URI::BadURIError", .message = "both URI are relative" },
        .{ .body = "URI.decode_www_form_component(\"100%\")\n", .class_name = "ArgumentError", .message = "invalid %-encoding (100%)" },
    };
    for (cases) |case| {
        var buf: [16]u8 = undefined;
        var environment = try evalExpectError(gpa, arena, case.body, &buf, error.RaisedException);
        defer environment.deinit();
        const exc = environment.pending_exception.object;
        try std.testing.expectEqualStrings(case.class_name, exc.class.name);
        try std.testing.expectEqualStrings(case.message, exc.ivars.get("@message").?.string);
    }
    // The error classes sit under URI::Error.
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("true\ntrue\n", try evalPrinted(gpa, arena, "puts URI::InvalidURIError.superclass == URI::Error\nputs URI::BadURIError.superclass == URI::Error\n", &buf));
}

test "e2e: keyword arguments reach a method as a trailing Hash" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\def f(a, opts)
        \\  p opts
        \\end
        \\f(1, use_ssl: true, "x" => 2)
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("{:use_ssl=>true, \"x\"=>2}\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

/// A loopback HTTP/1.1 server on a background thread, answering one
/// request per connection by path until it gets `/__quit`:
///
/// - `/hello`: 200 with a body, a `Content-Type`, and two `Set-Cookie`s
/// - `/echo...`: 200 whose body is the request line, the request headers
///   the tests care about, and the request body
/// - `/chunked`, `/gzip`: 200 with a chunked or gzip-encoded body
/// - `/redirect`: 302 to `/hello`
/// - `/error`: 500; anything else: 404
const MockHttpServer = struct {
    listener: std.Io.net.Socket,
    thread: std.Thread,

    /// The body of the last request to `/v1/traces`.
    var otlp_body: [8192]u8 = undefined;
    var otlp_body_len: std.atomic.Value(usize) = .init(0);

    fn start() !*MockHttpServer {
        const server = try std.testing.allocator.create(MockHttpServer);
        errdefer std.testing.allocator.destroy(server);
        server.listener = try socket.listen(std.testing.io, socket.literalAddress("127.0.0.1", 0, null).?, 16);
        server.thread = try std.Thread.spawn(.{}, run, .{server.listener.handle});
        return server;
    }

    fn port(server: *const MockHttpServer) u16 {
        return server.listener.address.getPort();
    }

    fn stop(server: *MockHttpServer) void {
        const io = std.testing.io;
        if (socket.connect(io, socket.literalAddress("127.0.0.1", server.port(), null).?)) |conn| {
            socket.writeAll(io, conn.handle, "GET /__quit HTTP/1.1\r\n\r\n") catch {};
            var sink: [256]u8 = undefined;
            while ((socket.read(io, conn.handle, &sink) catch 0) > 0) {}
            socket.close(io, conn.handle);
        } else |_| {}
        server.thread.join();
        socket.close(io, server.listener.handle);
        std.testing.allocator.destroy(server);
    }

    fn run(listener: socket.Handle) void {
        const io = std.testing.io;
        while (true) {
            const conn = socket.accept(io, listener) catch return;
            defer socket.close(io, conn.handle);
            var buf: [8192]u8 = undefined;
            const request = readRequest(io, conn.handle, &buf) orelse continue;
            var reply_buf: [4096]u8 = undefined;
            var reply: std.Io.Writer = .fixed(&reply_buf);
            respond(&reply, request) catch continue;
            socket.writeAll(io, conn.handle, reply.buffered()) catch {};
            if (std.mem.eql(u8, request.target, "/__quit")) return;
        }
    }

    const Request = struct { method: []const u8, target: []const u8, head: []const u8, body: []const u8 };

    /// Read one request: its headers and a `Content-Length` body.
    fn readRequest(io: std.Io, handle: socket.Handle, buf: []u8) ?Request {
        var len: usize = 0;
        while (len < buf.len) {
            const n = socket.read(io, handle, buf[len..]) catch return null;
            if (n == 0) return null;
            len += n;
            const got = buf[0..len];
            const head_end = (std.mem.indexOf(u8, got, "\r\n\r\n") orelse continue) + 4;
            const head = got[0..head_end];
            const length = if (header(head, "content-length")) |v| std.fmt.parseInt(usize, v, 10) catch 0 else 0;
            if (got.len < head_end + length) continue;
            var parts = std.mem.splitScalar(u8, head[0..std.mem.indexOf(u8, head, "\r\n").?], ' ');
            return .{ .method = parts.next().?, .target = parts.next() orelse "/", .head = head, .body = got[head_end .. head_end + length] };
        }
        return null;
    }

    fn header(head: []const u8, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
        }
        return null;
    }

    fn respond(w: *std.Io.Writer, request: Request) !void {
        const target = request.target;
        if (std.mem.eql(u8, target, "/hello")) {
            try w.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nX-Custom: yes\r\nSet-Cookie: a=1\r\nSet-Cookie: b=2\r\nContent-Length: 13\r\n\r\nHello, world!");
        } else if (std.mem.startsWith(u8, target, "/echo")) {
            var body_buf: [2048]u8 = undefined;
            var body: std.Io.Writer = .fixed(&body_buf);
            try body.print("{s} {s}\n", .{ request.method, target });
            for ([_][]const u8{ "host", "user-agent", "accept", "content-type", "x-token", "authorization" }) |name| {
                if (header(request.head, name)) |v| try body.print("{s}: {s}\n", .{ name, v });
            }
            try body.print("body: {s}", .{request.body});
            try w.print("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.buffered().len, body.buffered() });
        } else if (std.mem.eql(u8, target, "/chunked")) {
            try w.writeAll("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n6\r\nHello,\r\n8\r\n chunks!\r\n0\r\n\r\n");
        } else if (std.mem.eql(u8, target, "/gzip")) {
            const gz = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xf3\x48\xcd\xc9\xc9\xd7\x51\x48\xaf\xca\x2c\x50\x04\x00\x3e\x3d\x0f\x10\x0c\x00\x00\x00";
            try w.print("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n{s}", .{ gz.len, gz });
        } else if (std.mem.eql(u8, target, "/redirect")) {
            try w.writeAll("HTTP/1.1 302 Found\r\nLocation: /hello\r\nContent-Length: 0\r\n\r\n");
        } else if (std.mem.eql(u8, target, "/error")) {
            try w.writeAll("HTTP/1.1 500 Internal Server Error\r\nContent-Length: 4\r\n\r\nboom");
        } else if (std.mem.eql(u8, target, "/v1/traces")) {
            // An OTLP/HTTP collector: keep the export for the test to read.
            const n = @min(request.body.len, otlp_body.len);
            @memcpy(otlp_body[0..n], request.body[0..n]);
            otlp_body_len.store(n, .release);
            try w.writeAll("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}");
        } else if (std.mem.eql(u8, target, "/v1/fail/v1/traces")) {
            try w.writeAll("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n");
        } else if (std.mem.eql(u8, target, "/__quit")) {
            try w.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
        } else {
            try w.writeAll("HTTP/1.1 404 Not Found\r\nContent-Length: 4\r\n\r\nnope");
        }
    }
};

/// `source` with a leading `port = <n>` line for `server`.
fn withPort(arena: std.mem.Allocator, server: *const MockHttpServer, source: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "port = {d}\n{s}", .{ server.port(), source });
}

test "e2e: Net::HTTP class methods get, get_response, post, post_form, and put" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const server = try MockHttpServer.start();
    defer server.stop();
    const source = try withPort(arena, server,
        \\require "net/http"
        \\puts Net::HTTP.get(URI("http://127.0.0.1:" + port.to_s + "/hello"))
        \\puts Net::HTTP.get("127.0.0.1", "/hello", port)
        \\res = Net::HTTP.get_response(URI("http://127.0.0.1:" + port.to_s + "/hello"))
        \\p res
        \\puts res.code, res.message, res.http_version, res.body
        \\puts res.is_a?(Net::HTTPOK), res.is_a?(Net::HTTPSuccess), res.is_a?(Net::HTTPResponse)
        \\base = "http://127.0.0.1:" + port.to_s
        \\puts Net::HTTP.post(URI(base + "/echo"), "a=1", {"X-Token" => "t0k"}).body
        \\puts "--"
        \\puts Net::HTTP.post_form(URI(base + "/echo/form"), {q: "ruby zig", n: 1}).body
        \\puts "--"
        \\puts Net::HTTP.put(URI(base + "/echo/put"), "{}", {"Content-Type" => "application/json"}).body
        \\puts "--"
        \\Net::HTTP.get_response(URI(base + "/missing")) { |r| puts r.code }
        \\Net::HTTP.get_print(URI(base + "/hello"))
        \\puts ""
        \\
    );
    var buf: [2048]u8 = undefined;
    const printed = try evalPrinted(gpa, arena, source, &buf);
    const host = try std.fmt.allocPrint(arena, "127.0.0.1:{d}", .{server.port()});
    const expected = try std.mem.replaceOwned(u8, arena,
        \\Hello, world!
        \\Hello, world!
        \\#<Net::HTTPOK 200 OK readbody=true>
        \\200
        \\OK
        \\1.1
        \\Hello, world!
        \\true
        \\true
        \\true
        \\POST /echo
        \\host: HOST
        \\user-agent: Ruby
        \\accept: */*
        \\content-type: application/x-www-form-urlencoded
        \\x-token: t0k
        \\body: a=1
        \\--
        \\POST /echo/form
        \\host: HOST
        \\user-agent: Ruby
        \\accept: */*
        \\content-type: application/x-www-form-urlencoded
        \\body: q=ruby+zig&n=1
        \\--
        \\PUT /echo/put
        \\host: HOST
        \\user-agent: Ruby
        \\accept: */*
        \\content-type: application/json
        \\body: {}
        \\--
        \\404
        \\Hello, world!
        \\
    , "HOST", host);
    try std.testing.expectEqualStrings(expected, printed);
}

test "e2e: Net::HTTP sessions send get, head, post, put, patch, delete, and request objects" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const server = try MockHttpServer.start();
    defer server.stop();
    const source = try withPort(arena, server,
        \\http = Net::HTTP.new("127.0.0.1", port)
        \\puts http.address == "127.0.0.1", http.port == port, http.use_ssl?, http.started?
        \\result = http.start do |h|
        \\  puts h.started?
        \\  puts h.get("/echo/get?x=1", {"X-Token" => "abc"}).body.split("\n").first
        \\  r = h.head("/hello")
        \\  p r.body
        \\  puts r["content-length"]
        \\  puts h.post("/echo/post", "p=1").body.split("\n").last
        \\  puts h.put("/echo/put", "u=1").body.split("\n").first
        \\  puts h.patch("/echo/patch", "x").body.split("\n").first
        \\  puts h.delete("/echo/delete").body.split("\n").first
        \\  puts h.send_request("OPTIONS", "/echo/opts").body.split("\n").first
        \\  h.get("/hello") { |chunk| puts chunk.size }
        \\  :done
        \\end
        \\p result
        \\puts http.started?
        \\Net::HTTP.start("127.0.0.1", port) do |h|
        \\  req = Net::HTTP::Post.new("/echo/req", {"X-Token" => "hdr"})
        \\  p req
        \\  puts req.method, req.path, req.request_body_permitted?
        \\  req.basic_auth("user", "pass")
        \\  req.set_form_data({"a" => "1", "b" => "x y"})
        \\  req["X-Token"] = "replaced"
        \\  puts req["x-token"], req.content_type, req.body
        \\  puts h.request(req).body
        \\  get = Net::HTTP::Get.new(URI("http://127.0.0.1:" + port.to_s + "/echo/uri?q=1"))
        \\  puts get.path, get["host"] == "127.0.0.1:" + port.to_s
        \\  h.request(get) { |res| puts res.body.split("\n").first }
        \\  puts h.request(Net::HTTP::Put.new("/echo/body"), "given").body.split("\n").last
        \\end
        \\s = Net::HTTP.start("127.0.0.1", port, use_ssl: false, read_timeout: 5)
        \\p s
        \\puts s.read_timeout
        \\s.finish
        \\puts s.started?
        \\
    );
    var buf: [2048]u8 = undefined;
    const printed = try evalPrinted(gpa, arena, source, &buf);
    const expected = try std.mem.replaceOwned(u8, arena,
        \\true
        \\true
        \\false
        \\false
        \\true
        \\GET /echo/get?x=1
        \\nil
        \\13
        \\body: p=1
        \\PUT /echo/put
        \\PATCH /echo/patch
        \\DELETE /echo/delete
        \\OPTIONS /echo/opts
        \\13
        \\:done
        \\false
        \\#<Net::HTTP::Post POST>
        \\POST
        \\/echo/req
        \\true
        \\replaced
        \\application/x-www-form-urlencoded
        \\a=1&b=x+y
        \\POST /echo/req
        \\host: 127.0.0.1:PORT
        \\user-agent: Ruby
        \\accept: */*
        \\content-type: application/x-www-form-urlencoded
        \\x-token: replaced
        \\authorization: Basic dXNlcjpwYXNz
        \\body: a=1&b=x+y
        \\/echo/uri?q=1
        \\true
        \\GET /echo/uri?q=1
        \\body: given
        \\#<Net::HTTP 127.0.0.1:PORT open=true>
        \\5
        \\false
        \\
    , "PORT", try std.fmt.allocPrint(arena, "{d}", .{server.port()}));
    try std.testing.expectEqualStrings(expected, printed);
}

test "e2e: Net::HTTP responses: classes, headers, chunked and gzip bodies, redirects, and value" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const server = try MockHttpServer.start();
    defer server.stop();
    const source = try withPort(arena, server,
        \\http = Net::HTTP.new("127.0.0.1", port)
        \\res = http.get("/hello")
        \\puts res["Content-Type"], res.content_type, res.content_length
        \\puts res["set-cookie"]
        \\p res.get_fields("Set-Cookie")
        \\puts res.key?("x-custom"), res.key?("x-missing")
        \\p res["x-missing"]
        \\res.each_header { |k, v| puts k + "=" + v }
        \\p res.to_hash["x-custom"]
        \\p res.value
        \\puts res.header == res
        \\puts http.get("/chunked").body
        \\gz = http.get("/gzip")
        \\puts gz.body
        \\p gz["content-encoding"]
        \\redirect = http.get("/redirect")
        \\puts redirect.class == Net::HTTPFound, redirect.is_a?(Net::HTTPRedirection), redirect["location"]
        \\missing = http.get("/missing")
        \\p missing
        \\puts missing.is_a?(Net::HTTPClientError), missing.is_a?(Net::HTTPSuccess)
        \\failed = http.get("/error")
        \\if failed.is_a?(Net::HTTPSuccess)
        \\  puts "success"
        \\elsif failed.is_a?(Net::HTTPServerError)
        \\  puts "server error " + failed.code
        \\end
        \\puts Net::HTTPNotFound.superclass == Net::HTTPClientError
        \\puts Net::HTTPClientError.superclass == Net::HTTPResponse
        \\puts Net::HTTP::Get.superclass == Net::HTTPRequest
        \\
    );
    var buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\text/plain; charset=utf-8
        \\text/plain
        \\13
        \\a=1, b=2
        \\["a=1", "b=2"]
        \\true
        \\false
        \\nil
        \\content-type=text/plain; charset=utf-8
        \\x-custom=yes
        \\set-cookie=a=1, b=2
        \\content-length=13
        \\["yes"]
        \\nil
        \\true
        \\Hello, chunks!
        \\Hello, gzip!
        \\nil
        \\true
        \\true
        \\/hello
        \\#<Net::HTTPNotFound 404 Not Found readbody=true>
        \\true
        \\false
        \\server error 500
        \\true
        \\true
        \\true
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Net::HTTP failures raise Errno, SocketError, IOError, ArgumentError, and HTTP errors" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const server = try MockHttpServer.start();
    defer server.stop();
    // A port that was just released has nothing listening on it.
    const closed = try socket.listen(std.testing.io, socket.literalAddress("127.0.0.1", 0, null).?, 1);
    const closed_port = closed.address.getPort();
    socket.close(std.testing.io, closed.handle);

    const Case = struct { body: []const u8, class_name: []const u8, message: []const u8 };
    const cases = [_]Case{
        .{ .body = "Net::HTTP.get(\"127.0.0.1\", \"/\", closed_port)\n", .class_name = "Errno::ECONNREFUSED", .message = "Failed to open TCP connection to 127.0.0.1:PORT (Connection refused - connect(2) for \"127.0.0.1\" port PORT)" },
        .{ .body = "Net::HTTP.get(URI(\"http://not a host!/\"))\n", .class_name = "URI::InvalidURIError", .message = "bad URI (is not URI?): \"http://not a host!/\"" },
        .{ .body = "Net::HTTP.new(\"127.0.0.1\", port).finish\n", .class_name = "IOError", .message = "HTTP session not yet started" },
        .{ .body = "Net::HTTP.start(\"127.0.0.1\", port) { |h| h.start }\n", .class_name = "IOError", .message = "HTTP session already opened" },
        .{ .body = "Net::HTTP::Get.new(\"/\")[\"X-A\"] = \"a\\r\\nB: 1\"\n", .class_name = "ArgumentError", .message = "header field names and values cannot include CR/LF" },
        .{ .body = "Net::HTTP::Get.new(\"\")\n", .class_name = "ArgumentError", .message = "HTTP request path is empty" },
        .{ .body = "Net::HTTP.new(\"127.0.0.1\", port).get(\"/missing\").value\n", .class_name = "Net::HTTPClientException", .message = "404 \"Not Found\"" },
        .{ .body = "Net::HTTP.new(\"127.0.0.1\", port).get(\"/error\").value\n", .class_name = "Net::HTTPFatalError", .message = "500 \"Internal Server Error\"" },
        .{ .body = "Net::HTTP.get(URI(\"ftp://127.0.0.1/\"))\n", .class_name = "ArgumentError", .message = "not an HTTP URI" },
    };
    const port_text = try std.fmt.allocPrint(arena, "{d}", .{closed_port});
    for (cases) |case| {
        const source = try std.fmt.allocPrint(arena, "port = {d}\nclosed_port = {d}\n{s}", .{ server.port(), closed_port, case.body });
        var buf: [16]u8 = undefined;
        var environment = try evalExpectError(gpa, arena, source, &buf, error.RaisedException);
        defer environment.deinit();
        const exc = environment.pending_exception.object;
        try std.testing.expectEqualStrings(case.class_name, exc.class.name);
        try std.testing.expectEqualStrings(try std.mem.replaceOwned(u8, arena, case.message, "PORT", port_text), exc.ivars.get("@message").?.string);
    }
}

//------------------------------------------------------------------------------
// Time & Date: Time
//
// Tests that depend on the local zone run with `TZ` set to a POSIX rule
// (see `evalPrintedInZone`), so they don't depend on the machine's zone or
// its zoneinfo database.
//------------------------------------------------------------------------------

/// `evalPrinted`, with the local zone given by `tz` (a `TZ` value).
fn evalPrintedInZone(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: []const u8, buf: []u8, tz: []const u8) ![]const u8 {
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
    environment.time_zone = tz;
    var w: std.Io.Writer = .fixed(buf);
    _ = try eval.eval(fola_ast, &environment, arena, &w);
    return w.buffered();
}

test "acceptance: Time.now.year > 2025 is true" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\t = Time.now
        \\puts t.year > 2025
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("true\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Time.new, Time.at, Time.utc, and the accessors" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts require("time")
        \\t = Time.new(2026, 9, 30, 21, 9, 4.25, "+03:00")
        \\puts t.year, t.month, t.mon, t.day, t.mday, t.hour, t.min, t.sec
        \\puts t.usec, t.nsec, t.wday, t.yday
        \\p t.zone
        \\puts t.utc_offset, t.utc?, t.dst?, t.wednesday?, t.sunday?
        \\puts t.to_i, t.to_f
        \\puts t
        \\p t
        \\puts t.class == Time
        \\u = Time.at(0).utc
        \\p u
        \\puts u.zone, u.gmt?, u.gmt_offset
        \\p Time.at(1.5, in: "UTC")
        \\p Time.at(1, 250, :millisecond, in: "-02:00")
        \\puts Time.at(0, 7, :nsec, in: "Z").nsec
        \\puts Time.at(t).to_i == t.to_i
        \\p Time.utc(2000, "jan", 2, 3, 4, 5, 6)
        \\p Time.gm(2000)
        \\p Time.new(2000, 2, 30, 0, 0, 0, "Z")
        \\p Time.new(2000, 1, 1, 24, 0, 0, in: "+09:00")
        \\p Time.new("2026-09-30 12:00:00.5 -05:00")
        \\p Time.new(2026, 1, 1, 0, 0, 0, 3600)
        \\p t.to_a
        \\
    ;
    var buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\true
        \\2026
        \\9
        \\9
        \\30
        \\30
        \\21
        \\9
        \\4
        \\250000
        \\250000000
        \\3
        \\273
        \\nil
        \\10800
        \\false
        \\false
        \\true
        \\false
        \\1790791744
        \\1790791744.25
        \\2026-09-30 21:09:04 +0300
        \\2026-09-30 21:09:04.25 +0300
        \\true
        \\1970-01-01 00:00:00 UTC
        \\UTC
        \\true
        \\0
        \\1970-01-01 00:00:01.5 UTC
        \\1969-12-31 22:00:01.25 -0200
        \\7
        \\true
        \\2000-01-02 03:04:05.000006 UTC
        \\2000-01-01 00:00:00 UTC
        \\2000-03-01 00:00:00 UTC
        \\2000-01-02 00:00:00 +0900
        \\2026-09-30 12:00:00.5 -0500
        \\2026-01-01 00:00:00 +0100
        \\[4, 9, 21, 30, 9, 2026, 3, 273, false, nil]
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Time#strftime, iso8601, and the other formats" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\t = Time.new(2026, 1, 4, 7, 5, 9.123456789, "-05:00")
        \\puts t.strftime("%Y-%m-%d %H:%M:%S %z")
        \\puts t.strftime("%a %A %b %B %-d %e %j %I %l %p %P")
        \\puts t.strftime("%F %T %D %R %r %c")
        \\puts t.strftime("%L %N %3N %6N %s %u %w %U %W %G-W%V")
        \\puts t.strftime("%:z %::z [%Z] %^a %10B|%-10B| 100%%")
        \\puts t.iso8601, t.xmlschema(3)
        \\puts t.ctime, t.asctime
        \\puts t.httpdate
        \\puts t.rfc2822
        \\u = Time.utc(2026, 9, 30, 12)
        \\puts u.iso8601, u.rfc2822, u.strftime("%Z %z")
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\2026-01-04 07:05:09 -0500
        \\Sun Sunday Jan January 4  4 004 07  7 AM am
        \\2026-01-04 07:05:09 01/04/26 07:05 07:05:09 AM Sun Jan  4 07:05:09 2026
        \\123 123456789 123 123456 1767528309 7 0 01 00 2026-W01
        \\-05:00 -05:00:00 [] SUN    January|January| 100%
        \\2026-01-04T07:05:09-05:00
        \\2026-01-04T07:05:09.123-05:00
        \\Sun Jan  4 07:05:09 2026
        \\Sun Jan  4 07:05:09 2026
        \\Sun, 04 Jan 2026 12:05:09 GMT
        \\Sun, 04 Jan 2026 07:05:09 -0500
        \\2026-09-30T12:00:00Z
        \\Wed, 30 Sep 2026 12:00:00 -0000
        \\UTC +0000
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Time arithmetic, comparison, and rounding" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\t = Time.utc(2026, 12, 31, 23, 59, 59)
        \\p t + 1
        \\p t + 0.5
        \\p t.+(86400)
        \\p t - 59
        \\puts t - Time.utc(2026, 12, 31) == 86399.0
        \\p Time.new(2026, 1, 1, 0, 0, 0, "+09:00") + 60
        \\later = t + 10
        \\puts later > t, later < t, later >= t, t <= t, later != t
        \\puts t == Time.at(t.to_i), t.eql?(later), t == 5
        \\puts t <=> later, later <=> t, t <=> t
        \\p t <=> 5
        \\puts t.<(later)
        \\f = Time.at(10, 650, :millisecond, in: "UTC")
        \\p f.round, f.floor, f.ceil, f.round(1), f.floor(1)
        \\p Time.at(10, 250, :millisecond, in: "UTC").round
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\2027-01-01 00:00:00 UTC
        \\2026-12-31 23:59:59.5 UTC
        \\2027-01-01 23:59:59 UTC
        \\2026-12-31 23:59:00 UTC
        \\true
        \\2026-01-01 00:01:00 +0900
        \\true
        \\false
        \\true
        \\true
        \\true
        \\true
        \\false
        \\false
        \\-1
        \\1
        \\0
        \\nil
        \\true
        \\1970-01-01 00:00:11 UTC
        \\1970-01-01 00:00:10 UTC
        \\1970-01-01 00:00:11 UTC
        \\1970-01-01 00:00:10.7 UTC
        \\1970-01-01 00:00:10.6 UTC
        \\1970-01-01 00:00:10 UTC
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Time in the local zone, utc, localtime, and getlocal" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\summer = Time.local(2026, 7, 4, 12)
        \\p summer
        \\puts summer.zone, summer.dst?, summer.isdst, summer.utc_offset
        \\winter = Time.mktime(2026, 1, 15)
        \\p winter
        \\puts winter.zone, winter.dst?
        \\p Time.new(2026, 3, 8, 1, 59, 59) + 1
        \\p Time.at(0)
        \\p summer.getutc
        \\p summer.getlocal("+09:00")
        \\p summer.getgm.getlocal
        \\t = Time.at(0)
        \\t.utc
        \\p t
        \\puts t.utc?
        \\t.localtime
        \\p t
        \\t.localtime("+05:30")
        \\p t
        \\p t.zone
        \\t.gmtime
        \\p t
        \\puts Time.now.utc? == false, Time.now(in: "UTC").utc?
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\2026-07-04 12:00:00 -0400
        \\EDT
        \\true
        \\true
        \\-14400
        \\2026-01-15 00:00:00 -0500
        \\EST
        \\false
        \\2026-03-08 03:00:00 -0400
        \\1969-12-31 19:00:00 -0500
        \\2026-07-04 16:00:00 UTC
        \\2026-07-05 01:00:00 +0900
        \\2026-07-04 12:00:00 -0400
        \\1970-01-01 00:00:00 UTC
        \\true
        \\1969-12-31 19:00:00 -0500
        \\1970-01-01 05:30:00 +0530
        \\nil
        \\1970-01-01 00:00:00 UTC
        \\true
        \\true
        \\
    , try evalPrintedInZone(gpa, runtime_arena.allocator(), source, &buf, "EST5EDT,M3.2.0,M11.1.0"));
}

test "e2e: bad Time arguments raise ArgumentError, TypeError, and RangeError" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const Case = struct { body: []const u8, class_name: []const u8, message: []const u8 };
    const cases = [_]Case{
        .{ .body = "Time.new(2000, 13)\n", .class_name = "ArgumentError", .message = "argument out of range" },
        .{ .body = "Time.new(2000, 1, 32)\n", .class_name = "ArgumentError", .message = "argument out of range" },
        .{ .body = "Time.utc(2000, 1, 1, 24, 1)\n", .class_name = "ArgumentError", .message = "argument out of range" },
        .{ .body = "Time.new(2000, 1, 1, 0, 0, 0, \"+9\")\n", .class_name = "ArgumentError", .message = "\"+HH:MM\", \"-HH:MM\", \"UTC\" or \"A\"..\"I\",\"K\"..\"Z\" expected for utc_offset: +9" },
        .{ .body = "Time.at(0, in: 86400)\n", .class_name = "ArgumentError", .message = "utc_offset out of range" },
        .{ .body = "Time.at(0, 1, :fortnight)\n", .class_name = "ArgumentError", .message = "unexpected unit: fortnight" },
        .{ .body = "Time.now(zone: \"UTC\")\n", .class_name = "ArgumentError", .message = "unknown keyword" },
        .{ .body = "Time.new(\"yesterday\")\n", .class_name = "ArgumentError", .message = "can't parse: \"yesterday\"" },
        .{ .body = "Time.now + Time.now\n", .class_name = "TypeError", .message = "time + time?" },
        .{ .body = "Time.at(0) < 5\n", .class_name = "ArgumentError", .message = "comparison of Time with 5 failed" },
        .{ .body = "Time.at(9.0e18) + 9.0e18\n", .class_name = "RangeError", .message = "time out of range" },
    };
    for (cases) |case| {
        var buf: [16]u8 = undefined;
        var environment = try evalExpectError(gpa, arena, case.body, &buf, error.RaisedException);
        defer environment.deinit();
        const exc = environment.pending_exception.object;
        try std.testing.expectEqualStrings(case.class_name, exc.class.name);
        try std.testing.expectEqualStrings(case.message, exc.ivars.get("@message").?.string);
    }
}

//------------------------------------------------------------------------------
// Time & Date: Date, DateTime, Process, ENV, and ARGV
//
// Each script's expected output is what Ruby 4.0 prints for it. Process
// tests only spawn children that print nothing, and never `fork` (a forked
// test runner would go on running tests); `fork`, `exit`, and `ARGV` from
// the command line are covered by the CLI tests in `main.zig`.
//------------------------------------------------------------------------------

/// `evalPrinted`, with `ENV` built from `environ`, `ARGV` holding `argv`, and
/// the testing `std.Io` (which, unlike the evaluator's fallback, can spawn
/// processes).
fn evalPrintedWithProcess(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: []const u8, buf: []u8, environ: ?*const std.process.Environ.Map, argv: []const []const u8) ![]const u8 {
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
    environment.io = std.testing.io;
    environment.environ = environ;
    environment.argv = argv;
    var w: std.Io.Writer = .fixed(buf);
    _ = try eval.eval(fola_ast, &environment, arena, &w);
    return w.buffered();
}

/// `evalExpectError`, with the testing `std.Io` and an empty `ENV`.
fn evalProcessExpectError(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: []const u8, buf: []u8, expected: anyerror) !env.Environment {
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
    environment.io = std.testing.io;
    var w: std.Io.Writer = .fixed(buf);
    try std.testing.expectError(expected, eval.eval(fola_ast, &environment, arena, &w));
    return environment;
}

test "acceptance: Process.pid > 0 and ENV[\"PATH\"] != nil are both true" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    // The test runner's own environment, as `main.zig` passes the real one.
    const environ = try std.testing.environ.createMap(arena);
    const source =
        \\puts Process.pid > 0
        \\puts ENV["PATH"] != nil
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("true\ntrue\n", try evalPrintedWithProcess(gpa, arena, source, &buf, &environ, &.{}));
}
test "e2e: Date.new, the accessors, and formatting" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require "date"
        \\d = Date.new(2026, 9, 30)
        \\puts d
        \\p d
        \\puts d.year, d.month, d.mon, d.day, d.mday, d.wday, d.yday
        \\puts d.jd, d.mjd, d.cwday, d.cweek, d.cwyear
        \\puts d.leap?, d.wednesday?, d.sunday?
        \\puts d.class == Date
        \\p Date.new(2026, -1, -1)
        \\p Date.new(2024, 2, -1)
        \\p Date.new(2026)
        \\p Date.civil(2026, 3)
        \\p Date.jd(2461314)
        \\p Date.ordinal(2026, 273)
        \\puts Date.valid_date?(2026, 2, 29), Date.valid_date?(2024, 2, 29), Date.valid_civil?(2026, 13, 1)
        \\puts Date.valid_ordinal?(2026, 366), Date.leap?(2000), Date.gregorian_leap?(1900)
        \\puts d.strftime("%A %-d %B %Y, day %j, week %V")
        \\puts d.strftime
        \\puts d.iso8601, d.xmlschema, d.rfc3339, d.httpdate, d.rfc2822, d.ctime
        \\p Date::MONTHNAMES
        \\p Date::ABBR_DAYNAMES
        \\puts Date::ITALY
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\2026-09-30
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\2026
        \\9
        \\9
        \\30
        \\30
        \\3
        \\273
        \\2461314
        \\61313
        \\3
        \\40
        \\2026
        \\false
        \\true
        \\false
        \\true
        \\#<Date: 2026-12-31 ((2461406j,0s,0n),+0s,2299161j)>
        \\#<Date: 2024-02-29 ((2460370j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-01-01 ((2461042j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-03-01 ((2461101j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\false
        \\true
        \\false
        \\false
        \\true
        \\false
        \\Wednesday 30 September 2026, day 273, week 40
        \\2026-09-30
        \\2026-09-30
        \\2026-09-30
        \\2026-09-30T00:00:00+00:00
        \\Wed, 30 Sep 2026 00:00:00 GMT
        \\Wed, 30 Sep 2026 00:00:00 +0000
        \\Wed Sep 30 00:00:00 2026
        \\[nil, "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
        \\["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        \\2299161
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}
test "e2e: Date.parse, strptime, iso8601, and DateTime.parse" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require "date"
        \\p Date.parse("2026-09-30")
        \\p Date.parse("2026/9/30")
        \\p Date.parse("30/09/2026")
        \\p Date.parse("30.09.2026")
        \\p Date.parse("10/11/12")
        \\p Date.parse("Sep 30 2026")
        \\p Date.parse("September 30, 2026")
        \\p Date.parse("30th Sept 2026")
        \\p Date.parse("30-sep-26")
        \\p Date.parse("Wed, 30 Sep 2026 12:00:00 GMT")
        \\p Date.parse("20260930")
        \\p Date.parse("260930")
        \\p Date.parse("2026-09-30T21:09:04+03:00")
        \\p Date.strptime("30/09/2026", "%d/%m/%Y")
        \\p Date.strptime("2026-273", "%Y-%j")
        \\p Date.strptime("Sep 30 99", "%b %d %y")
        \\p Date.strptime("2026-09-30")
        \\p Date.iso8601("2026-09-30")
        \\p Date.iso8601("20260930")
        \\p DateTime.strptime("2026-09-30 09:09:04 PM +0300", "%Y-%m-%d %I:%M:%S %p %z")
        \\p DateTime.strptime("1790791744", "%s")
        \\p DateTime.parse("2026-09-30T21:09:04.5-05:00")
        \\p DateTime.parse("Sep 30 2026 9:15 pm EST")
        \\p DateTime.iso8601("2026-09-30T21:09:04Z")
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2010-11-12 ((2455513j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 1999-09-30 ((2451452j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<DateTime: 2026-09-30T21:09:04+03:00 ((2461314j,65344s,0n),+10800s,2299161j)>
        \\#<DateTime: 2026-09-30T18:09:04+00:00 ((2461314j,65344s,0n),+0s,2299161j)>
        \\#<DateTime: 2026-09-30T21:09:04-05:00 ((2461315j,7744s,500000000n),-18000s,2299161j)>
        \\#<DateTime: 2026-09-30T21:15:00-05:00 ((2461315j,8100s,0n),-18000s,2299161j)>
        \\#<DateTime: 2026-09-30T21:09:04+00:00 ((2461314j,76144s,0n),+0s,2299161j)>
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}
test "e2e: Date arithmetic, comparison, and iteration" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require "date"
        \\d = Date.new(2026, 9, 30)
        \\p d + 1, d - 1, d + 400
        \\p d >> 5, d << 1, d >> 12
        \\p Date.new(2026, 1, 31) >> 1
        \\p d.next_day, d.prev_day(3), d.next_month, d.prev_month(2), d.next_year, d.prev_year, d.next, d.succ
        \\diff = Date.new(2026, 12, 25) - d
        \\p diff
        \\puts diff, diff.to_i
        \\later = d + 10
        \\puts later > d, later < d, d <= d, later >= d, later != d, d == Date.new(2026, 9, 30)
        \\puts d <=> later, later <=> d, d <=> d
        \\p d <=> 5
        \\puts d.eql?(Date.new(2026, 9, 30))
        \\d.upto(Date.new(2026, 10, 2)) { |x| puts x }
        \\Date.new(2026, 10, 2).downto(d) { |x| puts x }
        \\d.step(Date.new(2026, 10, 10), 4) { |x| puts x }
        \\d = Date.new(2026, 9, 30)
        \\p d <=> 2461314, d <=> 2461313.5, d <=> 2461313, d == 2461313.5, d < 2461400
        \\p DateTime.new(2026, 9, 30, 12) <=> 2461314
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\#<Date: 2026-10-01 ((2461315j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-29 ((2461313j,0s,0n),+0s,2299161j)>
        \\#<Date: 2027-11-04 ((2461714j,0s,0n),+0s,2299161j)>
        \\#<Date: 2027-02-28 ((2461465j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-08-30 ((2461283j,0s,0n),+0s,2299161j)>
        \\#<Date: 2027-09-30 ((2461679j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-02-28 ((2461100j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-10-01 ((2461315j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-27 ((2461311j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-10-30 ((2461344j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-07-30 ((2461252j,0s,0n),+0s,2299161j)>
        \\#<Date: 2027-09-30 ((2461679j,0s,0n),+0s,2299161j)>
        \\#<Date: 2025-09-30 ((2460949j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-10-01 ((2461315j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-10-01 ((2461315j,0s,0n),+0s,2299161j)>
        \\(86/1)
        \\86/1
        \\86
        \\true
        \\false
        \\true
        \\true
        \\true
        \\true
        \\-1
        \\1
        \\0
        \\1
        \\true
        \\2026-09-30
        \\2026-10-01
        \\2026-10-02
        \\2026-10-02
        \\2026-10-01
        \\2026-09-30
        \\2026-09-30
        \\2026-10-04
        \\2026-10-08
        \\-1
        \\0
        \\1
        \\true
        \\true
        \\0
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}
test "e2e: DateTime fields, offsets, arithmetic, and conversions" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require "date"
        \\dt = DateTime.new(2026, 9, 30, 21, 9, 4, "+03:00")
        \\puts dt
        \\p dt
        \\puts dt.year, dt.month, dt.day, dt.hour, dt.min, dt.minute, dt.sec, dt.second
        \\puts dt.zone
        \\p dt.offset
        \\p dt.new_offset
        \\p dt.new_offset("-05:00")
        \\p dt.new_offset(Rational(9, 24))
        \\puts dt.iso8601, dt.rfc3339, dt.xmlschema, dt.strftime, dt.strftime("%H:%M %Z")
        \\p dt + 1
        \\p dt + Rational(1, 2)
        \\p dt - Rational(1, 24)
        \\p dt - DateTime.new(2026, 9, 30, 12, 0, 0, "+03:00")
        \\p DateTime.new(2026, 9, 30, 12, 30, 15.5)
        \\p DateTime.new(2026, 9, 30, -1, -1, -1)
        \\p DateTime.new(2026, 9, 30, 24)
        \\p dt.to_date
        \\p Date.new(2026, 9, 30).to_datetime
        \\p dt.sec_fraction
        \\p DateTime.new(2026, 1, 1, 0, 0, 0.25).sec_fraction
        \\puts dt.class.superclass == Date, dt.is_a?(Date)
        \\puts dt == DateTime.new(2026, 9, 30, 18, 9, 4, "+00:00")
        \\puts Date.new(2026, 9, 30) === dt, Date.new(2026, 9, 30) == DateTime.new(2026, 9, 30)
        \\p dt.to_time
        \\p Time.at(0).utc.to_date
        \\p Time.at(0).getlocal("+09:00").to_datetime
        \\p DateTime.jd(2461314)
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\2026-09-30T21:09:04+03:00
        \\#<DateTime: 2026-09-30T21:09:04+03:00 ((2461314j,65344s,0n),+10800s,2299161j)>
        \\2026
        \\9
        \\30
        \\21
        \\9
        \\9
        \\4
        \\4
        \\+03:00
        \\(1/8)
        \\#<DateTime: 2026-09-30T18:09:04+00:00 ((2461314j,65344s,0n),+0s,2299161j)>
        \\#<DateTime: 2026-09-30T13:09:04-05:00 ((2461314j,65344s,0n),-18000s,2299161j)>
        \\#<DateTime: 2026-10-01T03:09:04+09:00 ((2461314j,65344s,0n),+32400s,2299161j)>
        \\2026-09-30T21:09:04+03:00
        \\2026-09-30T21:09:04+03:00
        \\2026-09-30T21:09:04+03:00
        \\2026-09-30T21:09:04+03:00
        \\21:09 +03:00
        \\#<DateTime: 2026-10-01T21:09:04+03:00 ((2461315j,65344s,0n),+10800s,2299161j)>
        \\#<DateTime: 2026-10-01T09:09:04+03:00 ((2461315j,22144s,0n),+10800s,2299161j)>
        \\#<DateTime: 2026-09-30T20:09:04+03:00 ((2461314j,61744s,0n),+10800s,2299161j)>
        \\(2059/5400)
        \\#<DateTime: 2026-09-30T12:30:15+00:00 ((2461314j,45015s,500000000n),+0s,2299161j)>
        \\#<DateTime: 2026-09-30T23:59:59+00:00 ((2461314j,86399s,0n),+0s,2299161j)>
        \\#<DateTime: 2026-10-01T00:00:00+00:00 ((2461315j,0s,0n),+0s,2299161j)>
        \\#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>
        \\#<DateTime: 2026-09-30T00:00:00+00:00 ((2461314j,0s,0n),+0s,2299161j)>
        \\(0/1)
        \\(1/4)
        \\true
        \\true
        \\true
        \\true
        \\true
        \\2026-09-30 21:09:04 +0300
        \\#<Date: 1970-01-01 ((2440588j,0s,0n),+0s,2299161j)>
        \\#<DateTime: 1970-01-01T09:00:00+09:00 ((2440588j,0s,0n),+32400s,2299161j)>
        \\#<DateTime: 2026-09-30T00:00:00+00:00 ((2461314j,0s,0n),+0s,2299161j)>
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}
test "e2e: Date#to_time and Time#to_date in the local zone" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\d = Date.new(2026, 7, 4)
        \\p d.to_time
        \\p Date.new(2026, 1, 15).to_time
        \\p Time.new(2026, 7, 4, 23, 30, 0).to_date
        \\p Time.new(2026, 7, 4, 23, 30, 0).to_datetime
        \\p Time.utc(2026, 7, 5, 2).to_date
        \\p DateTime.new(2026, 7, 4, 12, 0, 0, "+09:00").to_time
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\2026-07-04 00:00:00 -0400
        \\2026-01-15 00:00:00 -0500
        \\#<Date: 2026-07-04 ((2461226j,0s,0n),+0s,2299161j)>
        \\#<DateTime: 2026-07-04T23:30:00-04:00 ((2461227j,12600s,0n),-14400s,2299161j)>
        \\#<Date: 2026-07-05 ((2461227j,0s,0n),+0s,2299161j)>
        \\2026-07-04 12:00:00 +0900
        \\
    , try evalPrintedInZone(gpa, runtime_arena.allocator(), source, &buf, "EST5EDT,M3.2.0,M11.1.0"));
}

test "e2e: bad Date arguments raise Date::Error and ArgumentError" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const Case = struct { body: []const u8, class_name: []const u8, message: []const u8 };
    const cases = [_]Case{
        .{ .body = "Date.new(2026, 2, 30)\n", .class_name = "Date::Error", .message = "invalid date" },
        .{ .body = "Date.new(2026, 13, 1)\n", .class_name = "Date::Error", .message = "invalid date" },
        .{ .body = "Date.parse(\"nonsense\")\n", .class_name = "Date::Error", .message = "invalid date" },
        .{ .body = "Date.strptime(\"2026-09-30\", \"%d/%m/%Y\")\n", .class_name = "Date::Error", .message = "invalid date" },
        .{ .body = "Date.iso8601(\"Sep 30 2026\")\n", .class_name = "Date::Error", .message = "invalid date" },
        .{ .body = "DateTime.new(2026, 1, 1, 25)\n", .class_name = "Date::Error", .message = "invalid date" },
        .{ .body = "DateTime.new(2026, 1, 1, 24, 1)\n", .class_name = "Date::Error", .message = "invalid date" },
        .{ .body = "Date.new(2026, 1, 1) + 1000000 * 1000000000\n", .class_name = "Date::Error", .message = "invalid date" },
        .{ .body = "Date.new(2026, 1, 1) < \"x\"\n", .class_name = "ArgumentError", .message = "comparison of Date with String failed" },
        .{ .body = "DateTime.now < nil\n", .class_name = "ArgumentError", .message = "comparison of DateTime with nil failed" },
        .{ .body = "Date.new(2026, 1, 1).step(Date.new(2026, 2, 1), 0)\n", .class_name = "ArgumentError", .message = "step can't be 0" },
    };
    for (cases) |case| {
        var buf: [16]u8 = undefined;
        var environment = try evalExpectError(gpa, arena, case.body, &buf, error.RaisedException);
        defer environment.deinit();
        const exc = environment.pending_exception.object;
        try std.testing.expectEqualStrings(case.class_name, exc.class.name);
        try std.testing.expectEqualStrings(case.message, exc.ivars.get("@message").?.string);
    }
    var buf: [16]u8 = undefined;
    var environment = try evalExpectError(gpa, arena, "Date.new(2026, 1, 1) + \"x\"\n", &buf, error.TypeMismatch);
    environment.deinit();
}

test "e2e: ENV reads, writes, and Hash methods, and ARGV" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("PATH", "/usr/bin:/bin");
    try environ.put("HOME", "/home/fola");
    try environ.put("FOLA_GREETING", "hello");
    const source =
        \\p ENV["FOLA_GREETING"], ENV["HOME"], ENV["NOPE_FOLA"]
        \\p ENV.length, ENV.size, ENV.empty?, ENV.keys, ENV.values
        \\p ENV.key?("HOME"), ENV.has_key?("NOPE_FOLA"), ENV.include?("PATH"), ENV.member?("PATH"), ENV.value?("hello")
        \\p ENV.fetch("HOME"), ENV.fetch("NOPE_FOLA", "fallback"), ENV.fetch("NOPE_FOLA") { |name| name + "?" }
        \\ENV["FOLA_NEW"] = "1"
        \\p ENV.store("FOLA_OTHER", "2"), ENV["FOLA_NEW"], ENV.length
        \\p ENV.delete("FOLA_OTHER"), ENV.delete("FOLA_OTHER")
        \\ENV["FOLA_NEW"] = nil
        \\p ENV["FOLA_NEW"], ENV.key?("FOLA_NEW")
        \\ENV.update("FOLA_A" => "a", "FOLA_B" => "b")
        \\p ENV["FOLA_A"], ENV.merge!("FOLA_A" => "A") == ENV, ENV["FOLA_A"]
        \\h = ENV.to_h
        \\h["FOLA_A"] = "changed"
        \\p ENV["FOLA_A"], ENV.to_hash.class == Hash
        \\found = []
        \\ENV.each { |name, v| found.push(name) if v == "b" }
        \\p found, ENV.any? { |name, v| v == "hello" }, ENV.count { |name, v| name.start_with?("FOLA_") }
        \\puts ENV
        \\p ENV.to_s, ENV.class == Object
        \\p ARGV, ARGV.length
        \\ARGV.shift
        \\p ARGV
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\"hello"
        \\"/home/fola"
        \\nil
        \\3
        \\3
        \\false
        \\["PATH", "HOME", "FOLA_GREETING"]
        \\["/usr/bin:/bin", "/home/fola", "hello"]
        \\true
        \\false
        \\true
        \\true
        \\true
        \\"/home/fola"
        \\"fallback"
        \\"NOPE_FOLA?"
        \\"2"
        \\"1"
        \\5
        \\"2"
        \\nil
        \\nil
        \\false
        \\"a"
        \\true
        \\"A"
        \\"A"
        \\true
        \\["FOLA_B"]
        \\true
        \\3
        \\ENV
        \\"ENV"
        \\true
        \\["first", "second"]
        \\2
        \\["second"]
        \\
    , try evalPrintedWithProcess(gpa, arena, source, &buf, &environ, &.{ "first", "second" }));
}

test "e2e: Process ids, spawn, wait, kill, and clock_gettime" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const environ = try std.testing.environ.createMap(arena);
    const source =
        \\puts Process.pid > 0, Process.ppid > 0, Process.pid != Process.ppid
        \\puts Process.uid >= 0, Process.euid >= 0, Process.gid >= 0, Process.egid >= 0
        \\p Process.last_status
        \\pid = Process.spawn("sh", "-c", "exit 7")
        \\pair = Process.wait2(pid)
        \\st = pair[1]
        \\p pair[0] == pid, st.pid == pid, st.exitstatus, st.success?, st.exited?, st.signaled?, st.termsig, st.to_i
        \\p Process.last_status == st, Process.last_status.class == Process::Status
        \\ENV["FOLA_SPAWN_CHECK"] = "yes"
        \\Process.wait(Process.spawn("test \"$FOLA_SPAWN_CHECK\" = yes"))
        \\p Process.last_status.success?
        \\Process.wait(Process.spawn({"FOLA_SPAWN_CHECK" => nil}, "test -z \"$FOLA_SPAWN_CHECK\""))
        \\p Process.last_status.success?
        \\Process.wait(Process.spawn("sh", "-c", "test \"$(pwd)\" = /", chdir: "/"))
        \\p Process.last_status.success?
        \\pid = Process.spawn("sleep 30")
        \\p Process.kill(:TERM, pid)
        \\st = Process.wait2(pid)[1]
        \\p st.signaled?, st.termsig, st.exitstatus, st.success?
        \\pid = Process.spawn("sleep", "30")
        \\Process.kill("SIGKILL", pid)
        \\p Process.wait2(pid)[1].termsig
        \\p Process.kill(0, Process.pid)
        \\p Process::WNOHANG, Process::CLOCK_REALTIME, Process::CLOCK_MONOTONIC
        \\t1 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        \\t2 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        \\p t1.class == Float, t2 >= t1
        \\p Process.clock_gettime(Process::CLOCK_REALTIME, :second) > 1700000000
        \\p Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond).class == Integer
        \\p Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :float_millisecond) >= 0
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\true
        \\true
        \\true
        \\true
        \\true
        \\true
        \\true
        \\nil
        \\true
        \\true
        \\7
        \\false
        \\true
        \\false
        \\nil
        \\1792
        \\true
        \\true
        \\true
        \\true
        \\true
        \\1
        \\true
        \\15
        \\nil
        \\nil
        \\9
        \\1
        \\1
        \\0
        \\1
        \\true
        \\true
        \\true
        \\true
        \\true
        \\
    , try evalPrintedWithProcess(gpa, arena, source, &buf, &environ, &.{}));
}

test "e2e: Signal.list, signame, and trap handlers run between statements" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\p Signal.list["EXIT"], Signal.list["HUP"], Signal.list["KILL"], Signal.list["TERM"]
        \\p Signal.list.size > 30
        \\p Signal.signame(0), Signal.signame(2), Signal.signame(9), Signal.signame(99)
        \\got = []
        \\p Signal.trap("USR1") { |signo| got << signo }
        \\Process.kill(:USR1, Process.pid)
        \\Process.kill("SIGUSR1", Process.pid)
        \\p got.size, got[0] == Signal.list["USR1"], got[1] == Signal.list["USR1"]
        \\p trap(:SIGUSR1, "IGNORE") == nil
        \\Process.kill(:USR1, Process.pid)
        \\p got.size
        \\p Signal.trap(Signal.list["USR1"], "SIG_DFL")
        \\p Signal.trap(:USR2, nil), Signal.trap(:USR2, "")
        \\Process.kill(:USR2, Process.pid)
        \\p Signal.trap(:USR2, "SYSTEM_DEFAULT"), Signal.trap(:USR2, "DEFAULT")
        \\p Signal.trap("EXIT") { }, Signal.trap(0, "DEFAULT").nil?
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\0
        \\1
        \\9
        \\15
        \\true
        \\"EXIT"
        \\"INT"
        \\"KILL"
        \\nil
        \\"DEFAULT"
        \\2
        \\true
        \\true
        \\false
        \\2
        \\"IGNORE"
        \\"DEFAULT"
        \\nil
        \\"IGNORE"
        \\"SYSTEM_DEFAULT"
        \\nil
        \\false
        \\
    , try evalPrintedWithProcess(gpa, arena, source, &buf, null, &.{}));
}

test "e2e: failed Process and ENV calls raise Errno, ArgumentError, and KeyError" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const Case = struct { body: []const u8, class_name: []const u8, message: []const u8 };
    const cases = [_]Case{
        .{ .body = "Process.wait(Process.pid)\n", .class_name = "Errno::ECHILD", .message = "No child processes" },
        .{ .body = "Process.kill(:NOPE, Process.pid)\n", .class_name = "ArgumentError", .message = "unsupported signal 'SIGNOPE'" },
        .{ .body = "Process.kill(0, 999999999)\n", .class_name = "Errno::ESRCH", .message = "No such process" },
        .{ .body = "Process.spawn(\"no-such-command-fola\")\n", .class_name = "Errno::ENOENT", .message = "No such file or directory - no-such-command-fola" },
        .{ .body = "Process.spawn(\"true\", nope: 1)\n", .class_name = "ArgumentError", .message = "wrong exec option symbol: nope" },
        .{ .body = "Process.clock_gettime(99)\n", .class_name = "Errno::EINVAL", .message = "Invalid argument - clock_gettime(99)" },
        .{ .body = "Process.clock_gettime(Process::CLOCK_MONOTONIC, :fortnight)\n", .class_name = "ArgumentError", .message = "unexpected unit: fortnight" },
        .{ .body = "ENV[\"A=B\"] = \"1\"\n", .class_name = "Errno::EINVAL", .message = "Invalid argument - setenv(A=B)" },
        .{ .body = "ENV.fetch(\"NOPE_FOLA\")\n", .class_name = "KeyError", .message = "key not found: \"NOPE_FOLA\"" },
        .{ .body = "Process.exec(\"no-such-command-fola\")\n", .class_name = "Errno::ENOENT", .message = "No such file or directory - no-such-command-fola" },
        .{ .body = "exec(\"true\", chdir: \"/no/such/dir/fola\")\n", .class_name = "Errno::ENOENT", .message = "No such file or directory - /no/such/dir/fola" },
        .{ .body = "Signal.trap(:NOPE) { }\n", .class_name = "ArgumentError", .message = "unsupported signal 'SIGNOPE'" },
        .{ .body = "trap(:KILL) { }\n", .class_name = "Errno::EINVAL", .message = "Invalid argument - SIGKILL" },
        .{ .body = "trap(:SEGV) { }\n", .class_name = "ArgumentError", .message = "can't trap reserved signal: SIGSEGV" },
        .{ .body = "trap(:USR1, \"puts 1\")\n", .class_name = "ArgumentError", .message = "unsupported trap command: puts 1" },
    };
    for (cases) |case| {
        var buf: [16]u8 = undefined;
        var environment = try evalProcessExpectError(gpa, arena, case.body, &buf, error.RaisedException);
        defer environment.deinit();
        const exc = environment.pending_exception.object;
        try std.testing.expectEqualStrings(case.class_name, exc.class.name);
        try std.testing.expectEqualStrings(case.message, exc.ivars.get("@message").?.string);
    }
    var buf: [16]u8 = undefined;
    var environment = try evalProcessExpectError(gpa, arena, "ENV[\"X\"] = 1\n", &buf, error.TypeMismatch);
    environment.deinit();
}

//------------------------------------------------------------------------------
// JSON: JSON.parse, JSON.generate, JSON.pretty_generate, and #to_json
//
// Output matches Ruby's `json`, except that `JSON.parse` keys objects by
// Symbol unless given `symbolize_names: false`, so a symbol-keyed Hash
// round-trips.
//------------------------------------------------------------------------------

test "e2e: YAML CSV and INI parsing and generation" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\y = YAML.parse("name: Ada\nitems:\n  - one\n  - two\n")
        \\puts y["name"], y["items"][1]
        \\puts YAML.parse(YAML.generate(y)) == y
        \\c = CSV.parse("a,\"b,c\"\nx,y\n")
        \\puts c[0][1]
        \\puts CSV.parse(CSV.generate(c)) == c
        \\i = INI.parse("[server]\nport=8080\n")
        \\puts i["server"]["port"]
        \\
    ;
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Ada\ntwo\ntrue\nb,c\ntrue\n8080\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "acceptance: JSON.parse(JSON.generate({a: 1, b: [2, 3]})) == {a: 1, b: [2, 3]} is true" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require "json"
        \\puts JSON.parse(JSON.generate({a: 1, b: [2, 3]})) == {a: 1, b: [2, 3]}
        \\
    ;
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("true\n", try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Array and Hash == compare contents" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\p [[1, [2, "x"]] == [1, [2, "x"]], [1, 2] == [2, 1], [1, 2] == [1, 2, 3], [1] != [1.0]]
        \\p [{a: 1, b: {c: [2]}} == {b: {c: [2]}, a: 1}, {a: 1} == {"a" => 1}, {a: 1} == {a: 2}, {} == {}]
        \\a = [1]
        \\a << a
        \\p [a == a, [[1], [1]].include?([1]), [[1], [2]].index([2])]
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\[true, false, false, false]
        \\[true, false, false, true]
        \\[true, true, 1]
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: JSON.generate, pretty_generate, and to_json" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts JSON.generate({name: "Fola", version: 1.0, tags: ["fast", :ruby_like], none: nil, ok: true})
        \\puts JSON.generate({"q" => "a\"b\\c\n\t\u0001", 1 => 2, 1.5 => [], nil => {}})
        \\puts JSON.generate([0.1, 1e20, 1.5e-7, -0.0, 2**70, -3])
        \\puts JSON.generate("héllo"), JSON.generate(nil)
        \\puts JSON.pretty_generate({a: 1, b: [2, {c: []}], d: {}})
        \\puts JSON.pretty_generate([]), JSON.pretty_generate({})
        \\puts JSON.generate({a: [1, 2]}, space: " ", array_nl: " ")
        \\puts JSON.generate([Float::NAN, Float::INFINITY], allow_nan: true)
        \\puts({name: "Fola"}.to_json, [1, "x", nil].to_json, "hi".to_json, :sym.to_json, 42.to_json, nil.to_json)
        \\puts({a: [1]}.to_json(indent: "  ", object_nl: "\n", array_nl: "\n", space: " "))
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\{"name":"Fola","version":1.0,"tags":["fast","ruby_like"],"none":null,"ok":true}
        \\{"q":"a\"b\\c\n\t\u0001","1":2,"1.5":[],"":{}}
        \\[0.1,1.0e+20,1.5e-07,-0.0,1180591620717411303424,-3]
        \\"héllo"
        \\null
        \\{
        \\  "a": 1,
        \\  "b": [
        \\    2,
        \\    {
        \\      "c": []
        \\    }
        \\  ],
        \\  "d": {}
        \\}
        \\[]
        \\{}
        \\{"a": [ 1, 2 ]}
        \\[NaN,Infinity]
        \\{"name":"Fola"}
        \\[1,"x",null]
        \\"hi"
        \\"sym"
        \\42
        \\null
        \\{
        \\  "a": [
        \\    1
        \\  ]
        \\}
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: JSON.parse values, escapes, and Symbol or String keys" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\p JSON.parse('{"name": "Fola", "version": 1.0, "tags": ["fast"], "meta": {"stars": -3, "ok": false, "none": null}}')
        \\p JSON.parse('{"name": "Fola", "n": {"x": 1}}', symbolize_names: false)
        \\p JSON.parse(' [1, 2.5e3, "q\\u00e9\\ud83d\\ude00", true] ')
        \\p JSON.parse('"q\\"\\\\\\/\\n\\t"') == "q\"\\/\n\t"
        \\p JSON.parse("12345678901234567890123"), JSON.parse('"x"'), JSON.parse("null")
        \\p JSON.parse('{"a": 1, "a": 2}')
        \\p JSON.parse("[NaN]", allow_nan: true)[0].nan?
        \\p JSON.parse("[[[1]]]", max_nesting: false)
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\{:name=>"Fola", :version=>1, :tags=>["fast"], :meta=>{:stars=>-3, :ok=>false, :none=>nil}}
        \\{"name"=>"Fola", "n"=>{"x"=>1}}
        \\[1, 2500, "qé😀", true]
        \\true
        \\12345678901234567890123
        \\"x"
        \\nil
        \\{:a=>2}
        \\true
        \\[[[1]]]
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: JSON round-trips documents and objects with to_json or to_s" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\class Point
        \\  def initialize(x, y)
        \\    @x = x
        \\    @y = y
        \\  end
        \\  def to_json(state = nil)
        \\    {x: @x, y: @y}.to_json
        \\  end
        \\end
        \\class Tag
        \\  def to_s
        \\    "tag"
        \\  end
        \\end
        \\class Plain
        \\end
        \\doc = {name: "Fola", version: 1.5, tags: ["a", "b"], meta: {nested: [[], {}, nil, true, -2]}}
        \\p JSON.parse(JSON.generate(doc)) == doc
        \\p JSON.parse(JSON.pretty_generate(doc)) == doc
        \\p JSON.parse(doc.to_json) == doc
        \\p JSON.parse(JSON.generate({"s" => 1}), symbolize_names: false) == {"s" => 1}
        \\p JSON.generate({k: :v}) == JSON.generate({"k" => "v"})
        \\puts JSON.generate([Point.new(1, 2), Tag.new, Plain.new])
        \\puts Point.new(3, 4).to_json
        \\p JSON.parse(JSON.generate([Point.new(1, 2)])) == [{x: 1, y: 2}]
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\true
        \\true
        \\true
        \\true
        \\true
        \\[{"x":1,"y":2},"tag","#<Plain>"]
        \\{"x":3,"y":4}
        \\true
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: bad JSON raises JSON::ParserError, NestingError, and GeneratorError" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const Case = struct { body: []const u8, class_name: []const u8, message: []const u8 };
    const cases = [_]Case{
        .{ .body = "JSON.parse(\"\")\n", .class_name = "JSON::ParserError", .message = "unexpected end of input" },
        .{ .body = "JSON.parse(\"{\\\"a\\\" 1}\")\n", .class_name = "JSON::ParserError", .message = "unexpected token at '1}'" },
        .{ .body = "JSON.parse(\"[1, 2,]\")\n", .class_name = "JSON::ParserError", .message = "unexpected token at ']'" },
        .{ .body = "JSON.parse(\"{a: 1}\")\n", .class_name = "JSON::ParserError", .message = "unexpected token at 'a: 1}'" },
        .{ .body = "JSON.parse(\"[NaN]\")\n", .class_name = "JSON::ParserError", .message = "unexpected token at 'NaN]'" },
        .{ .body = "JSON.parse(\"[1] [2]\")\n", .class_name = "JSON::ParserError", .message = "unexpected token at '[2]'" },
        .{ .body = "JSON.parse(\"[[1]]\", max_nesting: 1)\n", .class_name = "JSON::NestingError", .message = "nesting of 2 is too deep" },
        .{ .body = "JSON.generate([[1]], max_nesting: 1)\n", .class_name = "JSON::NestingError", .message = "nesting of 2 is too deep" },
        .{ .body = "a = []\na << a\nJSON.generate(a)\n", .class_name = "JSON::NestingError", .message = "nesting of 101 is too deep" },
        .{ .body = "JSON.generate([Float::NAN])\n", .class_name = "JSON::GeneratorError", .message = "NaN not allowed in JSON" },
        .{ .body = "Float::INFINITY.to_json\n", .class_name = "JSON::GeneratorError", .message = "Infinity not allowed in JSON" },
    };
    for (cases) |case| {
        var buf: [16]u8 = undefined;
        var environment = try evalExpectError(gpa, arena, case.body, &buf, error.RaisedException);
        defer environment.deinit();
        const exc = environment.pending_exception.object;
        try std.testing.expectEqualStrings(case.class_name, exc.class.name);
        try std.testing.expectEqualStrings(case.message, exc.ivars.get("@message").?.string);
    }
    // The error classes nest as in Ruby.
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\true
        \\true
        \\true
        \\
    , try evalPrinted(gpa, arena,
        \\p JSON::NestingError.superclass == JSON::ParserError
        \\p JSON::ParserError.superclass == JSON::JSONError
        \\p JSON::GeneratorError.superclass == JSON::JSONError
        \\
    , &buf));
}

//------------------------------------------------------------------------------
// Databases: SQLite3 and Redis
//
// The SQLite tests skip when `libsqlite3` can't be loaded. The Redis tests
// talk to `MockRedisServer`, an in-memory RESP server on a background
// thread; each script starts with `port = <n>`.
//------------------------------------------------------------------------------

/// Whether `class_name` is `class_obj` or one of its superclasses.
fn classChainHas(class_obj: *value.Class, class_name: []const u8) bool {
    var current: ?*value.Class = class_obj;
    while (current) |c| : (current = c.superclass) {
        if (std.mem.eql(u8, c.name, class_name)) return true;
    }
    return false;
}

fn requireSqlite() !void {
    _ = sqlite.api() catch return error.SkipZigTest;
}

test "e2e: SQLite3 CRUD with execute, binds, prepare, and results_as_hash" {
    try requireSqlite();
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require "sqlite3"
        \\db = SQLite3::Database.new(":memory:")
        \\db.execute_batch("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, score REAL); CREATE UNIQUE INDEX by_name ON users (name);")
        \\db.execute("INSERT INTO users (name, score) VALUES (?, ?)", ["ada", 9.5])
        \\db.execute("INSERT INTO users (name, score) VALUES (?, ?)", "bob", nil)
        \\p db.last_insert_row_id
        \\p db.execute("SELECT id, name, score FROM users ORDER BY id")
        \\db.execute("UPDATE users SET score = :score WHERE name = :name", {score: 7, name: "bob"})
        \\p db.changes
        \\p db.get_first_row("SELECT name, score FROM users WHERE id = ?", 2)
        \\p db.get_first_value("SELECT count(*) FROM users")
        \\p db.get_first_value("SELECT name FROM users WHERE id = 99")
        \\stmt = db.prepare("SELECT name FROM users WHERE score > ? ORDER BY name")
        \\p stmt.columns
        \\p stmt.execute(8)
        \\p stmt.execute(0)
        \\stmt.close
        \\p stmt.closed?
        \\db.prepare("SELECT ?, ?") { |s| p s.bind_params(1, "x").execute }
        \\db.results_as_hash = true
        \\db.query("SELECT name, score FROM users ORDER BY id") { |row| p row }
        \\db.execute("DELETE FROM users WHERE name = ?", "ada")
        \\p db.changes
        \\p db.execute("SELECT name FROM users")
        \\db.close
        \\p db.closed?
        \\p SQLite3::Database.open(":memory:") { |d| d.execute("SELECT 1 + 1, 'x', NULL, 2.5") }
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\2
        \\[[1, "ada", 9.5], [2, "bob", nil]]
        \\1
        \\["bob", 7]
        \\2
        \\nil
        \\["name"]
        \\[["ada"]]
        \\[["ada"], ["bob"]]
        \\true
        \\[[1, "x"]]
        \\{"name"=>"ada", "score"=>9.5}
        \\{"name"=>"bob", "score"=>7}
        \\1
        \\[{"name"=>"bob"}]
        \\true
        \\[[2, "x", nil, 2.5]]
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: SQLite3 transactions commit, roll back explicitly, and roll back on a raise" {
    try requireSqlite();
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const path = ".zig-cache/fola-test-sqlite-tx.db";
    file.delete(file.defaultIo(), path) catch {};
    defer file.delete(file.defaultIo(), path) catch {};

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("true\n1\nfalse\ntrue\n1\n", try evalPrinted(gpa, arena,
        \\db = SQLite3::Database.new(".zig-cache/fola-test-sqlite-tx.db")
        \\db.execute("CREATE TABLE t (n INTEGER)")
        \\p db.transaction { |t| t.execute("INSERT INTO t VALUES (1)") }
        \\p db.get_first_value("SELECT count(*) FROM t")
        \\p db.transaction_active?
        \\db.transaction
        \\db.execute("INSERT INTO t VALUES (2)")
        \\p db.transaction_active?
        \\db.rollback
        \\p db.get_first_value("SELECT count(*) FROM t")
        \\db.close
        \\
    , &buf));

    // `begin`/`rescue` isn't wired into the evaluator, so the raise ends
    // the script; a second run sees the rolled-back table.
    var environment = try evalExpectError(gpa, arena,
        \\db = SQLite3::Database.new(".zig-cache/fola-test-sqlite-tx.db")
        \\db.transaction do |t|
        \\  t.execute("INSERT INTO t VALUES (3)")
        \\  raise "boom"
        \\end
        \\
    , &buf, error.RaisedException);
    environment.deinit();
    try std.testing.expectEqualStrings("1\n", try evalPrinted(gpa, arena,
        \\db = SQLite3::Database.new(".zig-cache/fola-test-sqlite-tx.db")
        \\p db.get_first_value("SELECT count(*) FROM t")
        \\
    , &buf));
}

test "e2e: SQLite3 failures raise the sqlite3 gem's exception classes" {
    try requireSqlite();
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const Case = struct { body: []const u8, class_name: []const u8, message: []const u8 };
    const cases = [_]Case{
        .{ .body = "SQLite3::Database.new(\":memory:\").execute(\"SELEC 1\")\n", .class_name = "SQLite3::SQLException", .message = "near \"SELEC\": syntax error" },
        .{ .body = "db = SQLite3::Database.new(\":memory:\")\ndb.execute(\"CREATE TABLE u (k UNIQUE)\")\ndb.execute(\"INSERT INTO u VALUES (1)\")\ndb.execute(\"INSERT INTO u VALUES (?)\", 1)\n", .class_name = "SQLite3::ConstraintException", .message = "UNIQUE constraint failed: u.k" },
        .{ .body = "SQLite3::Database.new(\"/nonexistent-dir/fola.db\", readonly: true)\n", .class_name = "SQLite3::CantOpenException", .message = "unable to open database file - /nonexistent-dir/fola.db" },
        .{ .body = "db = SQLite3::Database.new(\":memory:\")\ndb.close\ndb.execute(\"SELECT 1\")\n", .class_name = "SQLite3::Exception", .message = "cannot use a closed database" },
        .{ .body = "SQLite3::Database.new(\":memory:\").execute(\"SELECT :a\", {b: 1})\n", .class_name = "SQLite3::Exception", .message = "no such bind parameter 'b'" },
        .{ .body = "SQLite3::Database.new(\":memory:\").execute(\"SELECT ?\", 1, 2)\n", .class_name = "SQLite3::RangeException", .message = "column index out of range" },
    };
    for (cases) |case| {
        var buf: [16]u8 = undefined;
        var environment = try evalExpectError(gpa, arena, case.body, &buf, error.RaisedException);
        defer environment.deinit();
        const exc = environment.pending_exception.object;
        try std.testing.expectEqualStrings(case.class_name, exc.class.name);
        try std.testing.expectEqualStrings(case.message, exc.ivars.get("@message").?.string);
        try std.testing.expect(classChainHas(exc.class, "StandardError"));
    }
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("true\ntrue\n", try evalPrinted(gpa, arena,
        \\p SQLite3::ConstraintException.superclass == SQLite3::Exception
        \\p SQLite3::Database.new(":memory:").is_a?(SQLite3::Database)
        \\
    , &buf));
}

/// An in-memory Redis on a loopback port, serving one connection at a time
/// on a background thread. It understands the commands the `Redis` client
/// sends, plus `DROP`, which closes the connection without a reply. It
/// requires `AUTH secret` when started with `requirepass`.
const MockRedisServer = struct {
    const SortedItem = struct { score: i64, member: []const u8 };
    listener: std.Io.net.Socket,
    thread: std.Thread,
    requirepass: bool,
    quitting: std.atomic.Value(bool) = .init(false),
    /// The connection being served, or -1; `stop` shuts it down so a
    /// script that never closed its client can't block the thread.
    current: std.atomic.Value(i64) = .init(-1),
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    strings: std.StringHashMapUnmanaged([]const u8) = .empty,
    lists: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,
    sorted: std.StringHashMapUnmanaged(std.ArrayList(SortedItem)) = .empty,

    fn start(requirepass: bool) !*MockRedisServer {
        const server = try std.testing.allocator.create(MockRedisServer);
        errdefer std.testing.allocator.destroy(server);
        server.* = .{
            .listener = try socket.listen(std.testing.io, socket.literalAddress("127.0.0.1", 0, null).?, 16),
            .thread = undefined,
            .requirepass = requirepass,
        };
        server.thread = try std.Thread.spawn(.{}, run, .{server});
        return server;
    }

    fn port(server: *const MockRedisServer) u16 {
        return server.listener.address.getPort();
    }

    fn stop(server: *MockRedisServer) void {
        const io = std.testing.io;
        server.quitting.store(true, .seq_cst);
        const current = server.current.load(.seq_cst);
        if (current >= 0) socket.shutdown(io, @intCast(current), .both) catch {};
        // Wake a blocked `accept`.
        if (socket.connect(io, socket.literalAddress("127.0.0.1", server.port(), null).?)) |conn| {
            socket.close(io, conn.handle);
        } else |_| {}
        server.thread.join();
        socket.close(io, server.listener.handle);
        server.arena.deinit();
        std.testing.allocator.destroy(server);
    }

    fn run(server: *MockRedisServer) void {
        const io = std.testing.io;
        while (!server.quitting.load(.seq_cst)) {
            const conn = socket.accept(io, server.listener.handle) catch return;
            server.current.store(conn.handle, .seq_cst);
            if (!server.quitting.load(.seq_cst)) server.serve(conn.handle) catch {};
            server.current.store(-1, .seq_cst);
            socket.close(io, conn.handle);
        }
    }

    fn serve(server: *MockRedisServer, handle: socket.Handle) !void {
        const io = std.testing.io;
        const a = server.arena.allocator();
        var pending: std.ArrayList(u8) = .empty;
        var authed = !server.requirepass;
        while (true) {
            const parsed = redis.parseReply(a, pending.items) catch |err| switch (err) {
                error.Incomplete => {
                    var chunk: [4096]u8 = undefined;
                    const n = try socket.read(io, handle, &chunk);
                    if (n == 0) return;
                    try pending.appendSlice(a, chunk[0..n]);
                    continue;
                },
                else => return err,
            };
            var args: std.ArrayList([]const u8) = .empty;
            for (parsed.reply.array.?) |item| try args.append(a, try a.dupe(u8, item.bulk.?));
            pending.replaceRangeAssumeCapacity(0, parsed.len, &.{});
            const name = try std.ascii.allocUpperString(a, args.items[0]);
            if (std.mem.eql(u8, name, "DROP")) return;
            var reply: std.Io.Writer.Allocating = .init(a);
            if (std.mem.eql(u8, name, "AUTH")) {
                authed = std.mem.eql(u8, args.items[args.items.len - 1], "secret");
                try reply.writer.writeAll(if (authed) "+OK\r\n" else "-WRONGPASS invalid username-password pair\r\n");
            } else if (!authed) {
                try reply.writer.writeAll("-NOAUTH Authentication required.\r\n");
            } else try server.execute(&reply.writer, name, args.items[1..]);
            try socket.writeAll(io, handle, reply.written());
        }
    }

    fn execute(server: *MockRedisServer, w: *std.Io.Writer, name: []const u8, args: []const []const u8) !void {
        const a = server.arena.allocator();
        const eql = std.mem.eql;
        if (eql(u8, name, "PING")) {
            if (args.len == 1) try bulk(w, args[0]) else try w.writeAll("+PONG\r\n");
        } else if (eql(u8, name, "ECHO")) {
            try bulk(w, args[0]);
        } else if (eql(u8, name, "SELECT") or eql(u8, name, "FLUSHDB")) {
            if (eql(u8, name, "FLUSHDB")) {
                server.strings.clearRetainingCapacity();
                server.lists.clearRetainingCapacity();
                server.sorted.clearRetainingCapacity();
            }
            try w.writeAll("+OK\r\n");
        } else if (eql(u8, name, "SET")) {
            const exists = server.strings.contains(args[0]);
            for (args[2..]) |opt| {
                if ((std.ascii.eqlIgnoreCase(opt, "NX") and exists) or (std.ascii.eqlIgnoreCase(opt, "XX") and !exists)) return w.writeAll("$-1\r\n");
            }
            try server.strings.put(a, args[0], args[1]);
            try w.writeAll("+OK\r\n");
        } else if (eql(u8, name, "GET")) {
            if (server.lists.contains(args[0])) return w.writeAll("-WRONGTYPE Operation against a key holding the wrong kind of value\r\n");
            if (server.strings.get(args[0])) |v| try bulk(w, v) else try w.writeAll("$-1\r\n");
        } else if (eql(u8, name, "MGET")) {
            try w.print("*{d}\r\n", .{args.len});
            for (args) |key| if (server.strings.get(key)) |v| try bulk(w, v) else try w.writeAll("$-1\r\n");
        } else if (eql(u8, name, "DEL") or eql(u8, name, "EXISTS")) {
            var count: usize = 0;
            for (args) |key| {
                const found = if (eql(u8, name, "DEL")) server.strings.remove(key) or server.lists.remove(key) or server.sorted.remove(key) else server.strings.contains(key) or server.lists.contains(key) or server.sorted.contains(key);
                if (found) count += 1;
            }
            try w.print(":{d}\r\n", .{count});
        } else if (eql(u8, name, "INCR") or eql(u8, name, "INCRBY")) {
            const current = std.fmt.parseInt(i64, server.strings.get(args[0]) orelse "0", 10) catch return w.writeAll("-ERR value is not an integer or out of range\r\n");
            const by = if (args.len > 1) try std.fmt.parseInt(i64, args[1], 10) else 1;
            const next = current + by;
            try server.strings.put(a, args[0], try std.fmt.allocPrint(a, "{d}", .{next}));
            try w.print(":{d}\r\n", .{next});
        } else if (eql(u8, name, "LPUSH") or eql(u8, name, "RPUSH")) {
            const entry = try server.lists.getOrPut(a, args[0]);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            for (args[1..]) |item| {
                if (eql(u8, name, "LPUSH")) try entry.value_ptr.insert(a, 0, item) else try entry.value_ptr.append(a, item);
            }
            try w.print(":{d}\r\n", .{entry.value_ptr.items.len});
        } else if (eql(u8, name, "LPOP") or eql(u8, name, "RPOP")) {
            const entry = server.lists.getPtr(args[0]) orelse return w.writeAll("$-1\r\n");
            if (entry.items.len == 0) return w.writeAll("$-1\r\n");
            const item = if (eql(u8, name, "LPOP")) entry.orderedRemove(0) else entry.pop().?;
            try bulk(w, item);
        } else if (eql(u8, name, "LLEN")) {
            try w.print(":{d}\r\n", .{if (server.lists.get(args[0])) |l| l.items.len else 0});
        } else if (eql(u8, name, "LRANGE")) {
            const items = if (server.lists.get(args[0])) |l| l.items else &.{};
            const len: i64 = @intCast(items.len);
            var first = try std.fmt.parseInt(i64, args[1], 10);
            var stop_at = try std.fmt.parseInt(i64, args[2], 10);
            if (first < 0) first = @max(0, len + first);
            if (stop_at < 0) stop_at = len + stop_at;
            stop_at = @min(stop_at, len - 1);
            if (first > stop_at) return w.writeAll("*0\r\n");
            try w.print("*{d}\r\n", .{stop_at - first + 1});
            for (items[@intCast(first)..@intCast(stop_at + 1)]) |item| try bulk(w, item);
        } else if (eql(u8, name, "ZADD")) {
            const score = try std.fmt.parseInt(i64, args[1], 10);
            const entry = try server.sorted.getOrPut(a, args[0]);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            for (entry.value_ptr.items) |*item| if (eql(u8, item.member, args[2])) {
                item.score = score;
                return w.writeAll(":0\r\n");
            };
            try entry.value_ptr.append(a, .{ .score = score, .member = args[2] });
            try w.writeAll(":1\r\n");
        } else if (eql(u8, name, "ZCARD")) {
            try w.print(":{d}\r\n", .{if (server.sorted.get(args[0])) |items| items.items.len else 0});
        } else if (eql(u8, name, "ZREM")) {
            const entry = server.sorted.getPtr(args[0]) orelse return w.writeAll(":0\r\n");
            for (entry.items, 0..) |item, index| if (eql(u8, item.member, args[1])) {
                _ = entry.orderedRemove(index);
                return w.writeAll(":1\r\n");
            };
            try w.writeAll(":0\r\n");
        } else if (eql(u8, name, "ZRANGEBYSCORE")) {
            const entry = server.sorted.get(args[0]) orelse return w.writeAll("*0\r\n");
            const upper = try std.fmt.parseInt(i64, args[2], 10);
            var matches: std.ArrayList(SortedItem) = .empty;
            for (entry.items) |item| if (item.score <= upper) try matches.append(a, item);
            std.mem.sort(SortedItem, matches.items, {}, struct {
                fn less(_: void, left: SortedItem, right: SortedItem) bool {
                    return left.score < right.score;
                }
            }.less);
            const offset: usize = if (args.len >= 6) try std.fmt.parseInt(usize, args[4], 10) else 0;
            const count: usize = if (args.len >= 6) try std.fmt.parseInt(usize, args[5], 10) else matches.items.len;
            const selected = matches.items[@min(offset, matches.items.len)..@min(offset +| count, matches.items.len)];
            try w.print("*{d}\r\n", .{selected.len});
            for (selected) |item| try bulk(w, item.member);
        } else {
            try w.print("-ERR unknown command '{s}'\r\n", .{name});
        }
    }

    fn bulk(w: *std.Io.Writer, data: []const u8) !void {
        try w.print("${d}\r\n{s}\r\n", .{ data.len, data });
    }
};

fn withRedisPort(arena: std.mem.Allocator, server: *const MockRedisServer, source: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "port = {d}\n{s}", .{ server.port(), source });
}

test "e2e: Redis get, set, del, lpush, and lrange against a RESP server" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const server = try MockRedisServer.start(false);
    defer server.stop();
    const source = try withRedisPort(arena, server,
        \\require "redis"
        \\r = Redis.new(host: "127.0.0.1", port: port)
        \\p r.connected?
        \\p r.ping
        \\p r.set("name", "fola")
        \\p r.connected?
        \\p r.get("name")
        \\p r.get("missing")
        \\p r.set("name", "other", nx: true)
        \\p r.set(:count, 41)
        \\p r.incr("count")
        \\p r.mget("name", "count", "missing")
        \\p r.exists?("name")
        \\p r.del("name", "count", "missing")
        \\p r.get("name")
        \\p r.lpush("queue", "b")
        \\p r.lpush("queue", ["c", "d"])
        \\p r.rpush("queue", "a")
        \\p r.llen("queue")
        \\p r.lrange("queue", 0, -1)
        \\p r.lrange("queue", 1, 2)
        \\p r.call("ECHO", "raw")
        \\r.close
        \\p r.connected?
        \\p r.get("missing")
        \\r.close
        \\
    );
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\false
        \\"PONG"
        \\"OK"
        \\true
        \\"fola"
        \\nil
        \\false
        \\"OK"
        \\42
        \\["fola", "42", nil]
        \\true
        \\2
        \\nil
        \\1
        \\3
        \\4
        \\4
        \\["d", "c", "b", "a"]
        \\["c", "b"]
        \\"raw"
        \\false
        \\nil
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Fola::Jobs enqueues JSON jobs and a worker processes a selected Redis queue" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const server = try MockRedisServer.start(false);
    defer server.stop();
    const enqueue = try withRedisPort(arena, server,
        \\require "fola/jobs"
        \\Fola::Jobs.redis = Redis.new(host: "127.0.0.1", port: port)
        \\class RecordJob < Fola::Jobs::Base
        \\  queue_as :critical
        \\  def perform(name, count)
        \\    Fola::Jobs.redis.rpush("results", name + count.to_s)
        \\  end
        \\end
        \\p RecordJob.queue_name
        \\payload = RecordJob.perform_async("first", 1)
        \\p Fola::Jobs::Serializer.load(payload)["args"]
        \\RecordJob.perform_async("second", 2)
        \\p Fola::Jobs.redis.llen("fola:jobs:queue:critical")
        \\Fola::Jobs.redis.close
        \\
    );
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("\"critical\"\n[\"first\", 1]\n2\n", try evalPrinted(gpa, arena, enqueue, &buf));
    const worker_source = try withRedisPort(arena, server,
        \\require "fola/jobs"
        \\Fola::Jobs.redis = Redis.new(host: "127.0.0.1", port: port)
        \\class RecordJob < Fola::Jobs::Base
        \\  queue_as :critical
        \\  def perform(name, count)
        \\    Fola::Jobs.redis.rpush("results", name + count.to_s)
        \\  end
        \\end
        \\worker = Fola::Jobs::Worker.new(queues: [:critical])
        \\p worker.work_once
        \\p worker.work_once
        \\p worker.work_once
        \\p Fola::Jobs.redis.lrange("results", 0, -1)
        \\p Fola::Jobs.redis.llen("fola:jobs:queue:critical")
        \\
    );
    try std.testing.expectEqualStrings("true\ntrue\nfalse\n[\"first1\", \"second2\"]\n0\n", try evalPrinted(gpa, arena, worker_source, &buf));
}

test "e2e: Fola::Jobs schedules jobs and reports queue statistics" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const server = try MockRedisServer.start(false);
    defer server.stop();
    const source = try withRedisPort(arena, server,
        \\require "fola/jobs"
        \\Fola::Jobs.redis = Redis.new(host: "127.0.0.1", port: port)
        \\class ScheduledJob < Fola::Jobs::Base
        \\  def perform(value)
        \\    Fola::Jobs.redis.rpush("results", value)
        \\  end
        \\end
        \\ScheduledJob.perform_in(0.05, "later")
        \\ScheduledJob.perform_at(Time.now.to_f + 0.05, "at")
        \\ScheduledJob.perform_at(Time.now + 0.05, "time")
        \\p Fola::Jobs.stats["scheduled"]
        \\p Fola::Jobs::Worker.new.work_once
        \\sleep 0.1
        \\worker = Fola::Jobs::Worker.new
        \\p worker.work_once
        \\p worker.work_once
        \\p worker.work_once
        \\p Fola::Jobs.stats["processed"]
        \\p Fola::Jobs.stats["scheduled"]
        \\p Fola::Jobs.redis.lrange("results", 0, -1).sort
        \\
    );
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("3\nfalse\ntrue\ntrue\ntrue\n3\n0\n[\"at\", \"later\", \"time\"]\n", try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Fola::Jobs sends exhausted failures to dead list and renders dashboard" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const server = try MockRedisServer.start(false);
    defer server.stop();
    const source = try withRedisPort(arena, server,
        \\require "fola/jobs"
        \\Fola::Jobs.redis = Redis.new(host: "127.0.0.1", port: port)
        \\class FailingJob < Fola::Jobs::Base
        \\  retry_limit 0
        \\  def perform
        \\    raise "bad <job>"
        \\  end
        \\end
        \\FailingJob.perform_async
        \\p Fola::Jobs::Worker.new.work_once
        \\p Fola::Jobs.stats
        \\p Fola::Jobs::Serializer.load(Fola::Jobs.redis.lrange("fola:jobs:dead:default", 0, -1)[0])["last_error"]
        \\p Fola::Jobs.dashboard.include?("bad &lt;job&gt;")
        \\
    );
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("true\n{\"queued\"=>0, \"scheduled\"=>0, \"dead\"=>1, \"processed\"=>0, \"failed\"=>1}\n\"bad <job>\"\ntrue\n", try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Fola::Jobs retries a failed job after backoff" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const server = try MockRedisServer.start(false);
    defer server.stop();
    const source = try withRedisPort(arena, server,
        \\require "fola/jobs"
        \\Fola::Jobs.redis = Redis.new(host: "127.0.0.1", port: port)
        \\class RetryJob < Fola::Jobs::Base
        \\  retry_limit 1
        \\  def perform
        \\    if Fola::Jobs.redis.incr("attempts") == 1
        \\      raise "temporary"
        \\    end
        \\  end
        \\end
        \\RetryJob.perform_async
        \\worker = Fola::Jobs::Worker.new
        \\p worker.work_once
        \\p Fola::Jobs.stats["scheduled"]
        \\p worker.work_once
        \\sleep 1.1
        \\p worker.work_once
        \\p Fola::Jobs.stats["processed"]
        \\p Fola::Jobs.stats["failed"]
        \\p Fola::Jobs.stats["dead"]
        \\
    );
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("true\n1\nfalse\ntrue\n1\n1\n0\n", try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Redis authenticates from a redis:// URL and reconnects after a lost connection" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const server = try MockRedisServer.start(true);
    defer server.stop();
    const source = try withRedisPort(arena, server,
        \\r = Redis.new(url: "redis://:secret@127.0.0.1:" + port.to_s + "/1")
        \\p r.set("k", "v")
        \\p r.get("k")
        \\r.close
        \\
    );
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("\"OK\"\n\"v\"\n", try evalPrinted(gpa, arena, source, &buf));

    // A dropped connection raises Redis::ConnectionError and leaves the
    // client disconnected, so the next command would reconnect.
    var environment = try evalExpectError(gpa, arena, try withRedisPort(arena, server,
        \\r = Redis.new(port: port, password: "secret")
        \\r.get("k")
        \\r.call("DROP")
        \\
    ), &buf, error.RaisedException);
    defer environment.deinit();
    const exc = environment.pending_exception.object;
    try std.testing.expectEqualStrings("Redis::ConnectionError", exc.class.name);
    try std.testing.expectEqualStrings("Connection lost (EOF)", exc.ivars.get("@message").?.string);
}

test "e2e: Redis connection and command failures raise redis-rb's exception classes" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();

    // A port that was just released has nothing listening on it.
    const closed = try socket.listen(std.testing.io, socket.literalAddress("127.0.0.1", 0, null).?, 1);
    const closed_port = closed.address.getPort();
    socket.close(std.testing.io, closed.handle);

    // A raise leaves the client connected, and the mock serves one
    // connection at a time, so each case gets its own server.
    const Case = struct { body: []const u8, class_name: []const u8, message: []const u8 };
    const cases = [_]Case{
        .{
            .body = try std.fmt.allocPrint(arena, "port = 0\nRedis.new(port: {d}).get(\"k\")\n", .{closed_port}),
            .class_name = "Redis::CannotConnectError",
            .message = try std.fmt.allocPrint(arena, "Error connecting to Redis on 127.0.0.1:{d} (Errno::ECONNREFUSED)", .{closed_port}),
        },
        .{ .body = "Redis.new(port: port).get(\"k\")\n", .class_name = "Redis::CommandError", .message = "NOAUTH Authentication required." },
        .{ .body = "Redis.new(port: port, password: \"wrong\").get(\"k\")\n", .class_name = "Redis::CommandError", .message = "WRONGPASS invalid username-password pair" },
        .{ .body = "r = Redis.new(port: port, password: \"secret\")\nr.lpush(\"l\", \"x\")\nr.get(\"l\")\n", .class_name = "Redis::CommandError", .message = "WRONGTYPE Operation against a key holding the wrong kind of value" },
        .{ .body = "Redis.new(url: \"http://localhost\")\n", .class_name = "ArgumentError", .message = "invalid Redis URL - http://localhost" },
    };
    for (cases) |case| {
        const server = try MockRedisServer.start(true);
        defer server.stop();
        var buf: [16]u8 = undefined;
        var environment = try evalExpectError(gpa, arena, try withRedisPort(arena, server, case.body), &buf, error.RaisedException);
        defer environment.deinit();
        const exc = environment.pending_exception.object;
        try std.testing.expectEqualStrings(case.class_name, exc.class.name);
        try std.testing.expectEqualStrings(case.message, exc.ivars.get("@message").?.string);
        if (std.mem.startsWith(u8, case.class_name, "Redis::")) try std.testing.expect(classChainHas(exc.class, "StandardError"));
    }
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("true\ntrue\n", try evalPrinted(gpa, arena,
        \\p Redis::CannotConnectError.superclass == Redis::BaseConnectionError
        \\p Redis::CommandError.superclass == Redis::BaseError
        \\
    , &buf));
}

//------------------------------------------------------------------------------
// Thread and Mutex
//------------------------------------------------------------------------------

test "e2e: compound assignment, &:symbol blocks, and assigning outer locals from blocks" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("12\n8\n[\"1\", \"2\"]\n[0, 2, 4]\n6\n1\n1\n99\n", try evalPrinted(gpa, arena_state.allocator(),
        \\c = 1
        \\c += 3
        \\c *= 3
        \\p c
        \\class Counter
        \\  def initialize
        \\    @n = 5
        \\  end
        \\  def bump
        \\    @n += 3
        \\  end
        \\end
        \\p Counter.new.bump
        \\p [1, 2].map(&:to_s)
        \\p 3.times.map { |i| i * 2 }
        \\sum = 0
        \\[1, 2, 3].each { |i| sum += i }
        \\p sum
        \\x = 1
        \\[5].each { |x| x += 1 }
        \\p x
        \\def shadow
        \\  x = 99
        \\end
        \\y = shadow
        \\p x
        \\p y
        \\
    , &buf));
}

test "e2e: threads increment a shared counter under a mutex" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("true\n", try evalPrinted(gpa, arena_state.allocator(),
        \\mutex = Mutex.new
        \\count = 0
        \\threads = 10.times.map do
        \\  Thread.new do
        \\    mutex.synchronize { count += 1 }
        \\  end
        \\end
        \\threads.each(&:join)
        \\puts count == 10
        \\
    , &buf));
    // Enough threads and iterations that the scheduler hands the GIL on in
    // the middle of their loops.
    try std.testing.expectEqualStrings("20000\n", try evalPrinted(gpa, arena_state.allocator(),
        \\mutex = Mutex.new
        \\count = 0
        \\threads = 50.times.map do
        \\  Thread.new do
        \\    i = 0
        \\    while i < 400
        \\      mutex.synchronize { count += 1 }
        \\      i += 1
        \\    end
        \\  end
        \\end
        \\threads.each(&:join)
        \\p count
        \\
    , &buf));
}

test "e2e: Thread new, join, value, status, and kill" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\12
        \\true
        \\50
        \\false
        \\"sleep"
        \\false
        \\false
        \\true
        \\true
        \\1
        \\"worker"
        \\
    , try evalPrinted(gpa, arena_state.allocator(),
        \\p Thread.new(3, 4) { |a, b| a * b }.value
        \\t = Thread.new { 1 }
        \\p t.join == t
        \\def spawn_worker(n)
        \\  Thread.new { return n * 10 }
        \\end
        \\p spawn_worker(5).value
        \\p t.alive?
        \\sleeper = Thread.new { sleep 10 }
        \\Thread.pass while sleeper.status == "run"
        \\p sleeper.status
        \\sleeper.kill
        \\sleeper.join
        \\p sleeper.alive?
        \\p sleeper.status
        \\p Thread.current == Thread.main
        \\p Thread.list.include?(Thread.main)
        \\p Thread.list.size
        \\named = Thread.new { 1 }
        \\named.name = "worker"
        \\p named.name
        \\
    , &buf));
}

test "e2e: Thread scheduling preempts busy threads, and sleep, wakeup, and join time out" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("true\nnil\n:woke\n0\n[1, 2, 3]\n", try evalPrinted(gpa, arena_state.allocator(),
        \\flag = false
        \\spinner = Thread.new do
        \\  n = 0
        \\  n += 1 while !flag
        \\  n > 0
        \\end
        \\Thread.new { flag = true }
        \\p spinner.value
        \\sleeper = Thread.new { sleep; :woke }
        \\p sleeper.join(0.01)
        \\Thread.pass until sleeper.status == "sleep"
        \\sleeper.wakeup
        \\p sleeper.value
        \\p sleep(0.01)
        \\order = []
        \\m = Mutex.new
        \\a = Thread.new { m.synchronize { sleep 0.02; order << 1 } }
        \\Thread.pass until m.locked?
        \\b = Thread.new { m.synchronize { order << 2 } }
        \\order << 3 if b.join(0.001).nil?
        \\[a, b].each(&:join)
        \\p order.sort
        \\
    , &buf));
}

test "e2e: thread-local storage" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("[1, 2, [:x], true]\nnil\n:main\n[]\n", try evalPrinted(gpa, arena_state.allocator(),
        \\Thread.current[:x] = :main
        \\t = Thread.new do
        \\  Thread.current[:x] = 1
        \\  Thread.current.thread_variable_set(:y, 2)
        \\  [Thread.current[:x], Thread.current.thread_variable_get(:y), Thread.current.keys, Thread.current.key?(:x)]
        \\end
        \\p t.value
        \\p Thread.current.thread_variable_get(:y)
        \\p Thread.current["x"]
        \\Thread.current[:x] = nil
        \\p Thread.current.keys
        \\
    , &buf));
}

test "e2e: Mutex lock, unlock, try_lock, and ownership" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("false\ntrue\ntrue\nfalse\nfalse\nfalse\n:done\nfalse\ntrue\n", try evalPrinted(gpa, arena_state.allocator(),
        \\m = Mutex.new
        \\p m.locked?
        \\m.lock
        \\p m.locked?
        \\p m.owned?
        \\p m.try_lock
        \\p Thread.new { m.try_lock }.value
        \\m.unlock
        \\p m.locked?
        \\p m.synchronize { :done }
        \\# A thread that dies holding a mutex releases it.
        \\Thread.new { m.lock }.join
        \\p m.locked?
        \\p Thread::Mutex == Mutex
        \\
    , &buf));
}

test "e2e: Queue and SizedQueue preserve order and block producers and consumers" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("true\n2\n:a\n:b\ntrue\n[1, 2]\n1\n2\n", try evalPrinted(gpa, arena_state.allocator(),
        \\q = Queue.new
        \\p q.empty?
        \\q.push(:a)
        \\q.push(:b)
        \\p q.size
        \\p q.pop
        \\p q.pop
        \\p q.empty?
        \\s = SizedQueue.new(1)
        \\s.push(1)
        \\producer = Thread.new { s.push(2) }
        \\p [s.pop, s.pop]
        \\producer.join
        \\p s.max
        \\consumer = Thread.new { q.pop }
        \\q.push(2)
        \\p consumer.value
        \\
    , &buf));
}

test "e2e: ConditionVariable wait, signal, and broadcast" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("2\ntrue\ntrue\n", try evalPrinted(gpa, arena_state.allocator(),
        \\m = Mutex.new
        \\cv = ConditionVariable.new
        \\ready = Queue.new
        \\results = Queue.new
        \\workers = 2.times.map do |i|
        \\  Thread.new do
        \\    m.lock
        \\    ready.push(i)
        \\    cv.wait(m)
        \\    results.push(m.owned?)
        \\    m.unlock
        \\  end
        \\end
        \\2.times { ready.pop }
        \\cv.broadcast
        \\workers.each(&:join)
        \\p results.size
        \\p results.pop
        \\p results.pop
        \\
    , &buf));
}

test "e2e: Fiber resume and yield pass values in both directions" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("false\n[3, 4]\n18\n42\nfalse\n", try evalPrinted(gpa, arena_state.allocator(),
        \\fiber = Fiber.new do |a, b|
        \\  x = Fiber.yield(a, b)
        \\  Fiber.yield(x * 2)
        \\  42
        \\end
        \\p !fiber.alive?
        \\p fiber.resume(3, 4)
        \\p fiber.resume(9)
        \\p fiber.resume
        \\p fiber.alive?
        \\
    , &buf));
}

test "e2e: ConditionVariable signal wakes one waiter" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("true\n", try evalPrinted(gpa, arena_state.allocator(),
        \\m = Mutex.new
        \\cv = ConditionVariable.new
        \\worker = Thread.new do
        \\  m.lock
        \\  cv.wait(m)
        \\  owned = m.owned?
        \\  m.unlock
        \\  owned
        \\end
        \\Thread.pass until worker.status == "sleep"
        \\cv.signal
        \\p worker.value
        \\
    , &buf));
}

test "e2e: ConditionVariable wakes waiters in order, never takes its own signal, and ends on Thread#wakeup" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("[0, 1, 2]\nfalse\n:woken\n", try evalPrinted(gpa, arena_state.allocator(),
        \\m = Mutex.new
        \\cv = ConditionVariable.new
        \\go = Queue.new
        \\order = []
        \\ws = Array.new(3) do |i|
        \\  Thread.new do
        \\    m.synchronize do
        \\      go << i
        \\      cv.wait(m)
        \\      order << i
        \\    end
        \\  end
        \\end
        \\3.times { go.pop }
        \\Thread.pass until ws.all? { |t| t.stop? }
        \\3.times do |n|
        \\  m.synchronize { cv.signal }
        \\  Thread.pass until order.size == n + 1
        \\end
        \\ws.each { |t| t.join }
        \\p order
        \\ping = Thread.new do
        \\  m.synchronize do
        \\    go << :in
        \\    5.times { cv.wait(m); cv.signal }
        \\  end
        \\end
        \\go.pop
        \\Thread.pass until ping.stop?
        \\pong = Thread.new do
        \\  m.synchronize { 5.times { cv.signal; cv.wait(m) } }
        \\end
        \\ping.join
        \\pong.join
        \\p m.locked?
        \\sleeper = Thread.new { m.synchronize { go << :in; cv.wait(m) }; :woken }
        \\go.pop
        \\Thread.pass until sleeper.stop?
        \\sleeper.wakeup
        \\p sleeper.value
        \\
        \\
    , &buf));
}

test "e2e: Queue#<<, Array.new and File.join with a recursive array" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("[0, 2, 4]\n[7, 7]\n1\n:raised\n", try evalPrinted(gpa, arena_state.allocator(),
        \\p Array.new(3) { |i| i * 2 }
        \\p Array.new(2, 7)
        \\q = Queue.new
        \\Thread.new { q << 1 }
        \\p q.pop
        \\a = ["a"]
        \\a << a
        \\begin
        \\  File.join(a)
        \\rescue ArgumentError
        \\  p :raised
        \\end
        \\
    , &buf));
}

test "e2e: Fiber errors and thread identity" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("true\n1\n", try evalPrinted(gpa, arena_state.allocator(),
        \\f = Fiber.new { [Thread.current == Thread.main, Thread.list.size] }
        \\p f.resume[0]
        \\p Thread.list.size
        \\
    , &buf));
    const cases = [_]struct { source: []const u8, message: []const u8 }{
        .{ .source = "Fiber.yield\n", .message = "attempt to yield on a root fiber" },
        .{ .source = "f = Fiber.new { 1 }\nf.resume\nf.resume\n", .message = "dead fiber called" },
    };
    for (cases) |case| {
        var out: [16]u8 = undefined;
        var environment = try evalExpectError(gpa, arena_state.allocator(), case.source, &out, error.RaisedException);
        defer environment.deinit();
        const exc = environment.pending_exception.object;
        try std.testing.expectEqualStrings("FiberError", exc.class.name);
        try std.testing.expectEqualStrings(case.message, exc.ivars.get("@message").?.string);
    }
}

test "e2e: Queue nonblocking errors and suspended Fiber shutdown" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const cases = [_]struct { source: []const u8, class_name: []const u8, message: []const u8 }{
        .{ .source = "Queue.new.pop(true)\n", .class_name = "ThreadError", .message = "queue empty" },
        .{ .source = "q = SizedQueue.new(1)\nq.push(1)\nq.push(2, true)\n", .class_name = "ThreadError", .message = "queue full" },
        .{ .source = "SizedQueue.new(0)\n", .class_name = "ArgumentError", .message = "queue size must be positive" },
    };
    for (cases) |case| {
        var out: [16]u8 = undefined;
        var environment = try evalExpectError(gpa, arena_state.allocator(), case.source, &out, error.RaisedException);
        defer environment.deinit();
        const exc = environment.pending_exception.object;
        try std.testing.expectEqualStrings(case.class_name, exc.class.name);
        try std.testing.expectEqualStrings(case.message, exc.ivars.get("@message").?.string);
    }
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("1\n", try evalPrinted(gpa, arena_state.allocator(),
        \\Fiber.new { 1 }
        \\f = Fiber.new { Fiber.yield(1); 2 }
        \\p f.resume
        \\
    , &buf));
}

test "e2e: Thread and Mutex errors raise ThreadError, and join re-raises a thread's exception" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const cases = [_]struct { source: []const u8, class_name: []const u8, message: []const u8 }{
        .{ .source = "m = Mutex.new\nm.lock\nm.lock\n", .class_name = "ThreadError", .message = "deadlock; recursive locking" },
        .{ .source = "Mutex.new.unlock\n", .class_name = "ThreadError", .message = "Attempt to unlock a mutex which is not locked" },
        .{ .source = "m = Mutex.new\nThread.new { m.lock; sleep }\nThread.pass until m.locked?\nm.unlock\n", .class_name = "ThreadError", .message = "Attempt to unlock a mutex which is locked by another thread/fiber" },
        .{ .source = "Thread.current.join\n", .class_name = "ThreadError", .message = "Target thread must not be current thread" },
        .{ .source = "Thread.new\n", .class_name = "ThreadError", .message = "must be called with a block" },
        .{ .source = "t = Thread.new { raise \"boom\" }\nt.join\n", .class_name = "RuntimeError", .message = "boom" },
        .{ .source = "m = Mutex.new\nm.synchronize { raise \"inside\" }\n", .class_name = "RuntimeError", .message = "inside" },
    };
    for (cases) |case| {
        var buf: [16]u8 = undefined;
        var environment = try evalExpectError(gpa, arena_state.allocator(), case.source, &buf, error.RaisedException);
        defer environment.deinit();
        const exc = environment.pending_exception.object;
        try std.testing.expectEqualStrings(case.class_name, exc.class.name);
        try std.testing.expectEqualStrings(case.message, exc.ivars.get("@message").?.string);
    }
    var buf: [32]u8 = undefined;
    // `synchronize` releases the lock when its block raises.
    try std.testing.expectEqualStrings("false\ntrue\n", try evalPrinted(gpa, arena_state.allocator(),
        \\m = Mutex.new
        \\t = Thread.new { m.synchronize { raise "x" } }
        \\Thread.pass while t.alive?
        \\p m.locked?
        \\p t.status.nil?
        \\
    , &buf));
}

test "e2e: threads still running when the program ends are stopped" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("bye\n", try evalPrinted(gpa, arena_state.allocator(),
        \\m = Mutex.new
        \\m.lock
        \\Thread.new { sleep }
        \\Thread.new { m.lock }
        \\Thread.new do
        \\  spinning = true
        \\  spinning = true while spinning
        \\end
        \\puts "bye"
        \\
    , &buf));
}

/// FolaSpec DSL registration and runner.
pub const spec = @import("vm/spec.zig");

test "e2e: JS is unavailable outside the browser runtime" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'js'
        \\puts JS.available?
        \\puts JS::Error.superclass.name
        \\puts JS::Object.name
        \\begin
        \\  JS.global
        \\rescue NotImplementedError => e
        \\  puts e.message
        \\end
        \\begin
        \\  JS.eval("1")
        \\rescue NotImplementedError
        \\  puts "eval too"
        \\end
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "false\nStandardError\nJS::Object\nJavaScript is not available here: JS needs the browser runtime (fola build --target web)\neval too\n",
        try evalPrinted(gpa, runtime_arena.allocator(), source, &buf),
    );
}

// The built-in profiler (`require 'profile'`). Each test resets it, since
// its results are process-wide.
test "e2e: Profile counts calls of methods and blocks" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    defer profiler.reset();
    const source =
        \\require 'profile'
        \\class Point
        \\  def initialize(x)
        \\    @x = x
        \\  end
        \\  def self.make(x)
        \\    Point.new(x)
        \\  end
        \\end
        \\def fib(n)
        \\  n < 2 ? n : fib(n - 1) + fib(n - 2)
        \\end
        \\puts Profile.running?
        \\p Profile.result
        \\puts Profile.start
        \\puts Profile.start
        \\puts Profile.running?
        \\fib(10)
        \\3.times { |i| Point.make(i) }
        \\puts Profile.stop
        \\puts Profile.stop
        \\fib(5)
        \\r = Profile.result
        \\r[:functions].each { |f| puts f[:name] + " " + f[:calls].to_s }
        \\puts r[:objects]["Point"]
        \\puts r[:running]
        \\puts r[:functions][0][:total_ms] >= r[:functions][1][:total_ms]
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\false
        \\nil
        \\true
        \\false
        \\true
        \\true
        \\false
        \\<main> 1
        \\Object#fib 177
        \\block ((eval):19) 3
        \\Point.make 3
        \\Point#initialize 3
        \\3
        \\false
        \\true
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Profile.print_report names the hottest function and allocations" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    defer profiler.reset();
    // Allocations are only seen through the runtime allocator, so track the
    // arena the way `fola run` tracks its heap.
    var tracking: profiler.TrackingAllocator = .{ .child = runtime_arena.allocator() };
    const source =
        \\require 'profile'
        \\def busy(n)
        \\  total = 0
        \\  i = 0
        \\  while i < n
        \\    total += i * i
        \\    i += 1
        \\  end
        \\  total
        \\end
        \\def idle
        \\  1
        \\end
        \\Profile.profile(interval: 0.0001) do
        \\  idle
        \\  busy(20000)
        \\  [1, 2, 3].map { |x| "s" + x.to_s }
        \\end
        \\puts Profile.running?
        \\Profile.print_report(limit: 3)
        \\r = Profile.result
        \\puts r[:samples] > 0
        \\puts r[:allocations][:count] > 0
        \\puts r[:stacks]["<main>;block ((eval):15);Object#busy"] > 0
        \\
    ;
    var buf: [4096]u8 = undefined;
    const out = try evalPrinted(gpa, tracking.allocator(), source, &buf);
    try std.testing.expect(std.mem.startsWith(u8, out, "false\nFola profile: "));
    // `busy` is the hottest function: first in the CPU table and on top of
    // the hotspot list.
    const cpu = std.mem.indexOf(u8, out, "CPU (by self time)\n").?;
    const first_row_end = std.mem.indexOfScalarPos(u8, out, cpu + "CPU (by self time)\n".len, '\n').?;
    const second_row_end = std.mem.indexOfScalarPos(u8, out, first_row_end + 1, '\n').?;
    try std.testing.expect(std.mem.endsWith(u8, out[first_row_end + 1 .. second_row_end], "  Object#busy"));
    // `busy` is also the top hotspot.
    try std.testing.expect(std.mem.indexOf(u8, out, "Hotspots (>= 5.0% of the time in their own code)\n   1. Object#busy: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Hottest stacks (by samples)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Allocations: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Objects allocated (by type)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "  Array (block ((eval):15): 2)\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, out, "true\ntrue\ntrue\n"));
}

test "e2e: Profile.profile stops when its block raises, and rejects bad options" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    defer profiler.reset();
    const source =
        \\require 'profile'
        \\begin
        \\  Profile.profile { raise "boom" }
        \\rescue => e
        \\  puts e.message
        \\end
        \\puts Profile.running?
        \\begin
        \\  Profile.start(interval: 0)
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\begin
        \\  Profile.report(limit: 0)
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\Profile.reset
        \\puts Profile.report
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\boom
        \\false
        \\interval must be a positive number of seconds
        \\limit must be a positive Integer
        \\No profile data: call Profile.start first.
        \\
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Profile finds hotspots, exports flame graph stacks and reports allocations by type" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    defer profiler.reset();
    const source =
        \\require 'profile'
        \\class Point
        \\  def initialize(x)
        \\    @x = x
        \\  end
        \\end
        \\def busy(n)
        \\  i = 0
        \\  i += 1 while i < n
        \\  i
        \\end
        \\def build
        \\  3.times { |i| Point.new(i) }
        \\end
        \\p Profile.hotspots
        \\p Profile.flamegraph
        \\Profile.profile(interval: 0.0001) do
        \\  busy(30000)
        \\  build
        \\end
        \\hot = Profile.hotspots(limit: 1, threshold: 0.2)
        \\puts hot.length
        \\puts hot[0][:name]
        \\puts hot[0][:self_percent] >= 20
        \\puts Profile.hotspots(threshold: 1).length
        \\folded = Profile.flamegraph
        \\puts folded.end_with?("\n")
        \\puts folded.split("\n").all? { |l| l.start_with?("<main>") }
        \\puts folded.split("\n").all? { |l| l.split(" ").last.to_i > 0 }
        \\puts folded.include?("<main>;block ((eval):18);Object#busy ")
        \\puts Profile.report(format: :collapsed) == folded
        \\types = Profile.result[:types]
        \\puts types["Point"][:count]
        \\puts types["Point"][:bytes] > 0
        \\html = Profile.report(format: :html, limit: 5)
        \\puts html.start_with?("<!doctype html>")
        \\puts html.include?("<svg class=\"flame\"")
        \\puts html.include?("Object#busy")
        \\begin
        \\  Profile.report(format: :pdf)
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\begin
        \\  Profile.hotspots(threshold: 2)
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\nil
        \\nil
        \\1
        \\Object#busy
        \\true
        \\0
        \\true
        \\true
        \\true
        \\true
        \\true
        \\3
        \\true
        \\true
        \\true
        \\true
        \\format must be :text, :html or :collapsed
        \\threshold must be between 0 and 1
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::Web.parse builds a Rack-like env from request bytes" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts require('fola/web')
        \\puts require('fola/web')
        \\raw = "POST /users/7?debug=1 HTTP/1.1\r\nHost: example.com:8080\r\nContent-Type: application/x-www-form-urlencoded\r\nTransfer-Encoding: chunked\r\nCookie: a=1\r\nCookie: b=2\r\nAccept: text/html\r\nAccept: */*\r\nX_Spoofed: 1\r\n\r\n4\r\nname\r\n4\r\n=Ada\r\n0\r\n\r\nGET / HTTP/1.1\r\n"
        \\env = Fola::Web.parse(raw, {"REMOTE_ADDR" => "10.1.1.1", "SERVER_NAME" => "default"})
        \\%w[REQUEST_METHOD SCRIPT_NAME PATH_INFO QUERY_STRING SERVER_NAME SERVER_PORT SERVER_PROTOCOL CONTENT_TYPE CONTENT_LENGTH HTTP_COOKIE HTTP_ACCEPT REMOTE_ADDR fola.input fola.url_scheme].each { |k| puts k + "=" + env[k] }
        \\p env.key?("HTTP_X_SPOOFED"), env.key?("HTTP_TRANSFER_ENCODING"), env["fola.keep_alive"]
        \\p raw[env["fola.request_length"], raw.bytesize] == "GET / HTTP/1.1\r\n"
        \\p Fola::Web.parse("GET / HTTP/1.1\r\nHost: x\r\n")
        \\p Fola::Web.parse("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nab")
        \\abs = Fola::Web.parse("GET https://secure.test/a?b=1 HTTP/1.1\r\nHost: other\r\nConnection: close\r\n\r\n")
        \\p abs["SERVER_NAME"], abs["SERVER_PORT"], abs["fola.url_scheme"], abs["PATH_INFO"], abs["fola.keep_alive"]
        \\old = Fola::Web.parse("GET /old HTTP/1.0\n\n")
        \\p old["SERVER_NAME"], old["SERVER_PORT"], old["SERVER_PROTOCOL"], old["fola.keep_alive"]
        \\
    ;
    var buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\true
        \\false
        \\REQUEST_METHOD=POST
        \\SCRIPT_NAME=
        \\PATH_INFO=/users/7
        \\QUERY_STRING=debug=1
        \\SERVER_NAME=example.com
        \\SERVER_PORT=8080
        \\SERVER_PROTOCOL=HTTP/1.1
        \\CONTENT_TYPE=application/x-www-form-urlencoded
        \\CONTENT_LENGTH=8
        \\HTTP_COOKIE=a=1; b=2
        \\HTTP_ACCEPT=text/html, */*
        \\REMOTE_ADDR=10.1.1.1
        \\fola.input=name=Ada
        \\fola.url_scheme=http
        \\false
        \\false
        \\true
        \\true
        \\nil
        \\nil
        \\"secure.test"
        \\"443"
        \\"https"
        \\"/a"
        \\false
        \\"localhost"
        \\"80"
        \\"HTTP/1.0"
        \\false
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::Web::Request reads method, path, params, cookies, and headers" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/web'
        \\body = "user[name]=Ada+Lovelace&user[langs][]=en&user[langs][]=fr&id=9"
        \\raw = "PUT /accounts/7?id=1&page=2&tags[]=x HTTP/1.1\r\nHost: shop.test\r\nContent-Type: application/x-www-form-urlencoded; charset=utf-8\r\nContent-Length: " + body.bytesize.to_s + "\r\nCookie: sid=a%20b; theme=\"dark\"; sid=ignored\r\nUser-Agent: curl/8\r\nReferer: /home\r\nX-Requested-With: XMLHttpRequest\r\nX-Forwarded-Proto: https\r\n\r\n" + body
        \\req = Fola::Web::Request.parse(raw, {"REMOTE_ADDR" => "127.0.0.1"})
        \\p req
        \\p req.request_method, req.put?, req.get?, req.post?
        \\p req.path, req.fullpath, req.query_string, req.script_name, req.path_info
        \\p req.scheme, req.ssl?, req.host, req.port, req.host_with_port, req.base_url, req.url
        \\p req.content_type, req.media_type, req.content_length, req.form_data?
        \\p req.GET
        \\p req.POST
        \\p req.params["id"], req[:page], req[:user]["langs"], req[:missing]
        \\p req.cookies
        \\p req.user_agent, req.referer, req.xhr?, req.ip, req.keep_alive?
        \\p req.header("user-agent"), req.get_header("HTTP_REFERER"), req.has_header?("HTTP_COOKIE")
        \\p req.headers["Content-Length"], req.headers["X-Forwarded-Proto"]
        \\req.script_name = "/api"
        \\req.set_header("fola.user", "ada")
        \\p req.path, req.env["fola.user"], req.delete_header("fola.user"), req.has_header?("fola.user")
        \\get = Fola::Web::Request.new(Fola::Web.env_for("/search?q=zig+lang&n"))
        \\p get.params, get.form_data?, get.POST, get.body, get.content_length, get.media_type, get.host, get.port
        \\post = Fola::Web::Request.new(Fola::Web.env_for("http://localhost:3000/login", method: "post", params: {user: {name: "a b", roles: ["x", "y"]}}))
        \\p post.post?, post.body, post.params, post.url
        \\raw_body = Fola::Web::Request.new(Fola::Web.env_for("/upload", method: :put, input: "{\"a\":1}", content_type: "application/json", headers: {"X-Token" => "t0k"}))
        \\puts raw_body.body
        \\p raw_body.content_length, raw_body.POST, raw_body.header("X-Token")
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\#<Fola::Web::Request PUT /accounts/7?id=1&page=2&tags[]=x>
        \\"PUT"
        \\true
        \\false
        \\false
        \\"/accounts/7"
        \\"/accounts/7?id=1&page=2&tags[]=x"
        \\"id=1&page=2&tags[]=x"
        \\""
        \\"/accounts/7"
        \\"https"
        \\true
        \\"shop.test"
        \\443
        \\"shop.test"
        \\"https://shop.test"
        \\"https://shop.test/accounts/7?id=1&page=2&tags[]=x"
        \\"application/x-www-form-urlencoded; charset=utf-8"
        \\"application/x-www-form-urlencoded"
        \\62
        \\true
        \\{"id"=>"1", "page"=>"2", "tags"=>["x"]}
        \\{"user"=>{"name"=>"Ada Lovelace", "langs"=>["en", "fr"]}, "id"=>"9"}
        \\"9"
        \\"2"
        \\["en", "fr"]
        \\nil
        \\{"sid"=>"a b", "theme"=>"dark"}
        \\"curl/8"
        \\"/home"
        \\true
        \\"127.0.0.1"
        \\true
        \\"curl/8"
        \\"/home"
        \\true
        \\"62"
        \\"https"
        \\"/api/accounts/7"
        \\"ada"
        \\"ada"
        \\false
        \\{"q"=>"zig lang", "n"=>nil}
        \\false
        \\{}
        \\""
        \\nil
        \\nil
        \\"example.org"
        \\80
        \\true
        \\"user[name]=a+b&user[roles][]=x&user[roles][]=y"
        \\{"user"=>{"name"=>"a b", "roles"=>["x", "y"]}}
        \\"http://localhost:3000/login"
        \\{"a":1}
        \\7
        \\{}
        \\"t0k"
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::Web::Response builds, finishes, and serializes responses" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/web'
        \\res = Fola::Web::Response.new("Hello", 200, {"Content-Type" => "text/plain"})
        \\res.write(", ")
        \\res.write("world")
        \\res["X-Frame-Options"] = "DENY"
        \\res.set_cookie("sid", "a b")
        \\res.set_cookie("theme", {value: "dark", path: "/", max_age: 60, secure: true, http_only: true, same_site: "Lax"})
        \\p res, res.status, res.ok?, res.successful?, res.content_type, res["content-type"], res.has_header?("X-FRAME-OPTIONS")
        \\p res.body
        \\p res.finish
        \\p res.content_length
        \\puts res.to_http.gsub("\r\n", "\n")
        \\puts Fola::Web::Response.new("abc").to_http(true).inspect
        \\gone = Fola::Web::Response.new
        \\gone.redirect("/login")
        \\p gone.status, gone.location, gone.redirect?, gone.redirection?, gone.finish
        \\moved = Fola::Web::Response.new
        \\moved.redirect("/new", 301)
        \\moved.delete_cookie("sid", {path: "/"})
        \\p moved.status, moved["set-cookie"]
        \\empty = Fola::Web::Response.new("ignored", 204, {"content-type" => "text/plain"})
        \\p empty.empty?, empty.finish
        \\err = Fola::Web::Response.new(["a", "b"], 503)
        \\err.status = 404
        \\err.body = "missing"
        \\err.content_type = "text/html"
        \\p err.not_found?, err.client_error?, err.server_error?, err.delete_header("content-type"), err.finish
        \\chunks = []
        \\Fola::Web::Response.new(["x", "y"]).each { |c| chunks << c }
        \\p chunks
        \\p Fola::Web::Response.new { |r| r.write("built") }.body
        \\puts Fola::Web.serialize([201, {"location" => "/items/1", "set-cookie" => ["a=1", "b=2"], "x-multi" => "1\n2"}, ["made"]]).gsub("\r\n", "\n")
        \\puts Fola::Web.serialize([200, {}, "plain"], true).inspect
        \\p Fola::Web.status_message(418), Fola::Web.status_message(299)
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\#<Fola::Web::Response 200 OK>
        \\200
        \\true
        \\true
        \\"text/plain"
        \\"text/plain"
        \\true
        \\["Hello", ", ", "world"]
        \\[200, {"content-type"=>"text/plain", "x-frame-options"=>"DENY", "set-cookie"=>["sid=a+b", "theme=dark; path=/; max-age=60; samesite=Lax; secure; httponly"], "content-length"=>"12"}, ["Hello", ", ", "world"]]
        \\12
        \\HTTP/1.1 200 OK
        \\content-type: text/plain
        \\x-frame-options: DENY
        \\set-cookie: sid=a+b
        \\set-cookie: theme=dark; path=/; max-age=60; samesite=Lax; secure; httponly
        \\content-length: 12
        \\
        \\Hello, world
        \\"HTTP/1.1 200 OK\r\ncontent-length: 3\r\n\r\n"
        \\302
        \\"/login"
        \\true
        \\true
        \\[302, {"location"=>"/login", "content-length"=>"0"}, []]
        \\301
        \\"sid=; path=/; max-age=0; expires=Thu, 01 Jan 1970 00:00:00 GMT"
        \\true
        \\[204, {}, []]
        \\true
        \\true
        \\false
        \\"text/html"
        \\[404, {"content-length"=>"7"}, ["missing"]]
        \\["x", "y"]
        \\["built"]
        \\HTTP/1.1 201 Created
        \\location: /items/1
        \\set-cookie: a=1
        \\set-cookie: b=2
        \\x-multi: 1
        \\x-multi: 2
        \\Content-Length: 4
        \\
        \\made
        \\"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n"
        \\"I'm a teapot"
        \\nil
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::Web::Builder wraps an app in middleware" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/web'
        \\class Timing
        \\  def initialize(app, label)
        \\    @app = app
        \\    @label = label
        \\  end
        \\  def call(env)
        \\    env["trace"] = (env["trace"] || "") + ">" + @label
        \\    response = @app.call(env)
        \\    response[1]["x-trace"] = env["trace"] + "<" + @label
        \\    response
        \\  end
        \\end
        \\class Shout
        \\  def initialize(app)
        \\    @app = app
        \\  end
        \\  def call(env)
        \\    response = @app.call(env)
        \\    [response[0], response[1], response[2].map { |chunk| chunk.upcase }]
        \\  end
        \\end
        \\class Greeter
        \\  def call(env)
        \\    req = Fola::Web::Request.new(env)
        \\    Fola::Web::Response.new("hello " + req.params["name"] + " " + (env["trace"] || ""), 200, {"content-type" => "text/plain"}).finish
        \\  end
        \\end
        \\class ClassApp
        \\  def self.call(env)
        \\    [200, {}, ["class " + env["PATH_INFO"]]]
        \\  end
        \\end
        \\app = Fola::Web::Builder.new do |b|
        \\  b.use Timing, "outer"
        \\  b.use Shout
        \\  b.use Timing, "inner"
        \\  b.run Greeter.new
        \\end
        \\p app, app.middleware.size, app.middleware[1] == Shout
        \\p app.call(Fola::Web.env_for("/?name=ada"))
        \\p app.to_app.equal?(app.to_app), app.to_app.class == Timing
        \\blocky = Fola::Web::Builder.new.use(Shout).run { |env| [200, {}, ["block " + env["REQUEST_METHOD"]]] }
        \\p Fola::Web.call(blocky, Fola::Web.env_for("/", method: "DELETE"))
        \\p Fola::Web.call(ClassApp, Fola::Web.env_for("/k"))
        \\p Fola::Web.call(Greeter.new.method(:call), Fola::Web.env_for("/?name=m"))
        \\p Fola::Web.call(Fola::Web::Builder.new(ClassApp), Fola::Web.env_for("/wrapped"))
        \\outer = Fola::Web::Builder.new
        \\outer.use Timing, "o"
        \\outer.run app
        \\p outer.call(Fola::Web.env_for("/?name=nest"))[1]["x-trace"]
        \\p Fola::Web.call(Fola::Web::Builder.new.run { |env| Fola::Web::Response.new("as object", 201) }, {})
        \\p Fola::Web.call(Fola::Web::Builder.new.run { |env| [200, {}, "string body"] }, {})
        \\
    ;
    var buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\#<Fola::Web::Builder middleware=3>
        \\3
        \\true
        \\[200, {"content-type"=>"text/plain", "content-length"=>"22", "x-trace"=>">outer>inner<outer"}, ["HELLO ADA >OUTER>INNER"]]
        \\true
        \\true
        \\[200, {}, ["BLOCK DELETE"]]
        \\[200, {}, ["class /k"]]
        \\[200, {"content-type"=>"text/plain", "content-length"=>"8"}, ["hello m "]]
        \\[200, {}, ["class /wrapped"]]
        \\">o>outer>inner<o"
        \\[201, {"content-length"=>"9"}, ["as object"]]
        \\[200, {}, ["string body"]]
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::Web errors for malformed requests, bad apps, and conflicting params" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/web'
        \\p Fola::Web::ParseError.superclass == Fola::Web::Error, Fola::Web::Error.superclass == StandardError
        \\[
        \\  "GET / HTTP/2.0\r\nHost: x\r\n\r\n",
        \\  "GET / HTTP/1.1\r\n\r\n",
        \\  "GET / HTTP/1.1\r\nHost : x\r\n\r\n",
        \\  "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n",
        \\  "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip\r\n\r\n",
        \\  "GET /" + "a" * 70000 + " HTTP/1.1\r\n",
        \\].each do |raw|
        \\  begin
        \\    Fola::Web.parse(raw)
        \\  rescue Fola::Web::ParseError => e
        \\    puts e.status.to_s + " " + e.message
        \\  end
        \\end
        \\begin
        \\  Fola::Web::Request.parse("GET / HTTP/1.1\r\nHost: x\r\n")
        \\rescue Fola::Web::Error => e
        \\  puts e.status.to_s + " " + e.message
        \\end
        \\begin
        \\  Fola::Web.parse_query("a=1&a[b]=2")
        \\rescue Fola::Web::ParseError => e
        \\  puts e.message
        \\end
        \\begin
        \\  Fola::Web.parse_query("a[]=1&a[b]=2")
        \\rescue Fola::Web::ParseError => e
        \\  puts e.message
        \\end
        \\class NoCall
        \\end
        \\class Bad
        \\  def initialize(result)
        \\    @result = result
        \\  end
        \\  def call(env)
        \\    @result
        \\  end
        \\end
        \\[[NoCall.new], [Bad.new("nope")], [Bad.new([200, {}])], [Bad.new(["200", {}, []])], [Bad.new([42, {}, []])], [Bad.new([200, [], []])], [Bad.new([200, {}, [1]])], [Bad.new([200, {}, nil])]].each do |args|
        \\  begin
        \\    Fola::Web.call(args[0], {})
        \\  rescue Fola::Web::Error => e
        \\    puts "Fola::Web::Error: " + e.message
        \\  rescue TypeError => e
        \\    puts "TypeError: " + e.message
        \\  end
        \\end
        \\begin
        \\  Fola::Web::Builder.new.use(Bad).call({})
        \\rescue Fola::Web::Error => e
        \\  puts e.message
        \\end
        \\begin
        \\  Fola::Web::Builder.new.use("Bad")
        \\rescue TypeError => e
        \\  puts e.message
        \\end
        \\begin
        \\  Fola::Web::Response.new("x", 99)
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\begin
        \\  Fola::Web::Response.new["x-bad"] = "a\r\nb: c"
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\begin
        \\  Fola::Web.serialize([200, {"x" => "ok\r"}, []])
        \\rescue Fola::Web::Error => e
        \\  puts e.message
        \\end
        \\
    ;
    var buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\true
        \\true
        \\505 unsupported HTTP version
        \\400 HTTP/1.1 request needs exactly one Host header
        \\400 invalid header field
        \\400 both Transfer-Encoding and Content-Length
        \\501 unsupported Transfer-Encoding
        \\431 request header fields too large
        \\400 incomplete request
        \\expected Hash (got String) for param `a[b]'
        \\expected Hash (got Array) for param `a[b]'
        \\TypeError: app must respond to call (got NoCall)
        \\Fola::Web::Error: app must return [status, headers, body] (got String)
        \\Fola::Web::Error: app must return [status, headers, body] (got Array)
        \\Fola::Web::Error: response status must be an Integer (got String)
        \\Fola::Web::Error: invalid response status 42
        \\Fola::Web::Error: response headers must be a Hash (got Array)
        \\Fola::Web::Error: response body chunks must be Strings (got Integer)
        \\Fola::Web::Error: response body must be a String or an Array of Strings (got NilClass)
        \\missing run statement
        \\middleware must be a class
        \\invalid status 99
        \\invalid header field: x-bad
        \\invalid response header field
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: a top-level get route answers GET / with Hello, World!" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/web'
        \\get "/" do
        \\  "Hello, World!"
        \\end
        \\post("/echo") { request.body }
        \\p Fola::Web.app
        \\response = Fola::Web.call(Fola::Web.app, Fola::Web.env_for("/"))
        \\p response
        \\puts response[2].join
        \\p Fola::Web.call(Fola::Web.app, Fola::Web.env_for("/echo", method: "POST", input: "ping"))[2]
        \\puts Fola::Web.serialize(Fola::Web.app.call(Fola::Web.parse("GET / HTTP/1.1\r\nHost: x\r\n\r\n"))).gsub("\r\n", "\n")
        \\
    ;
    var buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\#<Fola::Web::Router routes=2 middleware=0>
        \\[200, {"content-type"=>"text/html; charset=utf-8", "content-length"=>"13"}, ["Hello, World!"]]
        \\Hello, World!
        \\["ping"]
        \\HTTP/1.1 200 OK
        \\content-type: text/html; charset=utf-8
        \\content-length: 13
        \\
        \\Hello, World!
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::Web::Router matches verbs and patterns, extracts params, and builds responses" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/web'
        \\app = Fola::Web::Router.new do
        \\  get "/" do
        \\    "home"
        \\  end
        \\  get "/users/:id" do |id|
        \\    halt 404, "no user " + id unless id == "7"
        \\    "user " + params["id"] + " page " + params["page"].to_s
        \\  end
        \\  get "/users/:user_id/posts/:slug.:format" do |user_id, slug, format|
        \\    content_type :json
        \\    "{\"user\":" + user_id + ",\"slug\":\"" + slug + "\",\"format\":\"" + format + "\"}"
        \\  end
        \\  get("/files/*path") { |path| params["path"] }
        \\  get("/any/*") { params["splat"].join("|") + " " + params["splat"].size.to_s }
        \\  post "/users" do
        \\    status 201
        \\    headers "location" => "/users/8"
        \\    "created " + params["name"]
        \\  end
        \\  route ["PUT", :patch], "/users/:id" do
        \\    request.request_method + " " + params["id"]
        \\  end
        \\  delete("/users/:id") { 204 }
        \\  get("/pair") { [202, "accepted"] }
        \\  get("/triple") { [200, {"x-raw" => "1"}, ["raw"]] }
        \\  get("/object") { Fola::Web::Response.new("obj", 203) }
        \\  get("/early") do
        \\    return "returned early"
        \\    "not reached"
        \\  end
        \\  get("/redirect") { redirect "/login", 301 }
        \\  get("/halt3") { halt 401, {"www-authenticate" => "Basic"}, "who?" }
        \\  get("/self") { p self; p response; env["fola.route"] }
        \\end
        \\p app
        \\p app.routes
        \\[
        \\  "/", "/users/7?page=2", "/users/8", "/users/7/posts/hello%20world.json", "/files/a/b%2Fc.txt", "/any/x/y",
        \\  "/pair", "/triple", "/object", "/early", "/redirect", "/halt3", "/self",
        \\].each { |path| p Fola::Web.call(app, Fola::Web.env_for(path)) }
        \\p Fola::Web.call(app, Fola::Web.env_for("/users", method: "POST", params: {name: "ada"}))
        \\p Fola::Web.call(app, Fola::Web.env_for("/users/3", method: :put))
        \\p Fola::Web.call(app, Fola::Web.env_for("/users/3", method: :patch))
        \\p Fola::Web.call(app, Fola::Web.env_for("/users/3", method: :delete))
        \\head = Fola::Web.call(app, Fola::Web.env_for("/", method: "HEAD"))
        \\p head
        \\puts Fola::Web.serialize(head, true).inspect
        \\p Fola::Web.call(app, Fola::Web.env_for("/users/3", method: "OPTIONS"))
        \\p Fola::Web.call(app, Fola::Web.env_for("/missing"))
        \\app.not_found { "lost: " + request.path }
        \\p Fola::Web.call(app, Fola::Web.env_for("/missing"))
        \\r = Fola::Web::Router.new { |router| router.get("/arg") { "block arg" } }
        \\p r.call(Fola::Web.env_for("/arg"))[2]
        \\
    ;
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\#<Fola::Web::Router routes=16 middleware=0>
        \\["GET /", "GET /users/:id", "GET /users/:user_id/posts/:slug.:format", "GET /files/*path", "GET /any/*", "POST /users", "PUT /users/:id", "PATCH /users/:id", "DELETE /users/:id", "GET /pair", "GET /triple", "GET /object", "GET /early", "GET /redirect", "GET /halt3", "GET /self"]
        \\[200, {"content-type"=>"text/html; charset=utf-8", "content-length"=>"4"}, ["home"]]
        \\[200, {"content-type"=>"text/html; charset=utf-8", "content-length"=>"13"}, ["user 7 page 2"]]
        \\[404, {"content-type"=>"text/html; charset=utf-8", "content-length"=>"9"}, ["no user 8"]]
        \\[200, {"content-type"=>"application/json", "content-length"=>"47"}, ["{"user":7,"slug":"hello world","format":"json"}"]]
        \\[200, {"content-type"=>"text/html; charset=utf-8", "content-length"=>"9"}, ["a/b/c.txt"]]
        \\[200, {"content-type"=>"text/html; charset=utf-8", "content-length"=>"5"}, ["x/y 1"]]
        \\[202, {"content-type"=>"text/html; charset=utf-8", "content-length"=>"8"}, ["accepted"]]
        \\[200, {"x-raw"=>"1"}, ["raw"]]
        \\[203, {"content-length"=>"3"}, ["obj"]]
        \\[200, {"content-type"=>"text/html; charset=utf-8", "content-length"=>"14"}, ["returned early"]]
        \\[301, {"location"=>"/login", "content-length"=>"0"}, []]
        \\[401, {"www-authenticate"=>"Basic", "content-type"=>"text/html; charset=utf-8", "content-length"=>"4"}, ["who?"]]
        \\#<Fola::Web::Context GET /self>
        \\#<Fola::Web::Response 200 OK>
        \\[200, {"content-type"=>"text/html; charset=utf-8", "content-length"=>"5"}, ["/self"]]
        \\[201, {"location"=>"/users/8", "content-type"=>"text/html; charset=utf-8", "content-length"=>"11"}, ["created ada"]]
        \\[200, {"content-type"=>"text/html; charset=utf-8", "content-length"=>"5"}, ["PUT 3"]]
        \\[200, {"content-type"=>"text/html; charset=utf-8", "content-length"=>"7"}, ["PATCH 3"]]
        \\[204, {}, []]
        \\[200, {"content-type"=>"text/html; charset=utf-8", "content-length"=>"4"}, ["home"]]
        \\"HTTP/1.1 200 OK\r\ncontent-type: text/html; charset=utf-8\r\ncontent-length: 4\r\n\r\n"
        \\[405, {"content-type"=>"text/plain; charset=utf-8", "allow"=>"GET, PUT, PATCH, DELETE", "content-length"=>"18"}, ["Method Not Allowed"]]
        \\[404, {"content-type"=>"text/plain; charset=utf-8", "content-length"=>"9"}, ["Not Found"]]
        \\[404, {"content-type"=>"text/html; charset=utf-8", "content-length"=>"14"}, ["lost: /missing"]]
        \\["block arg"]
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::Web::Router runs its middleware chain and rejects bad routes" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/web'
        \\class Trace
        \\  def initialize(app, label)
        \\    @app = app
        \\    @label = label
        \\  end
        \\  def call(env)
        \\    env["trace"] = (env["trace"] || "") + ">" + @label
        \\    response = @app.call(env)
        \\    response[1]["x-trace"] = env["trace"] + "<" + @label
        \\    response
        \\  end
        \\end
        \\class Guard
        \\  def initialize(app)
        \\    @app = app
        \\  end
        \\  def call(env)
        \\    return [403, {}, ["denied"]] if env["PATH_INFO"].start_with?("/admin")
        \\    @app.call(env)
        \\  end
        \\end
        \\app = Fola::Web::Router.new do
        \\  use Trace, "outer"
        \\  use Guard
        \\  use Trace, "inner"
        \\  get("/") { "root " + env["trace"] + " " + env["fola.route"] }
        \\  get("/admin") { "secret" }
        \\end
        \\p app, app.middleware == [Trace, Guard, Trace]
        \\p app.call(Fola::Web.env_for("/"))
        \\p app.call(Fola::Web.env_for("/admin"))
        \\p app.call(Fola::Web.env_for("/nowhere"))
        \\app.get("/late") { "added after the chain was built" }
        \\p app.call(Fola::Web.env_for("/late"))[2]
        \\p app.to_app.class == Trace
        \\stack = Fola::Web::Builder.new do |b|
        \\  b.use Trace, "builder"
        \\  b.run app
        \\end
        \\p Fola::Web.call(stack, Fola::Web.env_for("/"))[1]["x-trace"]
        \\raw = "GET /?x=1 HTTP/1.1\r\nHost: t\r\n\r\n"
        \\puts Fola::Web.serialize(app.call(Fola::Web.parse(raw))).gsub("\r\n", "\n")
        \\def attempt
        \\  yield
        \\  puts "no error"
        \\rescue Fola::Web::Error => e
        \\  puts "Fola::Web::Error: " + e.message
        \\rescue ArgumentError => e
        \\  puts "ArgumentError: " + e.message
        \\rescue TypeError => e
        \\  puts "TypeError: " + e.message
        \\end
        \\attempt { Fola::Web::Router.new { get("users") { "x" } } }
        \\attempt { Fola::Web::Router.new { get("/a/*rest/b") { "x" } } }
        \\attempt { Fola::Web::Router.new { get("/:a:b") { "x" } } }
        \\attempt { Fola::Web::Router.new { use "Trace" } }
        \\attempt { Fola::Web::Router.new { get("/") { {a: 1} } }.call(Fola::Web.env_for("/")) }
        \\attempt { Fola::Web::Router.new { get("/") { status 42 } }.call(Fola::Web.env_for("/")) }
        \\attempt { Fola::Web::Router.new { get("/") { raise ArgumentError, "boom" } }.call(Fola::Web.env_for("/")) }
        \\caught = catch(:done) do
        \\  Fola::Web::Router.new { get("/") { throw :done, "thrown out" } }.call(Fola::Web.env_for("/"))
        \\end
        \\p caught
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\#<Fola::Web::Router routes=2 middleware=3>
        \\true
        \\[200, {"content-type"=>"text/html; charset=utf-8", "content-length"=>"19", "x-trace"=>">outer>inner<outer"}, ["root >outer>inner /"]]
        \\[403, {"x-trace"=>">outer<outer"}, ["denied"]]
        \\[404, {"content-type"=>"text/plain; charset=utf-8", "content-length"=>"9", "x-trace"=>">outer>inner<outer"}, ["Not Found"]]
        \\["added after the chain was built"]
        \\true
        \\">builder>outer>inner<builder"
        \\HTTP/1.1 200 OK
        \\content-type: text/html; charset=utf-8
        \\content-length: 19
        \\x-trace: >outer>inner<outer
        \\
        \\root >outer>inner /
        \\ArgumentError: invalid route pattern: users
        \\ArgumentError: invalid route pattern: /a/*rest/b
        \\ArgumentError: invalid route pattern: /:a:b
        \\TypeError: middleware must be a class
        \\Fola::Web::Error: route must return a String, Integer, Array, or Response (got Hash)
        \\ArgumentError: invalid status 42
        \\ArgumentError: boom
        \\"thrown out"
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::Web::Static serves files under its root and falls through to the app" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = file.defaultIo();
    const site = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/site", .{tmp.sub_path});
    const files = [_]struct { []const u8, []const u8 }{
        .{ "assets/app.css", "body{}" },
        .{ "assets/APP.JS", "go()" },
        .{ "robots.txt", "User-agent: *" },
        .{ "assets/sub/index.html", "sub index" },
        .{ "index.html", "<h1>home</h1>" },
    };
    try tmp.dir.createDirPath(io, "site/assets/sub");
    for (files) |f| _ = try file.writeFile(io, try file.join(arena, &.{ site, f[0] }), f[1], false);
    _ = try file.writeFile(io, try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/secret.txt", .{tmp.sub_path}), "nope", false);
    const script =
        \\require 'fola/web'
        \\app = Fola::Web::Router.new do
        \\  use Fola::Web::Static, root: dir, urls: ["/assets", "/robots.txt"], cache_control: "public, max-age=60"
        \\  get("/assets/missing.css") { "fell through to the app" }
        \\  get("/") { "dynamic home" }
        \\end
        \\%w[/assets/app.css /assets/APP.JS /robots.txt /assets/sub/ /assets/missing.css / /assets/%2e%2e/secret.txt /assets/../secret.txt].each do |path|
        \\  p Fola::Web.call(app, Fola::Web.env_for(path))
        \\end
        \\p Fola::Web.call(app, Fola::Web.env_for("/assets/app.css", method: "POST"))[0]
        \\site = Fola::Web::Static.new(Fola::Web::Router.new { get("/api") { "api" } }, root: dir + "/")
        \\p site, site.root, site.urls
        \\p site.call(Fola::Web.env_for("/"))[2], site.call(Fola::Web.env_for("/api"))[2], site.call(Fola::Web.env_for("/nope"))[0]
        \\default = Fola::Web::Static.new(Fola::Web::Router.new)
        \\p default.root, default.call(Fola::Web.env_for("/x"))[0]
        \\
    ;
    const source = try std.mem.concat(arena, u8, &.{ "dir = \"", site, "\"\n", script });
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena,
        \\[200, {{"content-type"=>"text/css; charset=utf-8", "content-length"=>"6", "cache-control"=>"public, max-age=60"}}, ["body{{}}"]]
        \\[200, {{"content-type"=>"text/javascript; charset=utf-8", "content-length"=>"4", "cache-control"=>"public, max-age=60"}}, ["go()"]]
        \\[200, {{"content-type"=>"text/plain; charset=utf-8", "content-length"=>"13", "cache-control"=>"public, max-age=60"}}, ["User-agent: *"]]
        \\[200, {{"content-type"=>"text/html; charset=utf-8", "content-length"=>"9", "cache-control"=>"public, max-age=60"}}, ["sub index"]]
        \\[200, {{"content-type"=>"text/html; charset=utf-8", "content-length"=>"23"}}, ["fell through to the app"]]
        \\[200, {{"content-type"=>"text/html; charset=utf-8", "content-length"=>"12"}}, ["dynamic home"]]
        \\[403, {{"content-type"=>"text/plain; charset=utf-8", "content-length"=>"9"}}, ["Forbidden"]]
        \\[403, {{"content-type"=>"text/plain; charset=utf-8", "content-length"=>"9"}}, ["Forbidden"]]
        \\404
        \\#<Fola::Web::Static root={s}/>
        \\"{s}/"
        \\["/"]
        \\["<h1>home</h1>"]
        \\["api"]
        \\404
        \\"public"
        \\404
        \\
    , .{ site, site }), try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Fola::Web::Template renders ERB-like templates, escapes output, and caches compiled templates" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/web'
        \\t = Fola::Web::Template.new("Hi <%= name %>, <%== html %>! <%% raw %%>")
        \\puts t.render(name: "<Ada & 'Bob'>", html: "<b>bold</b>")
        \\p t, t.path, t.source
        \\list = Fola::Web::Template.new("<ul>\n  <% items.each do |i| %>\n  <li><%= i * 2 %></li>\n  <% end %>\n</ul>\n<%# a comment %>\n<% if items.empty? -%>\nnone\n<% else -%>\n<%= items.length %> items\n<% end -%>\n")
        \\print list.render(items: [1, 2])
        \\print list.render(items: [])
        \\puts Fola::Web::Template.new("<%= a + b %>").render({a: 1, "b" => 2})
        \\puts Fola::Web::Template.new("[<%== yield %>]").render { "<inner>" }
        \\class Greeter
        \\  def initialize; @who = "scope"; end
        \\  def greet; "hello"; end
        \\end
        \\puts Fola::Web::Template.new("<%= greet %> from <%= @who %>").render(nil, Greeter.new)
        \\puts Fola::Web.escape_html("<a href=\"x\">'&'</a>"), Fola::Web.h(42)
        \\puts Fola::Web::Template.new("<%= x %> <% y = 1 %>").src(:x)
        \\Fola::Web::Template.clear_cache
        \\p Fola::Web::Template.cache_size
        \\3.times { |i| Fola::Web::Template.new("n=<%= n %>").render(n: i) }
        \\p Fola::Web::Template.cache_size
        \\Fola::Web::Template.new("n=<%= n %>").render(n: 1, m: 2)
        \\Fola::Web::Template.new("n=<%= n %>", "other.erb").render(n: 1)
        \\p Fola::Web::Template.cache_size
        \\begin
        \\  Fola::Web::Template.new("ok\n<%= oops", "page.erb").render
        \\rescue Fola::Web::TemplateError => e
        \\  puts e.class.name + ": " + e.message
        \\end
        \\begin
        \\  Fola::Web::Template.new("ok\n<%= 1 + %>", "page.erb").render
        \\rescue SyntaxError => e
        \\  puts e.message
        \\end
        \\begin
        \\  Fola::Web::Template.new("<%= x %>").render("not-a-name" => 1)
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\p Fola::Web::TemplateError.ancestors.include?(Fola::Web::Error)
        \\
    ;
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\Hi &lt;Ada &amp; &#39;Bob&#39;&gt;, <b>bold</b>! <% raw %>
        \\#<Fola::Web::Template (template)>
        \\"(template)"
        \\"Hi <%= name %>, <%== html %>! <%% raw %%>"
        \\<ul>
        \\  <li>2</li>
        \\  <li>4</li>
        \\</ul>
        \\2 items
        \\<ul>
        \\</ul>
        \\none
        \\3
        \\[<inner>]
        \\hello from scope
        \\&lt;a href=&quot;x&quot;&gt;&#39;&amp;&#39;&lt;/a&gt;
        \\42
        \\x = __fola_locals[:x]; __fola_out = []; __fola_out << Fola::Web.escape_html(( x )); __fola_out << ' ';  y = 1 ; __fola_out.join
        \\
        \\0
        \\1
        \\3
        \\Fola::Web::TemplateError: page.erb:2: unterminated <% tag
        \\page.erb:2: unexpected ')'; expected an expression after the operator
        \\invalid template local: not-a-name
        \\true
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::Web::Router renders templates from its views, with layouts and partials" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = file.defaultIo();
    const site = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/site", .{tmp.sub_path});
    const files = [_]struct { []const u8, []const u8 }{
        .{ "views/layout.erb", "<title><%= @title || \"Site\" %></title>\n<main><%== yield %></main>\n" },
        .{ "views/users/show.erb", "<h1><%= user %></h1>\n<% tags.each do |t| -%>\n<%== render \"users/_tag\", tag: t %>\n<% end -%>\n<p><%= params[\"id\"] %> <%= request.path %></p>\n" },
        .{ "views/users/_tag.erb", "<li><%= tag %></li>" },
        .{ "views/alt.erb", "[alt <%== yield %>]" },
        .{ "alt/page.erb", "other views: <%= x %>" },
    };
    try tmp.dir.createDirPath(io, "site/views/users");
    try tmp.dir.createDirPath(io, "site/alt");
    for (files) |f| _ = try file.writeFile(io, try file.join(arena, &.{ site, f[0] }), f[1], false);
    const script =
        \\require 'fola/web'
        \\app = Fola::Web::Router.new do
        \\  views dir + "/views"
        \\  get "/users/:id" do |id|
        \\    @title = "User " + id
        \\    render "users/show", user: "<Ada>", tags: ["a", "<b>"]
        \\  end
        \\  get("/bare") { render :"users/_tag", tag: "solo", layout: false }
        \\  get("/alt") { render "users/_tag.erb", tag: "x", layout: "alt" }
        \\  get("/inline") { render Fola::Web::Template.new("inline <%= params['q'] %>"), layout: false }
        \\  get("/missing") { render "nope" }
        \\  get("/missing_layout") { render "users/_tag", tag: "t", layout: :gone }
        \\  get("/escape") { render "../secret" }
        \\end
        \\p app.views.end_with?("/views"), app.layout
        \\r = Fola::Web.call(app, Fola::Web.env_for("/users/7"))
        \\p r[0], r[1]["content-type"]
        \\puts r[2][0]
        \\p Fola::Web.call(app, Fola::Web.env_for("/bare"))[2]
        \\p Fola::Web.call(app, Fola::Web.env_for("/alt"))[2]
        \\p Fola::Web.call(app, Fola::Web.env_for("/inline?q=%3Cq%3E"))[2]
        \\%w[/missing /missing_layout].each do |path|
        \\  begin
        \\    Fola::Web.call(app, Fola::Web.env_for(path))
        \\  rescue Fola::Web::TemplateError => e
        \\    puts e.message.sub(dir, "DIR")
        \\  end
        \\end
        \\begin
        \\  Fola::Web.call(app, Fola::Web.env_for("/escape"))
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\other = Fola::Web::Router.new do
        \\  views dir + "/alt"
        \\  layout false
        \\  get("/") { render "page", x: 1 }
        \\end
        \\p other.layout, Fola::Web.call(other, Fola::Web.env_for("/"))[2]
        \\
    ;
    const source = try std.mem.concat(arena, u8, &.{ "dir = \"", site, "\"\n", script });
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\true
        \\"layout"
        \\200
        \\"text/html; charset=utf-8"
        \\<title>User 7</title>
        \\<main><h1>&lt;Ada&gt;</h1>
        \\<li>a</li>
        \\<li>&lt;b&gt;</li>
        \\<p>7 /users/7</p>
        \\</main>
        \\
        \\["<li>solo</li>"]
        \\["[alt <li>x</li>]"]
        \\["inline &lt;q&gt;"]
        \\template not found: DIR/views/nope.erb
        \\template not found: DIR/views/gone.erb
        \\invalid template name: ../secret
        \\nil
        \\["other views: 1"]
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Fola::Web::WebSocket handshakes, frame encoding, and the websocket route helper" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/web'
        \\p Fola::Web::WebSocket.accept_key("dGhlIHNhbXBsZSBub25jZQ==")
        \\hello = Fola::Web::WebSocket.encode_frame("Hello", :text, mask: "\x37\xfa\x21\x3d")
        \\p hello.bytes
        \\p Fola::Web::WebSocket.encode_frame("Hello").bytes
        \\p Fola::Web::WebSocket.decode_frame(hello)
        \\p Fola::Web::WebSocket.decode_frame(hello[0, 3])
        \\p Fola::Web::WebSocket.decode_frame(Fola::Web::WebSocket.encode_frame("abc", :binary, fin: false))
        \\p Fola::Web::WebSocket.encode_frame("x" * 300, 2)[0, 4].bytes
        \\["\xC1\x00", "\x83\x00", "\x09\x00", "\x82\x7E\x00\x05"].each do |bad|
        \\  begin
        \\    Fola::Web::WebSocket.decode_frame(bad)
        \\  rescue Fola::Web::Error => e
        \\    puts e.message
        \\  end
        \\end
        \\upgrade = {"Upgrade" => "websocket", "Connection" => "keep-alive, Upgrade", "Sec-WebSocket-Key" => "dGhlIHNhbXBsZSBub25jZQ==", "Sec-WebSocket-Version" => "13", "Sec-WebSocket-Protocol" => "other, superchat, chat"}
        \\env = Fola::Web.env_for("/chat", headers: upgrade)
        \\p Fola::Web::WebSocket.websocket?(env), Fola::Web::Request.new(env).websocket?, Fola::Web::Request.new(Fola::Web.env_for("/chat")).websocket?
        \\p Fola::Web::WebSocket.handshake(env).finish
        \\p Fola::Web::WebSocket.handshake(env, ["chat", "superchat"]).headers["sec-websocket-protocol"]
        \\p Fola::Web::WebSocket.handshake(env, "none").headers.key?("sec-websocket-protocol")
        \\p Fola::Web::WebSocket.handshake(Fola::Web.env_for("/chat", method: "POST", headers: upgrade)).status
        \\app = Fola::Web::Router.new do
        \\  get("/chat") { websocket(protocols: ["chat"]) { |ws| ws.close } }
        \\end
        \\r = Fola::Web.call(app, env)
        \\p env.key?("fola.websocket")
        \\p r
        \\p Fola::Web.call(app, Fola::Web.env_for("/chat"))
        \\p Fola::Web.call(app, Fola::Web.env_for("/chat", headers: upgrade.merge("Sec-WebSocket-Version" => "8")))
        \\p Fola::Web.call(app, Fola::Web.env_for("/chat", headers: upgrade.merge("Sec-WebSocket-Key" => "short")))[0]
        \\
    ;
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\"s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        \\[129, 133, 55, 250, 33, 61, 127, 159, 77, 81, 88]
        \\[129, 5, 72, 101, 108, 108, 111]
        \\{:fin=>true, :opcode=>:text, :masked=>true, :payload=>"Hello", :length=>11}
        \\nil
        \\{:fin=>false, :opcode=>:binary, :masked=>false, :payload=>"abc", :length=>5}
        \\[130, 126, 1, 44]
        \\reserved bits set
        \\unknown opcode
        \\fragmented control frame
        \\payload length not minimally encoded
        \\true
        \\true
        \\false
        \\[101, {"upgrade"=>"websocket", "connection"=>"Upgrade", "sec-websocket-accept"=>"s3pPLMBiTxaQ9kYGzzhZRbK+xOo="}, []]
        \\"superchat"
        \\false
        \\426
        \\true
        \\[101, {"upgrade"=>"websocket", "connection"=>"Upgrade", "sec-websocket-accept"=>"s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", "sec-websocket-protocol"=>"chat"}, []]
        \\[426, {"content-type"=>"text/plain; charset=utf-8", "upgrade"=>"websocket", "connection"=>"Upgrade", "content-length"=>"16"}, ["Upgrade Required"]]
        \\[426, {"content-type"=>"text/plain; charset=utf-8", "sec-websocket-version"=>"13", "content-length"=>"16"}, ["Upgrade Required"]]
        \\400
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::Web.handle serves a connection and runs the WebSocket session it upgrades to" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/web'
        \\class Conn
        \\  attr_reader :out
        \\  def initialize(chunks)
        \\    @chunks = chunks
        \\    @out = []
        \\  end
        \\  def readpartial(n)
        \\    @chunks.shift
        \\  end
        \\  def write(s)
        \\    @out << s
        \\    s.length
        \\  end
        \\end
        \\class EofConn < Conn
        \\  def readpartial(n)
        \\    raise EOFError, "end of file reached" if @chunks.empty?
        \\    @chunks.shift
        \\  end
        \\end
        \\def frames(bytes)
        \\  list = []
        \\  while bytes && bytes.length > 0 && (f = Fola::Web::WebSocket.decode_frame(bytes))
        \\    list << [f[:opcode], f[:masked], f[:opcode] == :text ? f[:payload] : f[:payload].bytes]
        \\    bytes = bytes[f[:length], bytes.length]
        \\  end
        \\  list
        \\end
        \\app = Fola::Web::Router.new do
        \\  get("/") { "home" }
        \\  get "/chat" do
        \\    websocket(protocols: ["chat", "superchat"]) do |ws|
        \\      p ws, ws.protocol
        \\      ws.each { |msg| ws.send("echo: " + msg + " (" + ws.message_type.to_s + ")") }
        \\      p ws.closed?, ws.close_code, ws.close_reason
        \\    end
        \\  end
        \\  get("/quiet") { websocket { |ws| ws.binary("\xff\x00") } }
        \\end
        \\handshake = "GET /chat HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: superchat, chat\r\n\r\n"
        \\m = "\x01\x02\x03\x04"
        \\session = Fola::Web::WebSocket.encode_frame("hi", :text, mask: m) + Fola::Web::WebSocket.encode_frame("ping!", :ping, mask: m) +
        \\  Fola::Web::WebSocket.encode_frame("bi", :binary, mask: m, fin: false) + Fola::Web::WebSocket.encode_frame("n", :continuation, mask: m) +
        \\  Fola::Web::WebSocket.encode_frame("\x03\xe8bye", :close, mask: m)
        \\conn = Conn.new(["GET / HTTP/1.1\r\nHost: x\r\n\r\nHEAD / HTTP/1.1\r\nHost: x\r\n\r\n", handshake[0, 30], handshake[30, 1000] + session[0, 5], session[5, 1000]])
        \\p Fola::Web.handle(app, conn)
        \\out = conn.out
        \\p out.length
        \\p out[0].split("\r\n"), out[1].split("\r\n"), out[2].split("\r\n")
        \\p frames(out.join[out[0].length + out[1].length + out[2].length, 100000])
        \\
        \\# The server closes a session its block leaves open, and waits for the answer.
        \\quiet = EofConn.new([handshake.sub("/chat", "/quiet"), Fola::Web::WebSocket.encode_frame("\x03\xe8", :close, mask: m)])
        \\p Fola::Web.handle(app, quiet)
        \\p frames(quiet.out[1] + quiet.out[2])
        \\
        \\# A client frame that isn't masked breaks the protocol: 1002.
        \\bad = Conn.new([handshake + Fola::Web::WebSocket.encode_frame("x")])
        \\Fola::Web.handle(app, bad)
        \\p frames(bad.out[1])
        \\
        \\# Malformed HTTP and connection: close
        \\broken = Conn.new(["GET / HTTP/1.1\r\nHost : x\r\n\r\n"])
        \\p Fola::Web.handle(app, broken)
        \\p broken.out[0].split("\r\n")
        \\closing = Conn.new(["GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\nGET / HTTP/1.1\r\n\r\n"])
        \\p Fola::Web.handle(app, closing), closing.out[0].include?("connection: close")
        \\
        \\# A client WebSocket masks what it sends; the peer going away is 1006.
        \\peer = Conn.new([Fola::Web::WebSocket.encode_frame("from server")])
        \\c = Fola::Web::WebSocket.new(peer, client: true)
        \\p c, c.client?
        \\c.send("up")
        \\p frames(peer.out[0]).length, Fola::Web::WebSocket.decode_frame(peer.out[0])[:masked]
        \\p c.receive, c.message_type
        \\p c.receive, c.closed?, c.close_code
        \\
        \\s = Fola::Web::WebSocket.new(Conn.new([]))
        \\s.close(4000, "done")
        \\p s.closed?, s.close_code
        \\2.times do
        \\  begin
        \\    s.send("again")
        \\  rescue IOError => e
        \\    puts e.message
        \\  end
        \\end
        \\begin
        \\  Fola::Web::WebSocket.new(Conn.new([])).close(1005)
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\begin
        \\  Fola::Web.handle(app, 42)
        \\rescue TypeError => e
        \\  puts e.message
        \\end
        \\
    ;
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\#<Fola::Web::WebSocket server>
        \\"superchat"
        \\true
        \\1000
        \\"bye"
        \\3
        \\7
        \\["HTTP/1.1 200 OK", "content-type: text/html; charset=utf-8", "content-length: 4", "", "home"]
        \\["HTTP/1.1 200 OK", "content-type: text/html; charset=utf-8", "content-length: 4"]
        \\["HTTP/1.1 101 Switching Protocols", "upgrade: websocket", "connection: Upgrade", "sec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", "sec-websocket-protocol: superchat"]
        \\[[:text, false, "echo: hi (text)"], [:pong, false, [112, 105, 110, 103, 33]], [:text, false, "echo: bin (binary)"], [:close, false, [3, 232]]]
        \\1
        \\[[:binary, false, [255, 0]], [:close, false, [3, 232]]]
        \\#<Fola::Web::WebSocket server>
        \\"superchat"
        \\true
        \\1002
        \\nil
        \\[[:close, false, [3, 234]]]
        \\0
        \\["HTTP/1.1 400 Bad Request", "Content-Type: text/plain; charset=utf-8", "Connection: close", "Content-Length: 11", "", "Bad Request"]
        \\1
        \\true
        \\#<Fola::Web::WebSocket client>
        \\true
        \\1
        \\true
        \\"from server"
        \\:text
        \\nil
        \\true
        \\1006
        \\true
        \\1006
        \\closed WebSocket
        \\closed WebSocket
        \\invalid close code 1005
        \\connection must respond to readpartial and write (got Integer)
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

//------------------------------------------------------------------------------
// Fola::DB: models and the query builder (skipped without libsqlite3)
//------------------------------------------------------------------------------

test "e2e: Fola::DB acceptance: User.where(name: \"foo\").limit(10).to_a returns matching records" {
    try requireSqlite();
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/db'
        \\Fola::DB.connect(":memory:")
        \\Fola::DB.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, age INTEGER)")
        \\class User < Fola::DB::Model
        \\end
        \\12.times { |i| User.create(name: "foo", age: 20 + i) }
        \\User.create(name: "bar", age: 99)
        \\records = User.where(name: "foo").limit(10).to_a
        \\p records.size
        \\p records.all? { |u| u.is_a?(User) && u.name == "foo" }
        \\p records.first
        \\p records.last
        \\p User.where(name: "foo").limit(10)
        \\p User.where(name: "bar").to_a
        \\Fola::DB.disconnect
        \\p Fola::DB.connected?
        \\
    ;
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\10
        \\true
        \\#<User id: 1, name: "foo", age: 20>
        \\#<User id: 10, name: "foo", age: 29>
        \\#<Fola::DB::Relation SELECT * FROM "users" WHERE ("name" = ?) LIMIT 10>
        \\[#<User id: 13, name: "bar", age: 99>]
        \\false
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::DB::Model maps a table, runs CRUD, and honors table_name and primary_key" {
    try requireSqlite();
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/db'
        \\p Fola::DB.connected?
        \\Fola::DB.connect(":memory:")
        \\p Fola::DB.connected?
        \\Fola::DB.execute("CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT NOT NULL, email TEXT, admin BOOLEAN DEFAULT 0, role TEXT DEFAULT 'member')")
        \\Fola::DB.execute("CREATE TABLE accounts (code TEXT PRIMARY KEY, owner TEXT)")
        \\class Person < Fola::DB::Model
        \\  def greeting
        \\    "Hi, " + name
        \\  end
        \\  def self.admins
        \\    where(admin: true)
        \\  end
        \\end
        \\class Account < Fola::DB::Model
        \\  self.table_name = "accounts"
        \\  self.primary_key = "code"
        \\end
        \\p Person.table_name
        \\p Person.primary_key
        \\p Person.column_names
        \\p Account.primary_key
        \\
        \\ada = Person.new(name: "Ada", email: "ada@example.com")
        \\p ada
        \\p [ada.new_record?, ada.persisted?, ada.id]
        \\p ada.save
        \\p ada
        \\p [ada.new_record?, ada.persisted?, ada.id]
        \\p ada.greeting
        \\
        \\bob = Person.create(name: "Bob", admin: true) { |person| person.email = "bob@example.com" }
        \\p bob
        \\p Person.all.to_a.map(&:name)
        \\p Person.find(2).email
        \\p Person.find_by(name: "Ada").id
        \\p Person.find_by(name: "Nobody")
        \\p Person.admins.to_a
        \\
        \\p bob.update(role: "owner", email: "b@example.com")
        \\p Person.find(bob.id).role
        \\bob.name = "Robert"
        \\bob.save
        \\p Person.find(2).name
        \\p bob.reload.name
        \\p bob["email"]
        \\bob[:email] = "rob@example.com"
        \\p bob.attributes
        \\p bob.attribute_names
        \\
        \\ada.destroy
        \\p [ada.destroyed?, ada.persisted?]
        \\p Person.count
        \\p Person.find_by(id: 1)
        \\p Person.find(2) == bob
        \\p Person.find(2) != bob
        \\p Person.new(name: "x") == Person.new(name: "x")
        \\
        \\acct = Account.create(code: "acc-1", owner: "Bob")
        \\p acct
        \\p acct.id
        \\p Account.find("acc-1").owner
        \\acct.owner = "Robert"
        \\acct.save
        \\p Account.find("acc-1").owner
        \\p Account.find("acc-1").destroy.destroyed?
        \\p Account.count
        \\Fola::DB.disconnect
        \\
    ;
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\false
        \\true
        \\"people"
        \\"id"
        \\["id", "name", "email", "admin", "role"]
        \\"code"
        \\#<Person id: nil, name: "Ada", email: "ada@example.com", admin: false, role: "member">
        \\[true, false, nil]
        \\true
        \\#<Person id: 1, name: "Ada", email: "ada@example.com", admin: false, role: "member">
        \\[false, true, 1]
        \\"Hi, Ada"
        \\#<Person id: 2, name: "Bob", email: "bob@example.com", admin: true, role: "member">
        \\["Ada", "Bob"]
        \\"bob@example.com"
        \\1
        \\nil
        \\[#<Person id: 2, name: "Bob", email: "bob@example.com", admin: true, role: "member">]
        \\true
        \\"owner"
        \\"Robert"
        \\"Robert"
        \\"b@example.com"
        \\{"id"=>2, "name"=>"Robert", "email"=>"rob@example.com", "admin"=>true, "role"=>"owner"}
        \\["id", "name", "email", "admin", "role"]
        \\[true, false]
        \\1
        \\nil
        \\true
        \\false
        \\false
        \\#<Account code: "acc-1", owner: "Bob">
        \\"acc-1"
        \\"Bob"
        \\"Robert"
        \\true
        \\0
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::DB::Model tracks attribute changes until they are saved" {
    try requireSqlite();
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/db'
        \\Fola::DB.connect(":memory:")
        \\Fola::DB.execute("CREATE TABLE posts (id INTEGER PRIMARY KEY, title TEXT, views INTEGER DEFAULT 0)")
        \\class Post < Fola::DB::Model
        \\end
        \\post = Post.new(title: "Draft")
        \\p post.changed?
        \\p post.changed
        \\p post.changes
        \\p post.views
        \\post.save
        \\p post.changed?
        \\p post.changes
        \\p post.previous_changes
        \\post.title = "Draft"
        \\p post.changed?
        \\post.title = "Final"
        \\post.views = 3
        \\p post.changed
        \\p post.title_changed?
        \\p post.views_changed?
        \\p post.title_was
        \\p post.title_change
        \\p post.changes
        \\post.restore_attributes
        \\p post.title
        \\p post.changed?
        \\post.title = "Final"
        \\post.save
        \\p post.previous_changes
        \\p post.changed?
        \\p post.title_was
        \\p Post.find(post.id).title
        \\
    ;
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\true
        \\["title"]
        \\{"title"=>[nil, "Draft"]}
        \\0
        \\false
        \\{}
        \\{"title"=>[nil, "Draft"]}
        \\false
        \\["title", "views"]
        \\true
        \\true
        \\"Draft"
        \\["Draft", "Final"]
        \\{"title"=>["Draft", "Final"], "views"=>[0, 3]}
        \\"Draft"
        \\false
        \\{"title"=>["Draft", "Final"]}
        \\false
        \\"Final"
        \\"Final"
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::DB::Relation builds where, order, limit, and offset queries lazily" {
    try requireSqlite();
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/db'
        \\Fola::DB.connect(":memory:")
        \\Fola::DB.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, age INTEGER, city TEXT)")
        \\class User < Fola::DB::Model
        \\end
        \\[["ann", 31, "Paris"], ["bob", 17, "Oslo"], ["cy", 45, nil], ["dee", 22, "Paris"], ["eve", 17, "Lima"], ["fay", 60, "Oslo"]].each do |row|
        \\  User.create(name: row[0], age: row[1], city: row[2])
        \\end
        \\adults = User.where("age >= ?", 18)
        \\p adults.to_sql
        \\p adults.count
        \\p adults.order(:name).pluck(:name)
        \\p adults.order(age: :desc).pluck(:name, :age)
        \\p User.order("age DESC, name").limit(3).pluck(:name)
        \\p User.order(:id).limit(2).offset(2).pluck(:name)
        \\p User.offset(4).pluck(:name)
        \\p User.where(city: "Paris").where("age > :min", min: 25).pluck(:name)
        \\p User.where(city: nil).pluck(:name)
        \\p User.where(city: ["Oslo", "Lima"]).order(:name).pluck(:name)
        \\p User.where(city: []).count
        \\p User.where(age: 18..45).order(:age).pluck(:age)
        \\p User.where(age: 17...31).order(:age).pluck(:age)
        \\p User.where("id IN (?)", [1, 3, 5]).pluck(:name)
        \\p User.where(["name = ? OR name = ?", "ann", "bob"]).count
        \\p User.where.not(city: "Paris").order(:name).pluck(:name)
        \\p User.where.not(city: nil).count
        \\p User.where(name: "it's").count
        \\p User.all.count
        \\p User.first.name
        \\p User.last.name
        \\p User.first(2).map(&:name)
        \\p User.last(2).map(&:name)
        \\p User.order(:age, :name).first.name
        \\p User.order(:age).last.name
        \\p User.where(age: 17).order(:name).last.name
        \\p User.find(3, 1).map(&:name)
        \\p User.find([2]).map(&:name)
        \\p User.where(city: "Oslo").ids
        \\p User.exists?
        \\p User.exists?(name: "zed")
        \\p User.where(age: 100).empty?
        \\p User.where(age: 17).any?
        \\p User.where(age: 17).size
        \\p User.order(:age).reorder(:name).limit(1).pluck(:name)
        \\p User.order(:name).limit(nil).count
        \\paris = User.where(city: "Paris")
        \\older = paris.where("age > 30")
        \\p [paris.count, older.count]
        \\p paris.map { |u| u.name.upcase }
        \\p paris.select { |u| u.age > 30 }.map(&:name)
        \\p paris.map(&:age).sum
        \\names = []
        \\paris.each { |u| names << u.name }
        \\p names
        \\p paris.limit(1)
        \\p User.where(city: "Rome").new(name: "gio")
        \\rome = User.where(city: "Rome").create(name: "gio", age: 30)
        \\p rome.city
        \\p User.where(age: 17).update_all(city: "Teen")
        \\p User.where(city: "Teen").pluck(:name)
        \\p User.order(:id).limit(2).update_all("age = age + ?", 1)
        \\p User.order(:id).limit(3).pluck(:age)
        \\p User.where(city: "Teen").delete_all
        \\p User.where(age: 60).destroy_all.map(&:destroyed?)
        \\p User.count
        \\Fola::DB.disconnect
        \\
    ;
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\"SELECT * FROM "users" WHERE (age >= ?)"
        \\4
        \\["ann", "cy", "dee", "fay"]
        \\[["fay", 60], ["cy", 45], ["ann", 31], ["dee", 22]]
        \\["fay", "cy", "ann"]
        \\["cy", "dee"]
        \\["eve", "fay"]
        \\["ann"]
        \\["cy"]
        \\["bob", "eve", "fay"]
        \\0
        \\[22, 31, 45]
        \\[17, 17, 22]
        \\["ann", "cy", "eve"]
        \\2
        \\["bob", "eve", "fay"]
        \\5
        \\0
        \\6
        \\"ann"
        \\"fay"
        \\["ann", "bob"]
        \\["eve", "fay"]
        \\"bob"
        \\"fay"
        \\"eve"
        \\["cy", "ann"]
        \\["bob"]
        \\[2, 6]
        \\true
        \\false
        \\true
        \\true
        \\2
        \\["ann"]
        \\6
        \\[2, 1]
        \\["ANN", "DEE"]
        \\["ann"]
        \\53
        \\["ann", "dee"]
        \\#<Fola::DB::Relation SELECT * FROM "users" WHERE ("city" = ?) LIMIT 1>
        \\#<User id: nil, name: "gio", age: nil, city: "Rome">
        \\"Rome"
        \\2
        \\["bob", "eve"]
        \\2
        \\[32, 18, 45]
        \\2
        \\[true]
        \\4
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::DB raises for missing connections, records, attributes, and bad queries" {
    try requireSqlite();
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/db'
        \\class User < Fola::DB::Model
        \\end
        \\begin
        \\  User.count
        \\rescue Fola::DB::ConnectionNotEstablished => e
        \\  p [e.class.name, e.message]
        \\end
        \\Fola::DB.connect(":memory:")
        \\Fola::DB.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)")
        \\class Ghost < Fola::DB::Model
        \\end
        \\User.create(name: "ann")
        \\def check
        \\  yield
        \\  p :no_error
        \\rescue Fola::DB::Error, ArgumentError, NotImplementedError, SQLite3::Exception => e
        \\  p [e.class.name, e.message]
        \\end
        \\check { User.find(42) }
        \\check { User.find(1, 42) }
        \\check { User.find }
        \\check { User.find_by!(name: "zed") }
        \\check { User.new(nickname: "x") }
        \\check { User.first[:nickname] = "x" }
        \\check { Ghost.count }
        \\check { Fola::DB::Model.all }
        \\check { User.where("name = ? AND id = ?", "ann") }
        \\check { User.where("name = :name", nom: "ann") }
        \\check { User.order(name: :sideways) }
        \\check { User.limit(-1) }
        \\check { User.find(1).destroy.save }
        \\check { User.find(2) }
        \\check { User.where("nope = 1").to_a }
        \\p Fola::DB::RecordNotFound.superclass.name
        \\p Fola::DB::Error.superclass.name
        \\Fola::DB.disconnect
        \\
    ;
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\["Fola::DB::ConnectionNotEstablished", "no database connection; call Fola::DB.connect first"]
        \\["Fola::DB::RecordNotFound", "Couldn't find User with 'id'=42"]
        \\["Fola::DB::RecordNotFound", "Couldn't find all User records with 'id': (1, 42) (found 1 of 2)"]
        \\["Fola::DB::RecordNotFound", "Couldn't find User without an ID"]
        \\["Fola::DB::RecordNotFound", "Couldn't find User"]
        \\["Fola::DB::UnknownAttributeError", "unknown attribute 'nickname' for User"]
        \\["Fola::DB::UnknownAttributeError", "unknown attribute 'nickname' for User"]
        \\["SQLite3::SQLException", "no such table: ghosts"]
        \\["NotImplementedError", "Fola::DB::Model is an abstract class; subclass it to make a model"]
        \\["ArgumentError", "wrong number of bind variables (1 for 2) in: name = ? AND id = ?"]
        \\["ArgumentError", "missing value for :name in: name = :name"]
        \\["ArgumentError", "direction "sideways" is invalid; use :asc or :desc"]
        \\["ArgumentError", "negative limit: -1"]
        \\["Fola::DB::Error", "can't save a destroyed User"]
        \\["Fola::DB::RecordNotFound", "Couldn't find User with 'id'=2"]
        \\["SQLite3::SQLException", "no such column: nope"]
        \\"Fola::DB::Error"
        \\"StandardError"
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

//------------------------------------------------------------------------------
// Fola::DB: associations, validations, scopes, migrations, and the pool
// (skipped without libsqlite3)
//------------------------------------------------------------------------------

test "e2e: Fola::DB acceptance: has_many loads related records and validates enforces constraints" {
    try requireSqlite();
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/db'
        \\Fola::DB.connect(":memory:")
        \\Fola::DB.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT)")
        \\Fola::DB.execute("CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id INTEGER, title TEXT)")
        \\class User < Fola::DB::Model
        \\  has_many :posts
        \\  validates :email, presence: true, format: /@/
        \\end
        \\class Post < Fola::DB::Model
        \\  belongs_to :user
        \\end
        \\blank = User.new
        \\p blank.save
        \\p blank.errors.full_messages
        \\bad = User.create(email: "nope")
        \\p [bad.persisted?, bad.errors[:email]]
        \\ada = User.create(email: "ada@example.com")
        \\p ada.persisted?
        \\ada.posts.create(title: "First")
        \\ada.posts.create(title: "Second")
        \\Post.create(title: "Orphan")
        \\p ada.posts.map(&:title)
        \\p ada.posts.count
        \\p Post.find_by(title: "First").user == ada
        \\p Post.count
        \\p ada.posts
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\false
        \\["Email can't be blank", "Email is invalid"]
        \\[false, ["is invalid"]]
        \\true
        \\["First", "Second"]
        \\2
        \\true
        \\2
        \\#<Fola::DB::Relation SELECT * FROM "posts" WHERE ("user_id" = ?)>
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::DB associations: belongs_to, has_many, has_one, and has_and_belongs_to_many" {
    try requireSqlite();
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/db'
        \\Fola::DB.connect(":memory:")
        \\Fola::DB.execute("CREATE TABLE authors (id INTEGER PRIMARY KEY, name TEXT)")
        \\Fola::DB.execute("CREATE TABLE books (id INTEGER PRIMARY KEY, title TEXT, writer_id INTEGER)")
        \\Fola::DB.execute("CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT, author_id INTEGER)")
        \\Fola::DB.execute("CREATE TABLE profiles (id INTEGER PRIMARY KEY, bio TEXT, author_id INTEGER)")
        \\Fola::DB.execute("CREATE TABLE groups (id INTEGER PRIMARY KEY, name TEXT)")
        \\Fola::DB.execute("CREATE TABLE authors_groups (author_id INTEGER, group_id INTEGER)")
        \\class Author < Fola::DB::Model
        \\  has_many :books, foreign_key: "writer_id", dependent: :nullify
        \\  has_many :notes, dependent: :delete_all
        \\  has_one :profile, dependent: :destroy
        \\  has_and_belongs_to_many :groups
        \\end
        \\class Book < Fola::DB::Model
        \\  belongs_to :writer, class_name: "Author", optional: true
        \\end
        \\class Note < Fola::DB::Model
        \\  belongs_to :author
        \\end
        \\class Profile < Fola::DB::Model
        \\  belongs_to :author
        \\end
        \\class Group < Fola::DB::Model
        \\  has_and_belongs_to_many :authors
        \\end
        \\
        \\ann = Author.create(name: "Ann")
        \\bo = Author.create(name: "Bo")
        \\p Author.new.books.to_a
        \\p ann.books.to_sql
        \\
        \\# belongs_to: reader, writer, and assignment by record
        \\loose = Book.create(title: "Loose")
        \\p loose.writer
        \\loose.writer = ann
        \\loose.save
        \\p [loose.writer_id, loose.writer.name]
        \\Book.create(title: "Second", writer: ann)
        \\p Book.where(writer: ann).pluck(:title)
        \\
        \\# has_many: reader, ids, <<, delete, build, create
        \\p ann.books.map(&:title)
        \\p ann.book_ids
        \\third = Book.create(title: "Third")
        \\ann.books << third
        \\p ann.books.order(title: :desc).pluck(:title)
        \\ann.books.delete(third)
        \\p [Book.find(third.id).writer_id, ann.books.count]
        \\ann.notes.create(body: "n1")
        \\ann.notes.build(body: "n2").save
        \\p ann.notes.pluck(:body)
        \\p ann.notes.where(body: "n2").count
        \\
        \\# has_one: reader, create_, and its belongs_to back
        \\p ann.profile
        \\ann.create_profile(bio: "Writes things")
        \\p ann.profile.bio
        \\p ann.profile.author.name
        \\
        \\# has_and_belongs_to_many: <<, create, delete, both directions
        \\poets = Group.create(name: "Poets")
        \\ann.groups << poets
        \\ann.groups.create(name: "Critics")
        \\bo.groups << poets
        \\p ann.groups.order(:name).pluck(:name)
        \\p poets.authors.order(:name).pluck(:name)
        \\p ann.group_ids
        \\ann.groups.delete(poets)
        \\p ann.groups.pluck(:name)
        \\p poets.authors.pluck(:name)
        \\
        \\# a belongs_to is required unless optional: true
        \\stray = Note.new(body: "stray")
        \\p stray.save
        \\p stray.errors.full_messages
        \\stray.author = bo
        \\p stray.save
        \\
        \\# destroy follows dependent:
        \\ann.destroy
        \\p Book.where(writer_id: nil).pluck(:title)
        \\p Note.where(author_id: ann.id).count
        \\p Profile.count
        \\p Fola::DB.execute("SELECT author_id, group_id FROM authors_groups")
        \\bo.groups.clear
        \\p Group.count
        \\p bo.groups.count
        \\
        \\begin
        \\  Author.has_many :things, bogus: true
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\begin
        \\  Book.new.writer = 5
        \\rescue TypeError => e
        \\  p e.message
        \\end
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\[]
        \\"SELECT * FROM "books" WHERE ("writer_id" = ?)"
        \\nil
        \\[1, "Ann"]
        \\["Loose", "Second"]
        \\["Loose", "Second"]
        \\[1, 2]
        \\["Third", "Second", "Loose"]
        \\[nil, 2]
        \\["n1", "n2"]
        \\1
        \\nil
        \\"Writes things"
        \\"Ann"
        \\["Critics", "Poets"]
        \\["Ann", "Bo"]
        \\[1, 2]
        \\["Critics"]
        \\["Bo"]
        \\false
        \\["Author must exist"]
        \\true
        \\["Loose", "Second", "Third"]
        \\0
        \\0
        \\[{"author_id"=>2, "group_id"=>1}]
        \\2
        \\0
        \\"Unknown key: :bogus. Valid keys are: :class_name, :foreign_key, :primary_key, :join_table, :association_foreign_key, :dependent, :optional"
        \\"writer expects a Author, got a Integer"
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::DB validations: presence, format, numericality, length, inclusion, uniqueness, and custom" {
    try requireSqlite();
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/db'
        \\Fola::DB.connect(":memory:")
        \\Fola::DB.execute("CREATE TABLE accounts (id INTEGER PRIMARY KEY, handle TEXT, email TEXT, age INTEGER, plan TEXT, team TEXT, code TEXT)")
        \\class Account < Fola::DB::Model
        \\  validates :handle, presence: true, length: { minimum: 2, maximum: 8 }
        \\  validates :email, format: { with: /@/, message: "needs an @" }, uniqueness: { scope: :team }
        \\  validates :age, numericality: { only_integer: true, greater_than_or_equal_to: 18, less_than: 130 }, allow_nil: true
        \\  validates :plan, inclusion: { in: ["free", "pro"] }, allow_blank: true
        \\  validates :code, length: { is: 4 }, exclusion: { in: ["0000"] }, allow_nil: true
        \\  validate :not_admin
        \\  validate do |account|
        \\    account.errors.add(:base, "teams of one are not allowed") if account.team == "solo"
        \\  end
        \\
        \\  def not_admin
        \\    errors.add(:handle, :invalid) if handle == "admin"
        \\  end
        \\end
        \\
        \\a = Account.new(handle: "x", email: "nope", age: 12.5, plan: "gold", code: "123")
        \\p a.valid?
        \\p a.invalid?
        \\p a.errors.full_messages
        \\p a.errors.messages
        \\p a.errors[:handle]
        \\p a.errors[:team]
        \\p [a.errors.count, a.errors.any?, a.errors.empty?, a.errors.include?(:age), a.errors.include?(:team)]
        \\p a.errors.attribute_names
        \\p a.errors.full_messages_for(:email)
        \\a.errors.each { |attr, message| p [attr, message] }
        \\p a.errors
        \\
        \\a.assign_attributes(handle: "admin", age: "old", plan: "", code: "0000", team: "solo")
        \\p a.valid?
        \\p a.errors.full_messages
        \\
        \\a.assign_attributes(handle: "ada", email: "ada@example.com", age: "40", code: nil, team: "red")
        \\p a.save
        \\p a.errors.empty?
        \\p a.persisted?
        \\
        \\twin = Account.new(handle: "twin", email: "ada@example.com", team: "red")
        \\p twin.save
        \\p twin.errors.full_messages
        \\twin.team = "blue"
        \\p twin.save
        \\p a.update(age: 17)
        \\p a.errors.full_messages
        \\p Account.find(a.id).age
        \\p a.update(age: 18)
        \\
        \\begin
        \\  Account.create!(handle: "")
        \\rescue Fola::DB::RecordInvalid => e
        \\  p e.message
        \\  p e.is_a?(Fola::DB::Error)
        \\end
        \\begin
        \\  a.update!(age: 200)
        \\rescue Fola::DB::RecordInvalid => e
        \\  p e.message
        \\end
        \\begin
        \\  Account.new(handle: "x").save!
        \\rescue Fola::DB::RecordInvalid => e
        \\  p e.message
        \\end
        \\skipped = Account.new(handle: "")
        \\p skipped.save(validate: false)
        \\p skipped.persisted?
        \\p Account.count
        \\
        \\e = Account.new.errors
        \\p e.add(:email, :taken)
        \\p e.add(:base, "Something is off")
        \\p e.add(:plan)
        \\p e.full_messages
        \\e.clear
        \\p e.size
        \\
        \\begin
        \\  Account.validates :handle, sparkly: true
        \\rescue ArgumentError => err
        \\  p err.message
        \\end
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\false
        \\true
        \\["Handle is too short (minimum is 2 characters)", "Email needs an @", "Age must be an integer", "Plan is not included in the list", "Code is the wrong length (should be 4 characters)"]
        \\{:handle=>["is too short (minimum is 2 characters)"], :email=>["needs an @"], :age=>["must be an integer"], :plan=>["is not included in the list"], :code=>["is the wrong length (should be 4 characters)"]}
        \\["is too short (minimum is 2 characters)"]
        \\[]
        \\[5, true, false, true, false]
        \\[:handle, :email, :age, :plan, :code]
        \\["Email needs an @"]
        \\[:handle, "is too short (minimum is 2 characters)"]
        \\[:email, "needs an @"]
        \\[:age, "must be an integer"]
        \\[:plan, "is not included in the list"]
        \\[:code, "is the wrong length (should be 4 characters)"]
        \\#<Fola::DB::Errors ["Handle is too short (minimum is 2 characters)", "Email needs an @", "Age must be an integer", "Plan is not included in the list", "Code is the wrong length (should be 4 characters)"]>
        \\false
        \\["Email needs an @", "Age is not a number", "Code is reserved", "Handle is invalid", "teams of one are not allowed"]
        \\true
        \\true
        \\true
        \\false
        \\["Email has already been taken"]
        \\true
        \\false
        \\["Age must be greater than or equal to 18"]
        \\40
        \\true
        \\"Validation failed: Handle can't be blank, Handle is too short (minimum is 2 characters), Email needs an @"
        \\true
        \\"Validation failed: Age must be less than 130"
        \\"Validation failed: Handle is too short (minimum is 2 characters), Email needs an @"
        \\true
        \\true
        \\3
        \\"has already been taken"
        \\"Something is off"
        \\"is invalid"
        \\["Email has already been taken", "Something is off", "Plan is invalid"]
        \\0
        \\"Unknown validator: 'sparkly'"
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::DB scopes refine relations, chain, and take arguments" {
    try requireSqlite();
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/db'
        \\Fola::DB.connect(":memory:")
        \\Fola::DB.execute("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, age INTEGER, active BOOLEAN DEFAULT 1)")
        \\Fola::DB.execute("CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id INTEGER, title TEXT, published BOOLEAN DEFAULT 0)")
        \\class User < Fola::DB::Model
        \\  has_many :posts
        \\  scope :active do
        \\    where(active: true)
        \\  end
        \\  scope(:older_than) { |age| where("age > ?", age) }
        \\  scope(:by_name) { order(:name) }
        \\  scope(:nothing) { nil }
        \\  def self.adults
        \\    where("age >= ?", 18)
        \\  end
        \\end
        \\class Post < Fola::DB::Model
        \\  belongs_to :user
        \\  scope(:published) { where(published: true) }
        \\  scope(:titled) { |t| where(title: t) }
        \\end
        \\ada = User.create(name: "ada", age: 36)
        \\User.create(name: "bob", age: 15)
        \\User.create(name: "cy", age: 52, active: false)
        \\User.create(name: "di", age: 20)
        \\
        \\p User.active.by_name.pluck(:name)
        \\p User.older_than(18).by_name.pluck(:name)
        \\p User.active.older_than(18).by_name.pluck(:name)
        \\p User.where(name: ["ada", "cy"]).active.pluck(:name)
        \\p User.active.adults.by_name.pluck(:name)
        \\p User.by_name.limit(2).active.pluck(:name)
        \\p User.nothing.count
        \\p User.active.older_than(30).to_sql
        \\p User.active.merge(User.older_than(30)).pluck(:name)
        \\
        \\ada.posts.create(title: "draft")
        \\ada.posts.create(title: "live", published: true)
        \\p ada.posts.published.pluck(:title)
        \\p ada.posts.published.titled("live").count
        \\p ada.posts.titled("draft").published.count
        \\p Post.published.count
        \\live = ada.posts.published.create(title: "new")
        \\p [live.user_id, live.published]
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\["ada", "bob", "di"]
        \\["ada", "cy", "di"]
        \\["ada", "di"]
        \\["ada"]
        \\["ada", "di"]
        \\["ada", "bob"]
        \\4
        \\"SELECT * FROM "users" WHERE ("active" = ?) AND (age > ?)"
        \\["ada"]
        \\["live"]
        \\1
        \\0
        \\1
        \\[1, true]
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::DB migrations create, alter, and reverse the schema and record their versions" {
    try requireSqlite();
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/db'
        \\Fola::DB.connect(":memory:")
        \\
        \\class CreateTeams < Fola::DB::Migration
        \\  def change
        \\    create_table :teams do |t|
        \\      t.string :name, null: false, limit: 40
        \\      t.timestamps
        \\    end
        \\  end
        \\end
        \\class CreatePlayers < Fola::DB::Migration
        \\  def change
        \\    create_table :players do |t|
        \\      t.references :team, foreign_key: true
        \\      t.string :name, :nickname
        \\      t.integer :goals, default: 0
        \\      t.decimal :rating, precision: 4, scale: 1
        \\      t.boolean :captain, default: false
        \\      t.text :bio, default: "it's me"
        \\    end
        \\    add_index :players, [:team_id, :name], unique: true
        \\  end
        \\end
        \\class AddCountry < Fola::DB::Migration
        \\  self.version = "2026_03"
        \\  def change
        \\    add_column :players, :country, :string, default: "KE"
        \\    add_index :players, :country
        \\    rename_column :players, :nickname, :alias
        \\  end
        \\end
        \\class Backfill < Fola::DB::Migration
        \\  def up
        \\    execute("UPDATE players SET country = ?", "TZ")
        \\  end
        \\  def down
        \\    execute("UPDATE players SET country = 'KE'")
        \\  end
        \\end
        \\class Unsafe < Fola::DB::Migration
        \\  def change
        \\    execute("DELETE FROM players")
        \\  end
        \\end
        \\
        \\all = [CreateTeams, CreatePlayers, AddCountry, Backfill]
        \\p Fola::DB.migrate(all)
        \\p Fola::DB.migrate(all)
        \\p Fola::DB.execute("SELECT version FROM schema_migrations ORDER BY version").map { |r| r["version"] }
        \\p AddCountry.version
        \\p CreateTeams.version
        \\p Fola::DB.execute("SELECT sql FROM sqlite_master WHERE name = 'players'")[0]["sql"]
        \\p Fola::DB.execute("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'players' ORDER BY name").map { |r| r["name"] }
        \\
        \\class Team < Fola::DB::Model
        \\  has_many :players
        \\end
        \\class Player < Fola::DB::Model
        \\  belongs_to :team
        \\end
        \\p Player.column_names
        \\reds = Team.create(name: "Reds")
        \\p [reds.created_at.size, reds.created_at == reds.updated_at]
        \\pele = reds.players.create(name: "Pele")
        \\p [pele.goals, pele.captain, pele.bio, pele.country, pele.alias]
        \\begin
        \\  Team.create(name: nil)
        \\rescue SQLite3::ConstraintException => e
        \\  p e.message
        \\end
        \\
        \\p Fola::DB.rollback(all, steps: 2)
        \\Player.reset_column_information
        \\p Player.column_names
        \\p Fola::DB.execute("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'players' ORDER BY name").map { |r| r["name"] }
        \\p Fola::DB.migrate(all)
        \\p Player.column_names
        \\p Player.first.country
        \\
        \\begin
        \\  Unsafe.migrate(:down)
        \\rescue Fola::DB::IrreversibleMigration => e
        \\  p e.message
        \\end
        \\p Player.count
        \\class Broken < Fola::DB::Migration
        \\  def change
        \\    create_table :ghosts do |t|
        \\      t.string :name
        \\    end
        \\    add_column :nowhere, :x, :integer
        \\  end
        \\end
        \\begin
        \\  Fola::DB.migrate(Broken)
        \\rescue SQLite3::SQLException => e
        \\  p e.message
        \\end
        \\p Fola::DB.execute("SELECT name FROM sqlite_master WHERE name = 'ghosts'")
        \\p Fola::DB.execute("SELECT version FROM schema_migrations WHERE version = 'Broken'")
        \\class Tweak < Fola::DB::Migration
        \\  def change
        \\    p reverting?
        \\    p table_exists?(:players)
        \\    p column_exists?(:players, :alias)
        \\    p index_exists?(:players, :country)
        \\  end
        \\end
        \\Tweak.migrate
        \\Tweak.migrate(:down)
        \\begin
        \\  Fola::DB.migrate(Team)
        \\rescue TypeError => e
        \\  p e.message
        \\end
        \\p Fola::DB.rollback(all, steps: 10)
        \\p Fola::DB.execute("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name").map { |r| r["name"] }
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\["CreateTeams", "CreatePlayers", "2026_03", "Backfill"]
        \\[]
        \\["2026_03", "Backfill", "CreatePlayers", "CreateTeams"]
        \\"2026_03"
        \\"CreateTeams"
        \\"CREATE TABLE "players" ("id" INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, "team_id" INTEGER REFERENCES "teams" ("id"), "name" VARCHAR, "alias" VARCHAR, "goals" INTEGER DEFAULT 0, "rating" DECIMAL(4, 1), "captain" BOOLEAN DEFAULT 0, "bio" TEXT DEFAULT 'it''s me', "country" VARCHAR DEFAULT 'KE')"
        \\["index_players_on_country", "index_players_on_team_id", "index_players_on_team_id_and_name"]
        \\["id", "team_id", "name", "alias", "goals", "rating", "captain", "bio", "country"]
        \\[19, true]
        \\[0, false, "it's me", "KE", nil]
        \\"NOT NULL constraint failed: teams.name"
        \\["Backfill", "2026_03"]
        \\["id", "team_id", "name", "nickname", "goals", "rating", "captain", "bio"]
        \\["index_players_on_team_id", "index_players_on_team_id_and_name"]
        \\["2026_03", "Backfill"]
        \\["id", "team_id", "name", "alias", "goals", "rating", "captain", "bio", "country"]
        \\"TZ"
        \\"execute is irreversible; define up and down instead of change"
        \\1
        \\"no such table: nowhere"
        \\[]
        \\[]
        \\false
        \\true
        \\true
        \\true
        \\true
        \\true
        \\true
        \\true
        \\"expected a Fola::DB::Migration subclass, got Team"
        \\["Backfill", "2026_03", "CreatePlayers", "CreateTeams"]
        \\["schema_migrations", "sqlite_sequence"]
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::DB connection pool leases a connection per thread and times out when exhausted" {
    try requireSqlite();
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = try FileTestDir.init(arena);
    defer tmp.deinit();
    const source = try tmp.script(arena,
        \\path = dir + "/pool.db"
        \\require 'fola/db'
        \\memory = Fola::DB.connect(":memory:", pool: 4)
        \\p memory.size
        \\p Fola::DB.pool.equal?(memory)
        \\Fola::DB.connect(path, pool: 2, checkout_timeout: 0.5)
        \\p Fola::DB.pool
        \\Fola::DB.execute("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)")
        \\class Item < Fola::DB::Model
        \\end
        \\Item.create(name: "main")
        \\mine = Fola::DB.connection
        \\p mine.equal?(Fola::DB.connection)
        \\p Fola::DB.pool.stat
        \\
        \\# Each thread leases its own connection.
        \\theirs = Thread.new do
        \\  Item.create(name: "thread")
        \\  Fola::DB.connection
        \\end.value
        \\p theirs.equal?(mine)
        \\p Item.count
        \\p Fola::DB.pool.stat
        \\
        \\# A finished thread's connection goes back to the pool when it runs short.
        \\spare = Fola::DB.pool.checkout
        \\p spare.equal?(theirs)
        \\begin
        \\  Fola::DB.pool.checkout
        \\rescue Fola::DB::ConnectionTimeoutError => e
        \\  p e.message
        \\end
        \\
        \\# A checkout waits for another thread to check one in.
        \\Thread.new do
        \\  sleep 0.02
        \\  Fola::DB.pool.checkin(spare)
        \\end
        \\p Thread.new { Fola::DB.with_connection { |c| Item.count } }.value
        \\p Fola::DB.pool.stat
        \\
        \\# with_connection on a thread that has a connection yields that one.
        \\Fola::DB.with_connection { |c| p c.equal?(mine) }
        \\Fola::DB.release_connection
        \\p Fola::DB.pool.stat
        \\Fola::DB.with_connection { |c| p Item.where(name: "thread").count }
        \\p Fola::DB.pool.stat
        \\begin
        \\  Fola::DB.pool.checkin(SQLite3::Database.new(":memory:"))
        \\rescue Fola::DB::Error => e
        \\  p e.message
        \\end
        \\
        \\Fola::DB.disconnect
        \\p Fola::DB.connected?
        \\begin
        \\  Item.count
        \\rescue Fola::DB::ConnectionNotEstablished => e
        \\  p e.message
        \\end
        \\db = SQLite3::Database.new(":memory:")
        \\Fola::DB.connection = db
        \\p Fola::DB.connection.equal?(db)
        \\p Fola::DB.pool.size
        \\
    );
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\1
        \\true
        \\#<Fola::DB::ConnectionPool size: 2, connections: 1, busy: 0, idle: 1>
        \\true
        \\{:size=>2, :connections=>1, :busy=>1, :idle=>0, :checkout_timeout=>0.5}
        \\false
        \\2
        \\{:size=>2, :connections=>2, :busy=>2, :idle=>0, :checkout_timeout=>0.5}
        \\true
        \\"could not obtain a connection from the pool within 0.5 seconds; all 2 connections are in use"
        \\2
        \\{:size=>2, :connections=>2, :busy=>1, :idle=>1, :checkout_timeout=>0.5}
        \\true
        \\{:size=>2, :connections=>2, :busy=>0, :idle=>2, :checkout_timeout=>0.5}
        \\1
        \\{:size=>2, :connections=>2, :busy=>0, :idle=>2, :checkout_timeout=>0.5}
        \\"the connection does not belong to this pool"
        \\false
        \\"no database connection; call Fola::DB.connect first"
        \\true
        \\1
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::CLI parses commands, options, and arguments" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/cli'
        \\class MyCLI < Fola::CLI::Base
        \\  program_name "app"
        \\  class_option :verbose, type: :boolean, aliases: "-v", desc: "Print more"
        \\
        \\  desc "greet NAME", "Greet someone"
        \\  option :formal, type: :boolean, default: false
        \\  option :times, type: :numeric, default: 1, aliases: "-t"
        \\  def greet(name)
        \\    greeting = options[:formal] ? "Good day" : "Hello"
        \\    (greeting).to_s + ", " + (name).to_s + "! x" + (options[:times]).to_s + " v=" + (options.key?(:verbose) ? (options[:verbose] ? "on" : "off") : "unset")
        \\  end
        \\
        \\  desc "tag FIRST [SECOND]", "Tag things"
        \\  option :tags, type: :array
        \\  option :env, type: :hash
        \\  option :level, enum: ["low", "high"], default: "low"
        \\  option :ratio, type: :numeric
        \\  option :dry_run, type: :boolean
        \\  def tag(first, second = "none")
        \\    [first, second, options, args]
        \\  end
        \\
        \\  def tail
        \\    "tailing"
        \\  end
        \\
        \\  no_commands do
        \\    def helper
        \\      "not a command"
        \\    end
        \\  end
        \\end
        \\p MyCLI.start(["greet", "Ada"])
        \\p MyCLI.start(["greet", "--formal", "Ada"])
        \\p MyCLI.start(["greet", "Ada", "--no-formal", "-t", "3"])
        \\p MyCLI.start(["greet", "--times=2.5", "Ada", "--formal=false"])
        \\p MyCLI.start(["gr", "Ada", "-v"])
        \\p MyCLI.start(["tag", "a", "--tags", "x", "y", "--env", "k:v", "--level", "high", "--ratio", "-0.5", "--dry-run"])
        \\p MyCLI.start(["tag", "--", "--a", "-b"])
        \\p MyCLI.start(["tail"])
        \\p MyCLI.start(["greet"])
        \\p MyCLI.start(["greet", "a", "b"])
        \\p MyCLI.start(["greet", "Ada", "--times", "many"])
        \\p MyCLI.start(["greet", "Ada", "--bogus", "-x"])
        \\p MyCLI.start(["tag", "a", "--level", "mid"])
        \\p MyCLI.start(["tag", "a", "--env", "oops"])
        \\p MyCLI.start(["nope"])
        \\p MyCLI.start(["ta"])
        \\p MyCLI.start(["helper"])
        \\p MyCLI.all_commands.keys
        \\p MyCLI.commands["greet"].usage, MyCLI.commands["greet"].description
        \\o = MyCLI.commands["greet"].options[1]
        \\p o.name, o.type, o.default, o.aliases, o.switch_name, o.usage, o.required?
        \\
    ;
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\"Hello, Ada! x1 v=unset"
        \\"Good day, Ada! x1 v=unset"
        \\"Hello, Ada! x3 v=unset"
        \\"Hello, Ada! x2.5 v=unset"
        \\"Hello, Ada! x1 v=on"
        \\["a", "none", {:tags=>["x", "y"], :env=>{"k"=>"v"}, :level=>"high", :ratio=>-0.5, :dry_run=>true}, ["a"]]
        \\["--a", "-b", {:level=>"low"}, ["--a", "-b"]]
        \\"tailing"
        \\ERROR: "app greet" was called with no arguments
        \\Usage: "app greet NAME"
        \\nil
        \\ERROR: "app greet" was called with arguments ["a", "b"]
        \\Usage: "app greet NAME"
        \\nil
        \\Expected numeric value for '--times'; got "many"
        \\nil
        \\Unknown switches "--bogus, -x"
        \\nil
        \\Expected '--level' to be one of low, high; got mid
        \\nil
        \\Expected key:value pairs for '--env'; got "oops"
        \\nil
        \\Could not find command "nope".
        \\nil
        \\Ambiguous command ta matches [tag, tail]
        \\nil
        \\Could not find command "helper".
        \\nil
        \\["greet", "tag", "tail"]
        \\"greet NAME"
        \\"Greet someone"
        \\:times
        \\:numeric
        \\1
        \\["-t"]
        \\"--times"
        \\"-t, [--times=N]"
        \\false
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::CLI help, subcommands, map, default_command, and errors" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/cli'
        \\class Remote < Fola::CLI::Base
        \\  desc "add NAME URL", "Add a remote"
        \\  option :fetch, type: :boolean, aliases: "-f", desc: "Fetch after adding"
        \\  def add(name, url)
        \\    "added " + (name).to_s + " " + (url).to_s + " fetch=" + (options.key?(:fetch) ? (options[:fetch] ? "on" : "off") : "unset")
        \\  end
        \\
        \\  desc "list", "List remotes"
        \\  def list
        \\    "origin"
        \\  end
        \\end
        \\
        \\class Git < Fola::CLI::Base
        \\  program_name "git"
        \\  class_option :quiet, type: :boolean, aliases: "-q", desc: "Say less"
        \\  map "-V" => :version, "st" => :status
        \\  default_command :status
        \\
        \\  desc "status", "Show the working tree status"
        \\  def status
        \\    "clean"
        \\  end
        \\
        \\  desc "version", "Print the version"
        \\  def version
        \\    "1.0"
        \\  end
        \\
        \\  desc "commit", "Record changes"
        \\  long_desc "Record changes to the repository.\nWith a message.\n"
        \\  option :message, type: :string, required: true, aliases: "-m", desc: "The message"
        \\  option :author, banner: "WHO"
        \\  option :level, type: :numeric, enum: [1, 2], default: 1
        \\  def commit
        \\    "committed: " + (options[:message]).to_s
        \\  end
        \\
        \\  desc "remote SUBCOMMAND", "Manage remotes"
        \\  subcommand "remote", Remote
        \\end
        \\
        \\class Git2 < Git
        \\  desc "extra", "Inherited CLI extra"
        \\  def extra
        \\    "extra " + (options.key?(:quiet) ? (options[:quiet] ? "on" : "off") : "unset")
        \\  end
        \\end
        \\
        \\p Git.start([])
        \\p Git.start(["-V"])
        \\p Git.start(["st"])
        \\p Git.start(["commit", "-m", "hi"])
        \\p Git.start(["commit"])
        \\p Git.start(["commit", "--message"])
        \\p Git.start(["remote", "add", "origin", "http://x", "-f"])
        \\p Git.start(["remote", "list"])
        \\p Git.start(["remote", "add", "x"])
        \\Git.start(["help"])
        \\Git.start(["help", "commit"])
        \\Git.start(["commit", "--help"])
        \\Git.start(["help", "remote"])
        \\Git.start(["help", "remote", "add"])
        \\Git.start(["help", "help"])
        \\Git.start(["remote"])
        \\p Git2.start(["extra", "-q"])
        \\p Git2.start(["version"])
        \\p Git2.commands.keys
        \\begin
        \\  Fola::CLI::Base.start([])
        \\rescue NotImplementedError => e
        \\  p e.message
        \\end
        \\class Bad < Fola::CLI::Base
        \\  begin
        \\    option :x, type: :weird
        \\  rescue ArgumentError => e
        \\    p e.message
        \\  end
        \\  begin
        \\    option :x, colour: 1
        \\  rescue ArgumentError => e
        \\    p e.message
        \\  end
        \\  begin
        \\    option :x, type: :numeric, default: "a"
        \\  rescue ArgumentError => e
        \\    p e.message
        \\  end
        \\end
        \\p Fola::CLI::UnknownCommandError.ancestors.include?(Fola::CLI::Error)
        \\class Boom < Fola::CLI::Base
        \\  def go
        \\    raise Fola::CLI::Error, "custom failure"
        \\  end
        \\end
        \\p Boom.start(["go"])
        \\
    ;
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\"clean"
        \\"1.0"
        \\"clean"
        \\"committed: hi"
        \\No value provided for required options '--message'
        \\nil
        \\No value provided for option '--message'
        \\nil
        \\"added origin http://x fetch=on"
        \\"origin"
        \\ERROR: "git remote add" was called with arguments ["x"]
        \\Usage: "git remote add NAME URL"
        \\nil
        \\Commands:
        \\  git commit             # Record changes
        \\  git help [COMMAND]     # Describe available commands or one specific command
        \\  git remote SUBCOMMAND  # Manage remotes
        \\  git status             # Show the working tree status
        \\  git version            # Print the version
        \\
        \\Options:
        \\  -q, [--quiet], [--no-quiet]  # Say less
        \\
        \\Usage:
        \\  git commit
        \\
        \\Options:
        \\  -m, --message=MESSAGE        # The message
        \\  [--author=WHO]
        \\  [--level=N]                  # Default: 1
        \\                               # Possible values: 1, 2
        \\  -q, [--quiet], [--no-quiet]  # Say less
        \\
        \\Record changes to the repository.
        \\With a message.
        \\Usage:
        \\  git commit
        \\
        \\Options:
        \\  -m, --message=MESSAGE        # The message
        \\  [--author=WHO]
        \\  [--level=N]                  # Default: 1
        \\                               # Possible values: 1, 2
        \\  -q, [--quiet], [--no-quiet]  # Say less
        \\
        \\Record changes to the repository.
        \\With a message.
        \\Commands:
        \\  git remote add NAME URL    # Add a remote
        \\  git remote help [COMMAND]  # Describe available commands or one specific command
        \\  git remote list            # List remotes
        \\
        \\Usage:
        \\  git remote add NAME URL
        \\
        \\Options:
        \\  -f, [--fetch], [--no-fetch]  # Fetch after adding
        \\
        \\Add a remote
        \\Usage:
        \\  git help [COMMAND]
        \\
        \\Describe available commands or one specific command
        \\Commands:
        \\  git remote add NAME URL    # Add a remote
        \\  git remote help [COMMAND]  # Describe available commands or one specific command
        \\  git remote list            # List remotes
        \\
        \\"extra on"
        \\"1.0"
        \\["extra"]
        \\"Fola::CLI::Base is an abstract class; subclass it to make a CLI"
        \\"option :x has an unknown type; use :boolean, :string, :numeric, :array, or :hash"
        \\"unknown key :colour for option :x; use type:, default:, aliases:, desc:, required:, enum:, or banner:"
        \\"option :x is numeric but its default isn't"
        \\true
        \\custom failure
        \\nil
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::CLI acceptance example" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/cli'
        \\class MyCLI < Fola::CLI::Base
        \\  desc "greet NAME", "Greet someone"
        \\  option :formal, type: :boolean, default: false
        \\  def greet(name)
        \\    options[:formal] ? "Good day" : "Hello"
        \\  end
        \\end
        \\p MyCLI.start(["greet", "Ada"])
        \\p MyCLI.start(["greet", "Ada", "--formal"])
        \\p MyCLI.start(["greet", "--no-formal", "Ada"])
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\"Hello"
        \\"Good day"
        \\"Hello"
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::CLI colors, say, set_color, and tables" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/cli'
        \\color = Fola::CLI::Color
        \\p color.enabled?
        \\p color.colorize("plain", :red)
        \\color.enabled = true
        \\p color.enabled?
        \\puts color.colorize("x", :bold, :red)
        \\puts color.green("ok")
        \\puts color.colorize("none")
        \\p color.strip(color.colorize("x", :blue, :on_white))
        \\p color.width(color.red("日本"))
        \\begin
        \\  color.colorize("x", :purple)
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\
        \\class App < Fola::CLI::Base
        \\  desc "show", "Show things"
        \\  def show
        \\    say "Status: ", :yellow
        \\    say set_color("ready", :green, true)
        \\    say
        \\    print_table([["ada", 36], ["grace", 112, "x"]], indent: 2)
        \\  end
        \\end
        \\App.start(["show"])
        \\color.enabled = nil
        \\p color.enabled?
        \\
        \\t = Fola::CLI::Table.new([["Ada", 36], ["Grace", 112]], headers: ["Name", "Age"], style: :ascii)
        \\t << ["Linus", nil]
        \\t.add_row(["Kay", 2.5])
        \\puts t
        \\p t.size, t.headers
        \\puts Fola::CLI::Table.new([["a", "b"], ["ccc", "d"]], style: :unicode, align: [:center, :right]).to_s
        \\puts Fola::CLI::Table.new([[1, "x"]], headers: ["N", "Word"], style: :markdown, align: {"Word" => :right, 0 => :center})
        \\begin
        \\  Fola::CLI::Table.new([], style: :fancy)
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\
    ;
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\false
        \\"plain"
        \\true
        \\
    ++ "\x1b[1;31mx\x1b[0m\n\x1b[32mok\x1b[0m\n" ++
        \\none
        \\"x"
        \\4
        \\"unknown color or style :purple"
        \\
    ++ "\x1b[33mStatus: \x1b[0m\x1b[32;1mready\x1b[0m\n\n" ++
        \\  ada     36
        \\  grace  112  x
        \\false
        \\+-------+-----+
        \\| Name  | Age |
        \\+-------+-----+
        \\| Ada   |  36 |
        \\| Grace | 112 |
        \\| Linus |     |
        \\| Kay   | 2.5 |
        \\+-------+-----+
        \\4
        \\["Name", "Age"]
        \\┌─────┬───┐
        \\│  a  │ b │
        \\│ ccc │ d │
        \\└─────┴───┘
        \\|  N  | Word |
        \\|:---:|-----:|
        \\|  1  |    x |
        \\"unknown table style :fancy; use :plain, :ascii, :unicode, or :markdown"
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::CLI progress bars and spinners redraw their line" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/cli'
        \\bar = Fola::CLI::ProgressBar.new(total: 4, title: "Copy", width: 8)
        \\p bar.to_s, bar.percent, bar.finished?
        \\bar.advance
        \\bar.advance(2)
        \\print "|"
        \\bar.log("halfway")
        \\bar.progress = 4
        \\p bar.finished?, bar.progress, bar.percent
        \\bar.advance
        \\
        \\items = Fola::CLI::ProgressBar.new(width: 4, format: ":current/:total :bar :percent")
        \\seen = []
        \\items.iterate(1..2) { |i| seen << i }
        \\p seen, items.total
        \\
        \\s = Fola::CLI::Spinner.new("Load", style: :line)
        \\s.spin
        \\s.spin
        \\s.update("Loading more")
        \\p s.frame, s.done?
        \\s.success("Loaded")
        \\p s.done?
        \\s.spin
        \\print "|\n"
        \\
        \\r = Fola::CLI::Spinner.new("Work", frames: ["a", "b"]).run { |sp| sp.spin; 42 }
        \\p r
        \\begin
        \\  Fola::CLI::Spinner.new("Risky").run("nope") { raise "boom" }
        \\rescue => e
        \\  p e.message
        \\end
        \\Fola::CLI::Spinner.new("Quiet").spin.stop
        \\print "|\n"
        \\begin
        \\  Fola::CLI::Spinner.new("x", style: :wobble)
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\begin
        \\  Fola::CLI::ProgressBar.new(total: -1)
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\
    ;
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\"Copy [        ]   0% (0/4)"
        \\0
        \\false
        \\
    ++ "\rCopy [=>      ]  25% (1/4)" ++
        "\rCopy [=====>  ]  75% (3/4)|" ++
        "\rhalfway                   \n" ++
        "\rCopy [=====>  ]  75% (3/4)" ++
        "\rCopy [========] 100% (4/4)\n" ++
        \\true
        \\4
        \\100
        \\
    ++ "\r0/2        0%" ++
        "\r1/2 =>    50%" ++
        "\r2/2 ==== 100%\n" ++
        \\[1, 2]
        \\2
        \\
    ++ "\r| Load\r/ Load\r/ Loading more" ++
        \\"-"
        \\false
        \\
    ++ "\r✔ Loaded      \n" ++
        \\true
        \\|
        \\
    ++ "\ra Work\rb Work\r✔ Work\n" ++
        \\42
        \\
    ++ "\r| Risky\r✖ nope \n" ++
        \\"boom"
        \\
    ++ "\r| Quiet\r       \r|\n" ++
        \\"unknown spinner style :wobble; use :line, :dots, :arrow, :bounce, or :circle"
        \\"total must not be negative (got -1)"
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Fola::CLI generates shell completion" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\require 'fola/cli'
        \\class Remote < Fola::CLI::Base
        \\  desc "add NAME", "Add a remote"
        \\  def add(name)
        \\  end
        \\end
        \\class App < Fola::CLI::Base
        \\  program_name "app"
        \\  class_option :verbose, type: :boolean, aliases: "-v"
        \\  desc "greet NAME", "Greet someone"
        \\  option :level, enum: ["low", "high"]
        \\  def greet(name)
        \\  end
        \\  desc "remote SUBCOMMAND", "Manage remotes"
        \\  subcommand "remote", Remote
        \\end
        \\class Tool < App
        \\  program_name "tool"
        \\  completion_command "completions"
        \\end
        \\script = App.completion(:bash)
        \\p script.include?("\"greet\") words=\"--level --verbose --no-verbose -v --help\" ;;")
        \\p script.include?("\"remote|add\") cmdpath=\"remote add\" ;;")
        \\p script.include?("complete -o default -F _fola_app app")
        \\p App.completion("zsh").start_with?("#compdef app")
        \\p App.completion("fish").include?("complete -c app -n '__fola_app_at \\'greet\\'' -l level -x -a 'low high'")
        \\p App.completion(:bash).include?("\"|completion\")")
        \\begin
        \\  App.completion(:tcsh)
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\Tool.start(["help"])
        \\Tool.start(["completions", "fish"])
        \\Tool.start(["completions"])
        \\Tool.start(["completions", "ksh"])
        \\Tool.start(["completions", "--help"])
        \\Tool.start(["help", "completions"])
        \\
    ;
    var buf: [16384]u8 = undefined;
    const out = try evalPrinted(gpa, runtime_arena.allocator(), source, &buf);
    const expected_head =
        \\true
        \\true
        \\true
        \\true
        \\true
        \\false
        \\"Unknown shell "tcsh"; use bash, zsh, or fish"
        \\Commands:
        \\  tool completions SHELL  # Print a shell completion script (bash, zsh, or fish)
        \\  tool greet NAME         # Greet someone
        \\  tool help [COMMAND]     # Describe available commands or one specific command
        \\  tool remote SUBCOMMAND  # Manage remotes
        \\
        \\Options:
        \\  -v, [--verbose], [--no-verbose]
        \\
        \\# fish completion for tool
        \\
    ;
    try std.testing.expectStringStartsWith(out, expected_head);
    try std.testing.expect(std.mem.indexOf(u8, out, "complete -c tool -n '__fola_tool_at \\'\\'' -a completions -d 'Print a shell completion script (bash, zsh, or fish)'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "complete -c tool -n '__fola_tool_at \\'completions\\'' -a bash\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "complete -c tool -n '__fola_tool_at \\'remote\\'' -a add -d 'Add a remote'\n") != null);
    try std.testing.expectStringEndsWith(out,
        \\ERROR: "tool completions" was called with no arguments
        \\Usage: "tool completions SHELL"
        \\Unknown shell "ksh"; use bash, zsh, or fish
        \\Usage:
        \\  tool completions SHELL
        \\
        \\Print a shell completion script (bash, zsh, or fish)
        \\Usage:
        \\  tool completions SHELL
        \\
        \\Print a shell completion script (bash, zsh, or fish)
        \\
    );
}

//------------------------------------------------------------------------------
// Logging & observability (`require 'fola/logger'`)
//------------------------------------------------------------------------------

/// `output` with each `"timestamp":"..."` value replaced by `T`, so
/// entries compare equal whenever they were written.
fn maskTimestamps(arena: std.mem.Allocator, output: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const marker = "\"timestamp\":\"";
    var rest = output;
    while (std.mem.indexOf(u8, rest, marker)) |i| {
        const start = i + marker.len;
        const end = std.mem.indexOfScalarPos(u8, rest, start, '"') orelse break;
        try out.appendSlice(arena, rest[0..start]);
        try out.append(arena, 'T');
        rest = rest[end..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

test "e2e: Fola::Logger writes structured JSON entries with levels, fields, and child loggers" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'fola/logger'
        \\logger = Fola::Logger.new("myapp")
        \\logger.info "Starting up", version: "1.0.0", env: "production"
        \\p logger.level, logger.info?, logger.debug?
        \\p logger.debug("hidden") { raise "not evaluated" }
        \\logger.level = :debug
        \\logger.debug { "built lazily" }
        \\logger.warn(event: "no message", count: 2, ratio: 0.5, tags: ["a", "b"], ok: true, gone: nil)
        \\logger.log(:fatal, "by name")
        \\logger.add(3, "by number")
        \\logger.info "reserved keys stay", level: "x", message: "y", timestamp: "z"
        \\child = logger.with(request_id: "r-1")
        \\child.error "failed", code: 500
        \\p child.fields, logger.fields
        \\begin
        \\  raise ArgumentError, "bad input"
        \\rescue => e
        \\  logger.error e, user: 7
        \\  logger.warn "wrapped", error: e
        \\end
        \\scoped = Fola::Logger.new("svc", fields: {service: "billing"}, precision: 3)
        \\scoped.info "fields first"
        \\p Fola::Logger.levels
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\{"timestamp":"T","level":"INFO","message":"Starting up","version":"1.0.0","env":"production"}
        \\:info
        \\true
        \\false
        \\false
        \\{"timestamp":"T","level":"DEBUG","message":"built lazily"}
        \\{"timestamp":"T","level":"WARN","message":null,"event":"no message","count":2,"ratio":0.5,"tags":["a","b"],"ok":true,"gone":null}
        \\{"timestamp":"T","level":"FATAL","message":"by name"}
        \\{"timestamp":"T","level":"ERROR","message":"by number"}
        \\{"timestamp":"T","level":"INFO","message":"reserved keys stay"}
        \\{"timestamp":"T","level":"ERROR","message":"failed","request_id":"r-1","code":500}
        \\{"request_id"=>"r-1"}
        \\{}
        \\{"timestamp":"T","level":"ERROR","message":"bad input","error":{"class":"ArgumentError","message":"bad input"},"user":7}
        \\{"timestamp":"T","level":"WARN","message":"wrapped","error":{"class":"ArgumentError","message":"bad input"}}
        \\{"timestamp":"T","level":"INFO","message":"fields first","service":"billing"}
        \\[:debug, :info, :warn, :error, :fatal]
        \\
    , try maskTimestamps(arena, try evalPrinted(gpa, arena, source, &buf)));
}

test "e2e: Fola::Logger timestamps are UTC ISO 8601 with optional fractions" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'fola/logger'
        \\Fola::Logger.new("a").info "seconds"
        \\Fola::Logger.new("a", precision: 3).info "millis"
        \\
    ;
    var buf: [512]u8 = undefined;
    const out = try evalPrinted(gpa, arena, source, &buf);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
    const expected_lens = [_]usize{ "2024-01-15T10:30:00Z".len, "2024-01-15T10:30:00.000Z".len };
    for (expected_lens) |len| {
        const line = lines.next().?;
        const prefix = "{\"timestamp\":\"";
        try std.testing.expect(std.mem.startsWith(u8, line, prefix));
        const stamp = line[prefix.len .. prefix.len + len];
        try std.testing.expectEqual(@as(u8, 'T'), stamp[10]);
        try std.testing.expectEqual(@as(u8, 'Z'), stamp[len - 1]);
        try std.testing.expectEqual(@as(u8, '"'), line[prefix.len + len]);
    }
}

test "e2e: Fola::Logger text format, global level, and argument errors" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'fola/logger'
        \\text = Fola::Logger.new("myapp", format: :text, fields: {region: "eu"})
        \\text.warn "Disk low", free: "1 GB", pct: 3, path: "/var"
        \\Fola::Logger.new(nil, format: :text).info "anonymous"
        \\p Fola::Logger.level
        \\follower = Fola::Logger.new("f")
        \\pinned = Fola::Logger.new("p", level: :debug, format: :text)
        \\Fola::Logger.level = :error
        \\p follower.warn("dropped")
        \\p pinned.warn("kept")
        \\pinned.level = nil
        \\p pinned.level
        \\def rejects
        \\  yield
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\rejects { Fola::Logger.new("x", level: :loud) }
        \\rejects { Fola::Logger.new("x", level: 9) }
        \\rejects { Fola::Logger.new("x", colour: true) }
        \\rejects { Fola::Logger.new("x", format: :xml) }
        \\rejects { Fola::Logger.new("x", max_size: 10) }
        \\rejects { Fola::Logger.new("x", output: :stderr) }
        \\
    ;
    var buf: [2048]u8 = undefined;
    const out = try evalPrinted(gpa, arena, source, &buf);
    // Text lines start with the timestamp; drop it.
    var masked: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (line.len > 21 and line[4] == '-' and line[19] == 'Z') {
            try masked.appendSlice(arena, "T");
            try masked.appendSlice(arena, line[20..]);
        } else try masked.appendSlice(arena, line);
        try masked.append(arena, '\n');
    }
    try std.testing.expectEqualStrings(
        \\T WARN myapp: Disk low region=eu free="1 GB" pct=3 path=/var
        \\T INFO anonymous
        \\:info
        \\false
        \\T WARN p: kept
        \\true
        \\:error
        \\"invalid log level: loud"
        \\"invalid log level: 9"
        \\"unknown keyword: :colour"
        \\"format must be :json or :text"
        \\"max_size needs a file output"
        \\"output must be :stdout or a file path"
        \\
        \\
    , masked.items);
}

test "e2e: Fola::Logger takes its default level from FOLA_LOG_LEVEL" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("FOLA_LOG_LEVEL", "WARNING");
    const source =
        \\require 'fola/logger'
        \\p Fola::Logger.level
        \\log = Fola::Logger.new("app")
        \\p log.info("quiet"), log.info?, log.warn?
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(":warn\nfalse\nfalse\ntrue\n", try evalPrintedWithProcess(gpa, arena, source, &buf, &environ, &.{}));
}

test "e2e: Fola::Logger appends to a file and rotates it by size" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_dir = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const script =
        \\require 'fola/logger'
        \\path = dir + "/app.log"
        \\log = Fola::Logger.new("app", output: path, max_size: 120, max_files: 2)
        \\p log.output == path
        \\# Each entry is about 75 bytes, so every write after the first rotates.
        \\4.times { |i| log.info "entry", n: i }
        \\p File.exist?(path), File.exist?(path + ".1"), File.exist?(path + ".2"), File.exist?(path + ".3")
        \\p File.read(path).include?("\"n\":3"), File.read(path + ".1").include?("\"n\":2"), File.read(path + ".2").include?("\"n\":1")
        \\p log.rotate, File.exist?(path), File.read(path + ".1").include?("\"n\":3")
        \\plain = Fola::Logger.new("plain", output: dir + "/plain.log")
        \\3.times { plain.info "kept" }
        \\p File.read(dir + "/plain.log").split("\n").size
        \\p Fola::Logger.new("std").rotate
        \\
    ;
    const source = try std.mem.concat(arena, u8, &.{ "dir = \"", log_dir, "\"\n", script });
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\true
        \\true
        \\true
        \\true
        \\false
        \\true
        \\true
        \\true
        \\true
        \\false
        \\true
        \\3
        \\false
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Fola::Telemetry nests spans, records exceptions, and correlates log entries" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'fola/logger'
        \\Fola::Telemetry.configure(service_name: "shop")
        \\p Fola::Telemetry.exporter, Fola::Telemetry.service_name, Fola::Telemetry.current_span
        \\logger = Fola::Logger.new("shop")
        \\tracer = Fola::Telemetry.tracer("checkout", version: "1.2")
        \\p tracer.name, tracer.version
        \\outer_id = nil
        \\result = tracer.in_span("order", attributes: {"order.id" => 42, tier: :gold}, kind: :server) do |span|
        \\  outer_id = span.span_id
        \\  p span.recording?, span.kind, Fola::Telemetry.current_span.span_id == span.span_id
        \\  p span.trace_id.size, span.span_id.size, span.parent_span_id
        \\  p Fola::Telemetry.traceparent == "00-" + span.trace_id + "-" + span.span_id + "-01"
        \\  tracer.in_span("charge") do |inner|
        \\    inner.set_attribute("amount", 9.5).add_event("charged", attributes: {card: "visa"})
        \\    inner["retries"] = [1, 2]
        \\    p inner.parent_span_id == span.span_id, inner.trace_id == span.trace_id
        \\  end
        \\  :done
        \\end
        \\p result, Fola::Telemetry.current_span
        \\begin
        \\  Fola::Telemetry.in_span("failing") { raise ArgumentError, "nope" }
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\spans = Fola::Telemetry.finished_spans
        \\p spans.map(&:name)
        \\charge = spans[0]
        \\order = spans[1]
        \\failing = spans[2]
        \\p order.span_id == outer_id, order.finished?, order.duration >= 0, order.status
        \\p order.attributes, charge.attributes
        \\p charge.events.map { |e| [e["name"], e["attributes"]] }
        \\p failing.status, failing.status_message, failing.events[0]["attributes"]
        \\p failing.parent_span_id, failing.trace_id == order.trace_id
        \\# Logs inside a span carry its ids.
        \\Fola::Telemetry.in_span("logged") do |s|
        \\  logger.info "inside"
        \\end
        \\# A manual span, a remote parent, and status and changes after the end.
        \\manual = Fola::Telemetry.start_span("manual", parent: "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
        \\p manual.trace_id, manual.parent_span_id, Fola::Telemetry.current_span
        \\manual.set_status(:ok, "fine").finish
        \\manual.set_attribute(:late, 1).finish
        \\p manual.status, manual.status_message, manual.attributes, Fola::Telemetry.finished_spans.size
        \\p manual.to_h.keys
        \\begin
        \\  Fola::Telemetry.start_span("bad", parent: "00-zz-01")
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\Fola::Telemetry.reset
        \\p Fola::Telemetry.finished_spans, Fola::Telemetry.service_name
        \\
    ;
    var buf: [8192]u8 = undefined;
    const out = try evalPrinted(gpa, arena, source, &buf);
    // The log entry's ids are random; check them against the span's, then
    // compare the rest.
    const log_start = std.mem.indexOf(u8, out, "{\"timestamp\"").?;
    const log_end = std.mem.indexOfScalarPos(u8, out, log_start, '\n').?;
    const entry = out[log_start..log_end];
    try std.testing.expect(std.mem.indexOf(u8, entry, "\"message\":\"inside\",\"trace_id\":\"") != null);
    const rest = try std.mem.concat(arena, u8, &.{ out[0..log_start], out[log_end + 1 ..] });
    try std.testing.expectEqualStrings(
        \\:memory
        \\"shop"
        \\nil
        \\"checkout"
        \\"1.2"
        \\true
        \\:server
        \\true
        \\32
        \\16
        \\nil
        \\true
        \\true
        \\true
        \\:done
        \\nil
        \\"nope"
        \\["charge", "order", "failing"]
        \\true
        \\true
        \\true
        \\:unset
        \\{"order.id"=>42, "tier"=>"gold"}
        \\{"amount"=>9.5, "retries"=>[1, 2]}
        \\[["charged", {"card"=>"visa"}]]
        \\:error
        \\"nope"
        \\{"exception.type"=>"ArgumentError", "exception.message"=>"nope"}
        \\nil
        \\false
        \\"4bf92f3577b34da6a3ce929d0e0e4736"
        \\"00f067aa0ba902b7"
        \\nil
        \\:ok
        \\"fine"
        \\{}
        \\5
        \\["name", "trace_id", "span_id", "parent_span_id", "kind", "start_time_unix_nano", "end_time_unix_nano", "attributes", "events", "status"]
        \\"invalid traceparent - 00-zz-01"
        \\[]
        \\"fola"
        \\
    , rest);
}

test "e2e: Fola::Telemetry exports spans to an OTLP/HTTP collector" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const server = try MockHttpServer.start();
    defer server.stop();
    MockHttpServer.otlp_body_len.store(0, .release);
    const script =
        \\require 'fola/logger'
        \\Fola::Telemetry.configure(service_name: "api", endpoint: "http://127.0.0.1:" + port.to_s, headers: {"x-api-key" => "k"})
        \\p Fola::Telemetry.exporter
        \\web = Fola::Telemetry.tracer("web")
        \\web.in_span("GET /", kind: :server, attributes: {"http.status_code" => 200}) do
        \\  web.in_span("db") { |s| s.add_event("query") }
        \\  # Nothing is sent until the root span ends.
        \\  p Fola::Telemetry.finished_spans.size
        \\end
        \\p Fola::Telemetry.finished_spans.size, Fola::Telemetry.last_export_error
        \\p Fola::Telemetry.flush
        \\# A failed export keeps the spans and raises from an explicit flush.
        \\Fola::Telemetry.configure(endpoint: "http://127.0.0.1:" + port.to_s + "/v1/fail")
        \\Fola::Telemetry.in_span("kept") { }
        \\p Fola::Telemetry.finished_spans.size, Fola::Telemetry.last_export_error
        \\begin
        \\  Fola::Telemetry.flush
        \\rescue Fola::Telemetry::ExportError => e
        \\  p e.message
        \\end
        \\p Fola::Telemetry.to_otlp.start_with?("{\"resourceSpans\":")
        \\
    ;
    const source = try std.fmt.allocPrint(arena, "port = {d}\n{s}", .{ server.port(), script });
    var buf: [1024]u8 = undefined;
    const fail_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/v1/fail/v1/traces", .{server.port()});
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena,
        \\:otlp
        \\1
        \\0
        \\nil
        \\0
        \\1
        \\"HTTP 503 from {s}"
        \\"HTTP 503 from {s}"
        \\true
        \\
    , .{ fail_url, fail_url }), try evalPrinted(gpa, arena, source, &buf));

    // The collector got both spans of the first trace as OTLP/JSON.
    const body = MockHttpServer.otlp_body[0..MockHttpServer.otlp_body_len.load(.acquire)];
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, body, .{});
    const resource = parsed.value.object.get("resourceSpans").?.array.items[0].object;
    const service = resource.get("resource").?.object.get("attributes").?.array.items[0].object;
    try std.testing.expectEqualStrings("service.name", service.get("key").?.string);
    try std.testing.expectEqualStrings("api", service.get("value").?.object.get("stringValue").?.string);
    const scope = resource.get("scopeSpans").?.array.items[0].object;
    try std.testing.expectEqualStrings("web", scope.get("scope").?.object.get("name").?.string);
    const spans = scope.get("spans").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), spans.len);
    const db = spans[0].object;
    const root_span = spans[1].object;
    try std.testing.expectEqualStrings("db", db.get("name").?.string);
    try std.testing.expectEqualStrings(root_span.get("spanId").?.string, db.get("parentSpanId").?.string);
    try std.testing.expectEqualStrings(root_span.get("traceId").?.string, db.get("traceId").?.string);
    try std.testing.expect(root_span.get("parentSpanId") == null);
    try std.testing.expectEqual(@as(i64, 2), root_span.get("kind").?.integer);
    try std.testing.expectEqual(@as(i64, 1), db.get("kind").?.integer);
    const attr = root_span.get("attributes").?.array.items[0].object;
    try std.testing.expectEqualStrings("http.status_code", attr.get("key").?.string);
    try std.testing.expectEqualStrings("200", attr.get("value").?.object.get("intValue").?.string);
    try std.testing.expectEqualStrings("query", db.get("events").?.array.items[0].object.get("name").?.string);
    const start = try std.fmt.parseInt(u64, root_span.get("startTimeUnixNano").?.string, 10);
    const end = try std.fmt.parseInt(u64, root_span.get("endTimeUnixNano").?.string, 10);
    try std.testing.expect(end >= start and start > 0);
}

test "e2e: Fola::Telemetry's stdout exporter prints each finished span" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'fola/logger'
        \\Fola::Telemetry.configure(exporter: :stdout)
        \\Fola::Telemetry.in_span("job", attributes: {queue: "mail"}) { }
        \\p Fola::Telemetry.finished_spans
        \\Fola::Telemetry.configure(exporter: :none)
        \\Fola::Telemetry.in_span("quiet") { }
        \\begin
        \\  Fola::Telemetry.configure(exporter: :zipkin)
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\
    ;
    var buf: [1024]u8 = undefined;
    const out = try evalPrinted(gpa, arena, source, &buf);
    try std.testing.expect(std.mem.startsWith(u8, out, "{\"name\":\"job\",\"trace_id\":\""));
    try std.testing.expect(std.mem.indexOf(u8, out, "\"attributes\":{\"queue\":\"mail\"},\"events\":[],\"status\":{\"code\":\"unset\",\"message\":null}}\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, out, "\n[]\n\"exporter must be :memory, :otlp, :stdout, or :none\"\n"));
}

test "e2e: Fola::Metrics renders counters, gauges, and histograms in Prometheus format" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'fola/metrics'
        \\requests = Fola::Metrics.counter(:http_requests_total, "Requests served")
        \\p requests.increment(labels: {method: "GET", code: 200})
        \\p requests.increment(2, labels: {code: 200, method: "GET"})
        \\requests.inc(labels: {method: "POST", code: 201})
        \\p requests.value(labels: {method: "GET", code: 200}), requests.value(labels: {method: "PUT"})
        \\p Fola::Metrics.counter(:http_requests_total).equal?(requests), Fola::Metrics[:http_requests_total].type
        \\depth = Fola::Metrics.gauge("queue_depth", help: "Jobs waiting")
        \\depth.set 7
        \\depth.decrement
        \\depth.increment(0.5)
        \\p depth.value
        \\Fola::Metrics.gauge(:temperature, "Line one\nline \\ two").set(-3, labels: {room: "a\"b"})
        \\latency = Fola::Metrics.histogram(:latency_seconds, "Latency", buckets: [0.1, 1, Float::INFINITY])
        \\[0.05, 0.1, 0.5, 3].each { |v| latency.observe(v, labels: {route: "/"}) }
        \\p latency.count(labels: {route: "/"}), latency.sum(labels: {route: "/"}), latency.buckets
        \\p latency.time { :timed }, latency.count
        \\Fola::Metrics.histogram(:unused_seconds, buckets: [1])
        \\Fola::Metrics.counter(:empty_total)
        \\p Fola::Metrics.names
        \\puts Fola::Metrics.to_prometheus
        \\def rejects
        \\  yield
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\rejects { requests.increment(-1) }
        \\rejects { Fola::Metrics.gauge(:http_requests_total) }
        \\rejects { Fola::Metrics.counter("bad-name") }
        \\rejects { requests.increment(labels: {"bad-label" => 1}) }
        \\rejects { latency.observe(1, labels: {le: "1"}) }
        \\rejects { Fola::Metrics.histogram(:h, buckets: [2, 1]) }
        \\rejects { requests.increment(lables: {}) }
        \\response = Fola::Metrics.response
        \\p response[0], response[1], response[2][0] == Fola::Metrics.to_prometheus
        \\Fola::Metrics.reset
        \\p Fola::Metrics.names
        \\
    ;
    var buf: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\1
        \\3
        \\3
        \\0
        \\true
        \\:counter
        \\6.5
        \\4
        \\3.65
        \\[0.1, 1]
        \\:timed
        \\1
        \\["http_requests_total", "queue_depth", "temperature", "latency_seconds", "unused_seconds", "empty_total"]
        \\# HELP http_requests_total Requests served
        \\# TYPE http_requests_total counter
        \\http_requests_total{code="200",method="GET"} 3
        \\http_requests_total{code="201",method="POST"} 1
        \\# HELP queue_depth Jobs waiting
        \\# TYPE queue_depth gauge
        \\queue_depth 6.5
        \\# HELP temperature Line one\nline \\ two
        \\# TYPE temperature gauge
        \\temperature{room="a\"b"} -3
        \\# HELP latency_seconds Latency
        \\# TYPE latency_seconds histogram
        \\latency_seconds_bucket{route="/",le="0.1"} 2
        \\latency_seconds_bucket{route="/",le="1"} 3
        \\latency_seconds_bucket{route="/",le="+Inf"} 4
        \\latency_seconds_sum{route="/"} 3.65
        \\latency_seconds_count{route="/"} 4
        \\
    ++ "latency_seconds_bucket{le=\"0.1\"} 1\nlatency_seconds_bucket{le=\"1\"} 1\nlatency_seconds_bucket{le=\"+Inf\"} 1\n" ++
        \\# TYPE unused_seconds histogram
        \\unused_seconds_bucket{le="1"} 0
        \\unused_seconds_bucket{le="+Inf"} 0
        \\unused_seconds_sum 0
        \\unused_seconds_count 0
        \\# TYPE empty_total counter
        \\empty_total 0
        \\
        \\"counters can only increase"
        \\"metric http_requests_total is already registered as a counter"
        \\"invalid metric name - bad-name"
        \\"invalid label name - bad-label"
        \\"histograms reserve the label name - le"
        \\"buckets must be in increasing order"
        \\"unknown keyword: :lables"
        \\200
        \\{"content-type"=>"text/plain; version=0.0.4; charset=utf-8"}
        \\true
        \\[]
        \\
    , try maskHistogramTiming(arena, try evalPrinted(gpa, arena, source, &buf)));
}

/// The timed histogram's unlabeled `_sum` varies; drop that one line.
fn maskHistogramTiming(arena: std.mem.Allocator, output: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, output, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "latency_seconds_sum ") or std.mem.startsWith(u8, line, "latency_seconds_count ")) continue;
        if (!first) try out.append(arena, '\n');
        first = false;
        try out.appendSlice(arena, line);
    }
    return out.items;
}

test "e2e: Fola::Health runs checks and serves liveness through Fola::Web" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'fola/web'
        \\require 'fola/health'
        \\p Fola::Health.status, Fola::Health.healthy?
        \\p Fola::Health.check(:database) { 1 + 1 == 2 }
        \\Fola::Health.check(:cache, critical: false) { raise "cache down" }
        \\p Fola::Health.checks
        \\report = Fola::Health.status
        \\p report["status"], report["checks"].keys
        \\p report["checks"]["database"]["status"], report["checks"]["database"]["duration_ms"] >= 0
        \\cache = report["checks"]["cache"]
        \\p cache["status"], cache["error"], cache["critical"]
        \\app = Fola::Web::Router.new do
        \\  get("/health") { Fola::Health.response }
        \\  get("/metrics") { Fola::Metrics.response }
        \\end
        \\response = Fola::Web.call(app, Fola::Web.env_for("/health"))
        \\p response[0], response[1]["content-type"], JSON.parse(response[2][0])[:status]
        \\Fola::Health.check(:disk) { false }
        \\response = Fola::Web.call(app, Fola::Web.env_for("/health"))
        \\p response[0], JSON.parse(response[2][0])[:checks][:disk][:error], Fola::Health.healthy?
        \\# The module itself is a Rack app.
        \\p Fola::Web.call(Fola::Health, Fola::Web.env_for("/"))[0]
        \\p Fola::Web.call(Fola::Metrics, Fola::Web.env_for("/"))[0]
        \\# Redefining a check replaces it.
        \\Fola::Health.check(:disk) { true }
        \\p Fola::Health.checks, Fola::Health.healthy?, Fola::Health.remove(:cache), Fola::Health.remove(:cache)
        \\p JSON.parse(Fola::Health.to_json)[:status]
        \\Fola::Health.reset
        \\p Fola::Health.checks
        \\begin
        \\  Fola::Health.check(:no_block)
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\
    ;
    var buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\{"status"=>"ok", "checks"=>{}}
        \\true
        \\:database
        \\[:database, :cache]
        \\"degraded"
        \\["database", "cache"]
        \\"ok"
        \\true
        \\"error"
        \\"RuntimeError: cache down"
        \\false
        \\200
        \\"application/json"
        \\"degraded"
        \\503
        \\"check failed"
        \\false
        \\503
        \\200
        \\[:database, :cache, :disk]
        \\true
        \\true
        \\false
        \\"ok"
        \\[]
        \\"Fola::Health.check needs a block"
        \\
    , (try evalPrinted(gpa, arena, source, &buf))[0..]);
}

//------------------------------------------------------------------------------
// Security: sandbox mode, the filesystem jail, network allow lists, taint
// checking and $SAFE levels.
//------------------------------------------------------------------------------

/// A fresh directory under `.zig-cache/tmp`, as a path relative to the cwd.
fn securityTestDir(arena: std.mem.Allocator, tmp: *const std.testing.TmpDir) ![]const u8 {
    return std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
}

test "e2e: Fola::Sandbox acceptance: sandbox mode prevents file deletion and network access" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\require 'fola/sandbox'
        \\require 'fileutils'
        \\require 'socket'
        \\path = dir + "/keep.txt"
        \\File.write(path, "data")
        \\Fola::Sandbox.run do
        \\  begin
        \\    File.delete(path)
        \\  rescue SecurityError => e
        \\    puts e.message
        \\  end
        \\  begin
        \\    FileUtils.rm_f(path)
        \\  rescue SecurityError => e
        \\    puts e.message
        \\  end
        \\  begin
        \\    TCPSocket.new("127.0.0.1", 9)
        \\  rescue SecurityError => e
        \\    puts e.message
        \\  end
        \\  begin
        \\    TCPServer.new("127.0.0.1", 0)
        \\  rescue SecurityError => e
        \\    puts e.message
        \\  end
        \\  p File.read(path)
        \\end
        \\p File.exist?(path)
        \\File.delete(path)
        \\p File.exist?(path)
        \\
    ;
    const source = try std.mem.concat(arena, u8, &.{ "dir = \"", try securityTestDir(arena, &tmp), "\"\n", script });
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\filesystem change denied by sandbox - File.delete
        \\filesystem change denied by sandbox - FileUtils.rm_f
        \\network access denied by sandbox - TCPSocket.new
        \\network access denied by sandbox - TCPServer.new
        \\"data"
        \\true
        \\false
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Fola::Sandbox is read-only, refuses processes and exit, and ends with its block" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\require 'fola/sandbox'
        \\p Fola::Sandbox.enabled?, Fola::Sandbox.writable?, Fola::Sandbox.network
        \\result = Fola::Sandbox.run do
        \\  p Fola::Sandbox.enabled?, Fola::Sandbox.writable?, Fola::Sandbox.network
        \\  # Opening for writing is refused below the File methods, too.
        \\  begin
        \\    File.open(dir + "/new.txt", "w")
        \\  rescue SecurityError => e
        \\    puts e.message == "filesystem change denied by sandbox - " + dir + "/new.txt"
        \\  end
        \\  begin
        \\    Dir.mkdir(dir + "/sub")
        \\  rescue SecurityError => e
        \\    puts e.class.name
        \\  end
        \\  begin
        \\    Process.spawn("true")
        \\  rescue SecurityError => e
        \\    puts e.message
        \\  end
        \\  begin
        \\    exit 1
        \\  rescue SecurityError => e
        \\    puts e.message
        \\  end
        \\  :done
        \\end
        \\p result, Fola::Sandbox.enabled?
        \\begin
        \\  Fola::Sandbox.run { raise "boom" }
        \\rescue => e
        \\  p e.message, Fola::Sandbox.enabled?
        \\end
        \\File.write(dir + "/new.txt", "ok")
        \\p File.read(dir + "/new.txt")
        \\
    ;
    const source = try std.mem.concat(arena, u8, &.{ "dir = \"", try securityTestDir(arena, &tmp), "\"\n", script });
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\false
        \\true
        \\nil
        \\true
        \\false
        \\[]
        \\true
        \\SecurityError
        \\process execution denied by sandbox - spawn
        \\exit denied inside Fola::Sandbox.run - exit
        \\:done
        \\false
        \\"boom"
        \\false
        \\"ok"
        \\
    , try evalPrintedWithProcess(gpa, arena, source, &buf, null, &.{}));
}

test "e2e: Fola::Sandbox root confines file access, through .. and symlinks" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\require 'fola/sandbox'
        \\Dir.mkdir(dir + "/jail")
        \\File.write(dir + "/secret.txt", "secret")
        \\File.write(dir + "/jail/note.txt", "note")
        \\File.symlink("../secret.txt", dir + "/jail/link")
        \\Fola::Sandbox.run(root: dir + "/jail", writable: true) do
        \\  p Fola::Sandbox.root == File.realpath(dir + "/jail"), Fola::Sandbox.writable?
        \\  p File.read(dir + "/jail/note.txt")
        \\  [dir + "/secret.txt", dir + "/jail/../secret.txt", dir + "/jail/link"].each do |path|
        \\    begin
        \\      File.read(path)
        \\    rescue SecurityError => e
        \\      p e.message.start_with?("path outside sandbox root - "), e.message.end_with?("/secret.txt")
        \\    end
        \\  end
        \\  # Outside the root, files look absent.
        \\  p File.exist?(dir + "/secret.txt"), File.exist?(dir + "/jail/note.txt")
        \\  File.write(dir + "/jail/new.txt", "new")
        \\  p File.read(dir + "/jail/new.txt")
        \\  File.delete(dir + "/jail/new.txt")
        \\  begin
        \\    File.delete(dir + "/secret.txt")
        \\  rescue SecurityError => e
        \\    puts e.class.name
        \\  end
        \\  begin
        \\    Fola::Sandbox.run(root: dir) { }
        \\  rescue SecurityError => e
        \\    puts e.class.name
        \\  end
        \\end
        \\p File.read(dir + "/secret.txt")
        \\
    ;
    const source = try std.mem.concat(arena, u8, &.{ "dir = \"", try securityTestDir(arena, &tmp), "\"\n", script });
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\true
        \\true
        \\"note"
        \\true
        \\true
        \\true
        \\true
        \\true
        \\true
        \\false
        \\true
        \\"new"
        \\SecurityError
        \\SecurityError
        \\"secret"
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Fola::Sandbox network allow list and nested policies only tighten" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'fola/sandbox'
        \\require 'socket'
        \\Fola::Sandbox.run(network: ["localhost", "api.example.com:443"]) do
        \\  p Fola::Sandbox.network
        \\  p Fola::Sandbox.allowed_host?("localhost"), Fola::Sandbox.allowed_host?("api.example.com", 80), Fola::Sandbox.allowed_host?("example.com")
        \\  server = TCPServer.new("localhost", 0)
        \\  client = TCPSocket.new("localhost", server.addr[1])
        \\  conn = server.accept
        \\  client.write("hi\n")
        \\  p conn.gets == "hi\n"
        \\  [client, conn, server].each { |s| s.close }
        \\  begin
        \\    TCPSocket.new("example.com", 80)
        \\  rescue SecurityError => e
        \\    puts e.message
        \\  end
        \\  begin
        \\    TCPSocket.new("10.255.255.1", 80)
        \\  rescue SecurityError => e
        \\    puts e.message
        \\  end
        \\  begin
        \\    Fola::Sandbox.run(network: ["example.com"]) { }
        \\  rescue SecurityError => e
        \\    puts e.message
        \\  end
        \\  begin
        \\    Fola::Sandbox.run(writable: true) { }
        \\  rescue SecurityError => e
        \\    puts e.message
        \\  end
        \\  Fola::Sandbox.run(network: false, safe: 1) { p Fola::Sandbox.network, $SAFE }
        \\  p $SAFE
        \\end
        \\p Fola::Sandbox.enabled?, Fola::Sandbox.network
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\["localhost", "api.example.com:443"]
        \\true
        \\false
        \\false
        \\true
        \\network access denied by sandbox - example.com
        \\network access denied by sandbox - 10.255.255.1:80
        \\network access denied by sandbox - example.com
        \\filesystem change denied by sandbox - writable: inside a read-only sandbox
        \\[]
        \\1
        \\0
        \\false
        \\nil
        \\
    , try evalPrintedWithProcess(gpa, arena, source, &buf, null, &.{}));
}

test "e2e: Regexp string anchors, \\h, word boundaries and counted repetition" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\p "ab" =~ /\Aab\z/, "xab" =~ /\Aab\z/, "ab\n".match?(/\Aab\Z/), "ab\n".match?(/\Aab\z/)
        \\p "a cat sat" =~ /\bsat\b/, "concat".match?(/\bcat\b/)
        \\p "id=00ff" =~ /\h{4}\z/, "2026-11-10".match?(/\A\d{4}-\d{2}-\d{2}\z/), "aaaa" =~ /a{2,3}\z/, "a{1" =~ /a{1/
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\0
        \\nil
        \\true
        \\false
        \\6
        \\false
        \\3
        \\true
        \\1
        \\0
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Range bounds, membership, iteration and Enumerable methods" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\r = 1..4
        \\p r, (1...4), r.to_a, (1...4).to_a, r.size, (3..1).to_a
        \\p r.begin, r.end, r.first, r.last, r.min, r.max, r.sum, (1...4).last, r.exclude_end?
        \\p r.include?(4), (1...4).include?(4), r.cover?(2.5), r === 0
        \\p r.all? { |x| x > 0 }, r.any? { |x| x > 3 }, r.count { |x| x > 1 }
        \\p r.map { |x| x * 2 }, r.select { |x| x.even? }, r.reduce(:+), r.sum { |x| x * 10 }
        \\p r.first(2), r.last(2), (1..10).step(3)
        \\r.each { |x| print x }
        \\puts
        \\endless = 1..Float::INFINITY
        \\p endless, endless.first(3), endless.include?(10**9), endless.end
        \\begin
        \\  endless.to_a
        \\rescue RangeError => e
        \\  puts e.message
        \\end
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\1..4
        \\1...4
        \\[1, 2, 3, 4]
        \\[1, 2, 3]
        \\4
        \\[]
        \\1
        \\4
        \\1
        \\4
        \\1
        \\4
        \\10
        \\3
        \\false
        \\true
        \\false
        \\true
        \\false
        \\true
        \\true
        \\3
        \\[2, 4, 6, 8]
        \\[2, 4]
        \\10
        \\100
        \\[1, 2]
        \\[3, 4]
        \\[1, 4, 7, 10]
        \\1234
        \\1..
        \\[1, 2, 3]
        \\true
        \\nil
        \\cannot convert endless range to an array
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Fola::Crypto acceptance: SHA256.hexdigest(\"hello\")" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\p Fola::Crypto::SHA256.hexdigest("hello") == "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("true\n", try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Fola::Crypto digests, HMAC and secure_compare" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'fola/crypto'
        \\p Fola::Crypto::SHA256.hexdigest("")
        \\p Fola::Crypto::SHA256.digest("hello").size, Fola::Crypto::SHA256.base64digest("hello")
        \\p Fola::Crypto::SHA512.hexdigest("abc")
        \\p Fola::Crypto::SHA512.digest("abc").size
        \\msg = "The quick brown fox jumps over the lazy dog"
        \\p Fola::Crypto::HMAC.hexdigest(:sha256, "key", msg)
        \\p Fola::Crypto::HMAC.hexdigest("SHA-512", "key", msg) == Fola::Crypto::HMAC.hexdigest(Fola::Crypto::SHA512, "key", msg)
        \\p Fola::Crypto::HMAC.digest("sha256", "key", msg).size
        \\begin
        \\  Fola::Crypto::HMAC.hexdigest(:md5, "key", msg)
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\p Fola::Crypto.secure_compare("token", "token"), Fola::Crypto.secure_compare("token", "tokem"), Fola::Crypto.secure_compare("token", "token!")
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        \\32
        \\"LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ="
        \\"ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"
        \\64
        \\"f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8"
        \\true
        \\32
        \\unsupported digest algorithm - md5
        \\true
        \\false
        \\false
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Fola::Crypto::Password hashes with Argon2id and verifies" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\hash = Fola::Crypto::Password.create("hunter2", t: 1, m: 64)
        \\p hash.start_with?("$argon2id$v=19$m=64,t=1,p=1$")
        \\p Fola::Crypto::Password.verify("hunter2", hash), Fola::Crypto::Password.verify("hunter3", hash)
        \\p Fola::Crypto::Password.hash("hunter2", t: 1, m: 64) == hash
        \\begin
        \\  Fola::Crypto::Password.verify("hunter2", "not a hash")
        \\rescue Fola::Crypto::Error => e
        \\  p e.message, e.is_a?(StandardError)
        \\end
        \\begin
        \\  Fola::Crypto::Password.create("x", m: 4)
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\begin
        \\  Fola::Crypto::Password.create("x", cost: 4)
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\true
        \\true
        \\false
        \\false
        \\"invalid password hash"
        \\true
        \\m: must be at least 8 KiB per lane (8 * p:)
        \\unknown keyword: :cost
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Random::Secure draws from the OS RNG, sandboxed too" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'securerandom'
        \\p Random::Secure.bytes(10).size, Random::Secure.hex.size, Random::Secure.hex(4).size
        \\p Random::Secure.base64.size, Random::Secure.urlsafe_base64.size, Random::Secure.urlsafe_base64(16, true).size
        \\p Random::Secure.alphanumeric(20).size, Random::Secure.hex == Random::Secure.hex
        \\p Random::Secure.uuid =~ /\A\h{8}-\h{4}-4\h{3}-[89ab]\h{3}-\h{12}\z/
        \\dice = (1..200).all? { (1..6).include?(Random::Secure.random_number(1..6)) }
        \\ints = (1..200).all? { Random::Secure.rand(10) < 10 }
        \\floats = (1..200).all? { f = Random::Secure.rand; f >= 0 && f < 1 }
        \\p dice, ints, floats
        \\p Random::Secure.random_number(2.5) < 2.5
        \\begin
        \\  Random::Secure.bytes(-1)
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\Fola::Sandbox.run { p Random::Secure.hex(8).size }
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\10
        \\32
        \\8
        \\24
        \\22
        \\24
        \\20
        \\false
        \\0
        \\true
        \\true
        \\true
        \\true
        \\negative string size (or size too big)
        \\16
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: taint marks ENV, ARGV and derived Strings, and taint/untaint toggle it" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("GREETING", "hello");
    const source =
        \\p ENV["GREETING"].tainted?, ARGV[0].tainted?, "literal".tainted?
        \\s = ARGV[0]
        \\p((s + "!").tainted?, ("<" + s).tainted?, s.upcase.tainted?, s.dup.tainted?)
        \\p s.split("/").map { |part| part.tainted? }
        \\o = Object.new
        \\p o.tainted?, o.taint.equal?(o), o.tainted?, o.untrusted?
        \\o.untaint
        \\p o.tainted?, 5.taint.tainted?, nil.tainted?
        \\list = [1, 2].taint
        \\p list.tainted?, list.dup.tainted?, [1, 2].tainted?
        \\p s.untaint.tainted?
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\true
        \\true
        \\false
        \\true
        \\true
        \\true
        \\true
        \\[true, true]
        \\false
        \\true
        \\true
        \\true
        \\false
        \\false
        \\false
        \\true
        \\true
        \\false
        \\false
        \\
    , try evalPrintedWithProcess(gpa, arena, source, &buf, &environ, &.{"usr/bin"}));
}

test "e2e: $SAFE levels reject tainted data, then file changes, then the network" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input.txt", .data = "payload" });
    const path = try std.fmt.allocPrint(arena, "{s}/input.txt", .{try securityTestDir(arena, &tmp)});
    const source =
        \\require 'socket'
        \\path = ARGV[0]
        \\p $SAFE, File.read(path), File.read(path).tainted?
        \\$SAFE = 1
        \\p $SAFE
        \\begin
        \\  File.read(path)
        \\rescue SecurityError => e
        \\  puts e.message
        \\end
        \\p File.basename(path)
        \\data = File.read(path.untaint)
        \\p data, data.tainted?, data.upcase.tainted?
        \\p File.write(path, data)
        \\begin
        \\  require data
        \\rescue SecurityError => e
        \\  puts e.message
        \\end
        \\begin
        \\  Process.spawn(data)
        \\rescue SecurityError => e
        \\  puts e.message
        \\end
        \\begin
        \\  $SAFE = 0
        \\rescue SecurityError => e
        \\  puts e.message
        \\end
        \\begin
        \\  $SAFE = 9
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\$SAFE = 2
        \\begin
        \\  File.write(path, "changed")
        \\rescue SecurityError => e
        \\  puts e.message
        \\end
        \\begin
        \\  Process.spawn("true")
        \\rescue SecurityError => e
        \\  puts e.message
        \\end
        \\$SAFE = 3
        \\begin
        \\  data.untaint
        \\rescue SecurityError => e
        \\  puts e.message
        \\end
        \\begin
        \\  TCPSocket.new("localhost", 1)
        \\rescue SecurityError => e
        \\  puts e.message
        \\end
        \\p File.read(path)
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\0
        \\"payload"
        \\false
        \\1
        \\Insecure operation - File.read
        \\"input.txt"
        \\"payload"
        \\true
        \\true
        \\7
        \\Insecure operation - require
        \\Insecure operation - spawn
        \\tried to downgrade safe level from 1 to 0
        \\$SAFE=9 is out of range
        \\filesystem change denied by sandbox - File.write
        \\process execution denied by sandbox - spawn
        \\Insecure operation - untaint at $SAFE >= 3
        \\network access denied by sandbox - TCPSocket.new
        \\"payload"
        \\
    , try evalPrintedWithProcess(gpa, arena, source, &buf, null, &.{path}));
}

test "e2e: global variables can be assigned and read back" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\$counter = 1
        \\def bump
        \\  $counter = $counter + 1
        \\end
        \\bump
        \\bump
        \\p $counter
        \\$name = "fola"
        \\p $name
        \\
    ;
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("3\n\"fola\"\n", try evalPrinted(gpa, arena, source, &buf));
}

/// Write translation files into a fresh test directory, returning its path
/// relative to the working directory.
fn writeLocaleFiles(arena: std.mem.Allocator, tmp: *std.testing.TmpDir, files: []const struct { []const u8, []const u8 }) ![]const u8 {
    const io = file.defaultIo();
    const base = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    for (files) |f| {
        if (std.fs.path.dirname(f[0])) |sub| try tmp.dir.createDirPath(io, sub);
        _ = try file.writeFile(io, try file.join(arena, &.{ base, f[0] }), f[1], false);
    }
    return base;
}

test "e2e: I18n acceptance: German translations and pluralization from a YAML file" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const locales_dir = try writeLocaleFiles(arena, &tmp, &.{.{
        "locales/de.yml",
        \\de:
        \\  hello: Hallo
        \\  messages:
        \\    count:
        \\      one: "%{count} Nachricht"
        \\      other: "%{count} Nachrichten"
        \\
    }});
    const script =
        \\require 'fola/i18n'
        \\I18n.locale = :de
        \\I18n.load_path << dir + "/locales/de.yml"
        \\p I18n.t("hello") == "Hallo"
        \\p I18n.t("messages.count", count: 5) == "5 Nachrichten"
        \\p I18n.t("messages.count", count: 1)
        \\
    ;
    const source = try std.mem.concat(arena, u8, &.{ "dir = \"", locales_dir, "\"\n", script });
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("true\ntrue\n\"1 Nachricht\"\n", try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: I18n pluralizes by each locale's CLDR rules" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'fola/i18n'
        \\I18n.store_translations(:en, { "inbox" => { "zero" => "No messages", "one" => "%{count} message", "other" => "%{count} messages" } })
        \\I18n.store_translations(:ru, { inbox: { one: "%{count} сообщение", few: "%{count} сообщения", many: "%{count} сообщений", other: "%{count} сообщения" } })
        \\I18n.store_translations(:pl, { inbox: { one: "%{count} wiadomość", few: "%{count} wiadomości", many: "%{count} wiadomości!", other: "%{count} wiadomości?" } })
        \\I18n.store_translations(:ar, { inbox: { zero: "z", one: "o", two: "t", few: "f%{count}", many: "m%{count}", other: "x%{count}" } })
        \\I18n.store_translations(:ja, { inbox: { other: "%{count}件のメッセージ" } })
        \\I18n.store_translations(:fr, { inbox: { one: "%{count} message", other: "%{count} messages" } })
        \\puts [0, 1, 2].map { |n| I18n.t(:inbox, count: n) }.join(" | ")
        \\puts [1, 3, 5, 11, 21, 1.5].map { |n| I18n.t(:inbox, count: n, locale: :ru) }.join(" | ")
        \\puts [1, 2, 5, 22, 1.5].map { |n| I18n.t(:inbox, count: n, locale: :pl) }.join(" | ")
        \\puts [0, 1, 2, 3, 11, 100].map { |n| I18n.t(:inbox, count: n, locale: :ar) }.join(" | ")
        \\puts [1, 7].map { |n| I18n.t(:inbox, count: n, locale: :ja) }.join(" | ")
        \\# French 0 is singular; a million is :many, which falls back to :other.
        \\puts [0, 1.5, 2, 1_000_000].map { |n| I18n.t(:inbox, count: n, locale: :fr) }.join(" | ")
        \\p I18n.plural_category(1.0), I18n.plural_category(22, locale: :ru), I18n.plural_category(2, locale: :sl)
        \\p I18n.plural_categories(:ru), I18n.plural_categories("ja")
        \\I18n.store_translations(:en, { broken: { one: "just one" } })
        \\begin
        \\  I18n.t(:broken, count: 2)
        \\rescue I18n::InvalidPluralizationData => e
        \\  p e.message
        \\end
        \\begin
        \\  I18n.t(:inbox, count: "many")
        \\rescue TypeError => e
        \\  puts e.message
        \\end
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\No messages | 1 message | 2 messages
        \\1 сообщение | 3 сообщения | 5 сообщений | 11 сообщений | 21 сообщение | 1.5 сообщения
        \\1 wiadomość | 2 wiadomości | 5 wiadomości! | 22 wiadomości | 1.5 wiadomości?
        \\z | o | t | f3 | m11 | x100
        \\1件のメッセージ | 7件のメッセージ
        \\0 message | 1.5 message | 2 messages | 1000000 messages
        \\:other
        \\:few
        \\:two
        \\[:one, :few, :many, :other]
        \\[:other]
        \\"translation data can not be used with :count => 2. key 'other' is missing."
        \\"many" is not a valid count
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: I18n.locale, default_locale, with_locale and locale fallbacks" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'i18n'
        \\p I18n.locale, I18n.default_locale
        \\I18n.store_translations(:en, { hello: "Hello" })
        \\I18n.store_translations(:de, { hello: "Hallo", color: "Farbe" })
        \\I18n.store_translations("de-CH", { hello: "Grüezi" })
        \\I18n.default_locale = :de
        \\p I18n.locale, I18n.t(:hello)
        \\I18n.locale = "de-CH"
        \\p I18n.locale, I18n.t(:hello), I18n.t(:color)
        \\p I18n.with_locale(:en) { [I18n.locale, I18n.t(:hello)] }, I18n.locale
        \\begin
        \\  I18n.with_locale(:en) { raise "boom" }
        \\rescue
        \\  p I18n.locale
        \\end
        \\I18n.locale = nil
        \\p I18n.locale
        \\p I18n.available_locales, I18n.locale_available?(:"de-CH"), I18n.locale_available?(:fr)
        \\begin
        \\  I18n.locale = "../../etc/passwd"
        \\rescue I18n::InvalidLocale => e
        \\  puts e.message
        \\  p e.is_a?(I18n::ArgumentError), e.is_a?(ArgumentError)
        \\end
        \\I18n.enforce_available_locales = true
        \\begin
        \\  I18n.locale = :fr
        \\rescue I18n::InvalidLocale => e
        \\  p e.message
        \\end
        \\I18n.locale = :en
        \\I18n.available_locales = [:en, :fr]
        \\I18n.locale = :fr
        \\p I18n.locale, I18n.available_locales, Fola::I18n.locale
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\:en
        \\:en
        \\:de
        \\"Hallo"
        \\:de-CH
        \\"Grüezi"
        \\"Farbe"
        \\[:en, "Hello"]
        \\:de-CH
        \\:de-CH
        \\:de
        \\[:en, :de, :de-CH]
        \\true
        \\false
        \\"../../etc/passwd" is not a valid locale
        \\true
        \\true
        \\":fr is not a valid locale"
        \\:fr
        \\[:en, :fr]
        \\:fr
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: I18n detects the locale from the environment and user preferences" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("LANG", "pt_BR.UTF-8");
    try environ.put("LC_MESSAGES", "");
    const source =
        \\require 'fola/i18n'
        \\p I18n.system_locale
        \\# Nothing loaded: any well-formed preference is taken as given.
        \\p I18n.detect_locale, I18n.detect_locale("es-MX,es;q=0.9")
        \\I18n.store_translations(:en, { hi: "Hi" })
        \\I18n.store_translations(:de, { hi: "Hallo" })
        \\I18n.store_translations(:pt, { hi: "Olá" })
        \\p I18n.detect_locale("fr-CH, de;q=0.8, en;q=0.9")
        \\p I18n.detect_locale(["ja", "de-AT"]), I18n.detect_locale(:ko)
        \\p I18n.negotiate("de-DE"), I18n.negotiate("fr"), I18n.negotiate("fr, *;q=0.1")
        \\p I18n.negotiate("en-US", ["de", "en-GB"]), I18n.negotiate([:pt_br], [:"pt-BR"])
        \\I18n.locale = I18n.detect_locale(ENV["HTTP_ACCEPT_LANGUAGE"])
        \\p I18n.t(:hi)
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\:pt-BR
        \\:pt-BR
        \\:es-MX
        \\:en
        \\:de
        \\:pt
        \\:de
        \\nil
        \\:en
        \\:en-GB
        \\:pt-BR
        \\"Olá"
        \\
    , try evalPrintedWithProcess(gpa, arena, source, &buf, &environ, &.{}));
}

test "e2e: I18n loads YAML and JSON files and directories from load_path" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const locales_dir = try writeLocaleFiles(arena, &tmp, &.{
        .{
            "config/en.yml",
            \\# English
            \\en:
            \\  app:
            \\    title: My App
            \\    welcome: "Welcome, %{name}!"
            \\  days:
            \\    - Sunday
            \\    - Monday
            \\
        },
        .{ "config/fr.json", "{\"fr\": {\"app\": {\"title\": \"Mon appli\"}}}" },
        .{ "config/zz.json", "{\"en\": {\"app\": {\"title\": \"Overridden\"}}}" },
        .{ "config/README.txt", "not translations" },
        .{ "extra.yaml", "en:\n  app:\n    subtitle: Extra\n" },
        .{ "bad.yml", "- just\n- a list\n" },
        .{ "notes.txt", "en: nope\n" },
    });
    const script =
        \\require 'fola/i18n'
        \\I18n.load_path = [dir + "/config"]
        \\p I18n.t("app.title"), I18n.t("app.title", locale: :fr), I18n.available_locales
        \\I18n.load_path << dir + "/extra.yaml"
        \\p I18n.t("app.subtitle"), I18n.t(:welcome, scope: :app, name: "Ada"), I18n.t(:days)
        \\# Data stored in code wins over files, and survives a reload.
        \\I18n.store_translations(:en, { app: { title: "Stored" } })
        \\p I18n.t("app.title")
        \\I18n.reload!
        \\p I18n.t("app.title"), I18n.t("app.subtitle")
        \\p I18n.translations[:fr]
        \\begin
        \\  I18n.load_path << dir + "/bad.yml"
        \\  I18n.t(:anything)
        \\rescue I18n::InvalidLocaleData => e
        \\  p e.message.include?("bad.yml")
        \\end
        \\I18n.load_path.pop
        \\begin
        \\  I18n.load_path << dir + "/notes.txt"
        \\  I18n.t(:anything)
        \\rescue I18n::UnknownFileType => e
        \\  p e.class == I18n::UnknownFileType
        \\end
        \\I18n.load_path.pop
        \\p I18n.t("app.title")
        \\
    ;
    const source = try std.mem.concat(arena, u8, &.{ "dir = \"", locales_dir, "\"\n", script });
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\"Overridden"
        \\"Mon appli"
        \\[:en, :fr]
        \\"Extra"
        \\"Welcome, Ada!"
        \\["Sunday", "Monday"]
        \\"Stored"
        \\"Stored"
        \\"Extra"
        \\{:app=>{:title=>"Mon appli"}}
        \\true
        \\true
        \\"Stored"
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: I18n.t options: scope, default, interpolation, raising and subtrees" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'fola/i18n'
        \\I18n.store_translations(:en, { greet: "Hi %{name}, 100%% sure", plain: "50%% off", nav: { home: "Home", about: "About" }, admin: { users: { title: "Users" } } })
        \\p I18n.t(:greet, name: "Ada"), I18n.t(:plain), I18n.t(:plain, extra: 1)
        \\p I18n.t(:title, scope: [:admin, :users]), I18n.t("users.title", scope: "admin"), I18n.t("admin/users/title", separator: "/")
        \\p I18n.t([:"nav.home", :"nav.about"])
        \\p I18n.t(:nope), I18n.t(:nope, scope: :nav, locale: :de)
        \\p I18n.t(:nope, default: "Fallback %{x}", x: 1), I18n.t(:nope, default: [:missing, :"nav.home"]), I18n.t(:nope, default: [:missing])
        \\h = I18n.t(:nav)
        \\h[:home] = "changed"
        \\p I18n.t(:nav)
        \\p I18n.exists?("nav.home"), I18n.exists?(:home, scope: :nav), I18n.exists?("nav.nope"), I18n.exists?("nav.home", :de)
        \\begin
        \\  I18n.t!(:nope, scope: :nav)
        \\rescue I18n::MissingTranslationData => e
        \\  p e.message
        \\end
        \\begin
        \\  I18n.translate(:nope, raise: true)
        \\rescue I18n::ArgumentError => e
        \\  p e.class == I18n::MissingTranslationData
        \\end
        \\begin
        \\  I18n.t(:greet, nickname: "A")
        \\rescue I18n::MissingInterpolationArgument => e
        \\  puts e.message
        \\end
        \\
    ;
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\"Hi Ada, 100% sure"
        \\"50%% off"
        \\"50% off"
        \\"Users"
        \\"Users"
        \\"Users"
        \\["Home", "About"]
        \\"Translation missing: en.nope"
        \\"Translation missing: de.nav.nope"
        \\"Fallback 1"
        \\"Home"
        \\"Translation missing: en.nope"
        \\{:home=>"Home", :about=>"About"}
        \\true
        \\true
        \\false
        \\false
        \\"Translation missing: en.nav.nope"
        \\true
        \\missing interpolation argument :name in "Hi %{name}, 100%% sure"
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: I18n acceptance: dates and numbers format correctly for multiple locales" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'fola/i18n'
        \\d = Date.new(2026, 3, 5)
        \\t = Time.utc(2026, 3, 5, 14, 7, 9)
        \\[:en, :"en-GB", :de, :fr, :es, :ru, :pl, :ja, :zh, :sw].each do |loc|
        \\  puts [loc, I18n.l(d, locale: loc), I18n.l(d, format: :long, locale: loc), I18n.l(t, format: :short, locale: loc)].join(" | ")
        \\end
        \\# No-break spaces shown as "·", narrow ones as "‧".
        \\def show(s)
        \\  s.gsub("\u00a0", "·").gsub("\u202f", "‧")
        \\end
        \\[:en, :de, :fr, :es, :"es-MX", :"de-CH", :"pt-BR", :"pt-PT", :ru, :hi, :ja].each do |loc|
        \\  puts show([loc, I18n.format_number(1234567.891, locale: loc), I18n.format_number(1234, locale: loc), I18n.format_currency(1234.5, locale: loc), I18n.format_percentage(12.5, locale: loc)].join(" | "))
        \\end
        \\
    ;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\en | 2026-03-05 | March 05, 2026 | 05 Mar 14:07
        \\en-GB | 05/03/2026 | 5 March 2026 | 5 Mar 14:07
        \\de | 05.03.2026 | 5. März 2026 | 5. Mär, 14:07
        \\fr | 05/03/2026 | 5 mars 2026 | 5 mars 14:07
        \\es | 05/03/2026 | 5 de marzo de 2026 | 5 mar 14:07
        \\ru | 05.03.2026 | 5 марта 2026 | 5 мар., 14:07
        \\pl | 05.03.2026 | 5 marca 2026 | 5 mar, 14:07
        \\ja | 2026/03/05 | 2026年3月5日(木) | 03/05 14:07
        \\zh | 2026-03-05 | 2026年3月5日 | 3月5日 14:07
        \\sw | 05/03/2026 | 5 Machi 2026 | 5 Mac 14:07
        \\en | 1,234,567.891 | 1,234 | $1,234.50 | 12.5%
        \\de | 1.234.567,891 | 1.234 | 1.234,50·€ | 12,5·%
        \\fr | 1‧234‧567,891 | 1‧234 | 1‧234,50·€ | 12,5‧%
        \\es | 1.234.567,891 | 1234 | 1234,50·€ | 12,5·%
        \\es-MX | 1,234,567.891 | 1,234 | $1,234.50 | 12.5·%
        \\de-CH | 1’234’567.891 | 1’234 | CHF·1’234.50 | 12.5%
        \\pt-BR | 1.234.567,891 | 1.234 | R$·1.234,50 | 12,5%
        \\pt-PT | 1·234·567,891 | 1234 | 1234,50·€ | 12,5%
        \\ru | 1·234·567,891 | 1·234 | 1·234,50·₽ | 12,5·%
        \\hi | 12,34,567.891 | 1,234 | ₹1,234.50 | 12.5%
        \\ja | 1,234,567.891 | 1,234 | ￥1,235 | 12.5%
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: I18n.l formats, month and day names, and translation overrides" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The shape of a rails-i18n locale file, flow sequences and all.
    const locales_dir = try writeLocaleFiles(arena, &tmp, &.{.{
        "locales/de.yml",
        \\de:
        \\  date:
        \\    formats:
        \\      default: "%d.%m.%Y"
        \\      weekday: "%A, %-d. %B"
        \\    abbr_day_names: [So., Mo., Di., Mi., Do., Fr., Sa.]
        \\    abbr_month_names: [~, Jan., Feb., März, Apr., Mai, Juni, Juli, Aug., Sep., Okt., Nov., Dez.]
        \\  time:
        \\    formats:
        \\      default: "%a, %d. %b %Y, %H:%M Uhr"
        \\    am: vorm.
        \\    pm: nachm.
        \\
    }});
    const script =
        \\require 'fola/i18n'
        \\I18n.load_path << dir + "/locales/de.yml"
        \\d = Date.new(2026, 3, 5)
        \\t = Time.utc(2026, 3, 5, 14, 7, 9)
        \\I18n.locale = :de
        \\p I18n.l(d), I18n.l(d, format: :weekday), I18n.l(d, format: :short), I18n.l(t), I18n.localize(t, format: "%-I %p")
        \\# A regional locale falls back to its language's translations.
        \\p I18n.l(t, locale: :"de-AT")
        \\p I18n.l(d, locale: :en), I18n.l(t, locale: :en), I18n.l(t, format: :long, locale: :en)
        \\p I18n.l(DateTime.new(2026, 12, 24, 18, 30), format: :short, locale: :fr)
        \\# Genitive months beside a day, nominative ones alone; upcasing beyond ASCII.
        \\p I18n.l(d, format: "%-d %B", locale: :ru), I18n.l(d, format: "%B %Y / %^B", locale: :ru)
        \\p I18n.l(d, format: "%^A %^b", locale: :de)
        \\p I18n.l(d, format: "%c", locale: :fr), I18n.l(d, format: "100%% %Y", locale: :fr)
        \\begin
        \\  I18n.l(d, format: :medium)
        \\rescue I18n::MissingTranslationData => e
        \\  p e.message
        \\end
        \\begin
        \\  I18n.l("2026-03-05")
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\begin
        \\  I18n.l(d, format: 3)
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\# An unknown language uses the English data.
        \\p I18n.l(d, format: :long, locale: :xx)
        \\
    ;
    const source = try std.mem.concat(arena, u8, &.{ "dir = \"", locales_dir, "\"\n", script });
    var buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\"05.03.2026"
        \\"Donnerstag, 5. März"
        \\"5. März"
        \\"Do., 05. März 2026, 14:07 Uhr"
        \\"2 NACHM."
        \\"Do., 05. März 2026, 14:07 Uhr"
        \\"2026-03-05"
        \\"Thu, 05 Mar 2026 14:07:09 +0000"
        \\"March 05, 2026 14:07"
        \\"24 déc. 18:30"
        \\"5 марта"
        \\"март 2026 / МАРТ"
        \\"DONNERSTAG MÄRZ"
        \\"jeu. mars  5 00:00:00 2026"
        \\"100% 2026"
        \\"Translation missing: de.date.formats.medium"
        \\Object must be a Date, DateTime, Time or number object. "2026-03-05" given.
        \\"3 is not a valid format; use a Symbol or a String"
        \\"March 05, 2026"
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: I18n number, currency and percentage formatting options" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'fola/i18n'
        \\def show(s)
        \\  s.gsub("\u00a0", "·").gsub("\u202f", "‧")
        \\end
        \\p I18n.format_number(2.675, precision: 2), I18n.format_number(7, precision: 2), I18n.format_number(1.50, precision: 3, strip_insignificant_zeros: true)
        \\p I18n.format_number(-1234567, delimiter: " ", separator: ","), I18n.format_number(10**20, locale: :de), I18n.format_number(0.1 + 0.2)
        \\p I18n.l(1.0), show(I18n.l(1234.5, locale: :fr)), I18n.format_number(Float::NAN), I18n.format_number(Float::INFINITY * -1)
        \\p I18n.format_currency(-1234.567), I18n.format_currency(0.004), I18n.format_currency(1234.5, currency: :jpy), I18n.format_currency(9.99, currency: "EUR")
        \\p show(I18n.format_currency(9.99, currency: :EUR, locale: :de)), show(I18n.format_currency(9.99, currency: :USD, locale: :de)), I18n.format_currency(5, currency: :CAD, locale: :"en-CA"), I18n.format_currency(5, currency: :CAD)
        \\p [I18n.format_currency(1500, locale: :"en-KE"), I18n.format_currency(1500, locale: :sw), I18n.format_currency(1500, locale: :"sw-KE"), I18n.format_currency(-3, locale: :sv)].map { |s| show(s) }
        \\p I18n.format_currency(12, unit: "£", format: "%n %u", precision: 0), I18n.format_currency(-12, negative_format: "(%u%n)")
        \\p I18n.format_percentage(50, locale: :tr), I18n.format_percentage(33.333, precision: 1), show(I18n.format_percentage(-5, locale: :fr))
        \\# Translations override the built-in data, as rails-i18n's keys do.
        \\I18n.store_translations(:en, { number: { format: { delimiter: "_" }, currency: { format: { unit: "USD ", precision: 1, format: "%u%n" } }, percentage: { format: { format: "%n pct" } } } })
        \\p I18n.format_number(1234567), I18n.format_currency(1234.56), I18n.format_currency(1234.56, currency: :GBP), I18n.format_percentage(5)
        \\begin
        \\  I18n.format_currency(1, currency: "EURO")
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\begin
        \\  I18n.format_number(1, precision: -1)
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\begin
        \\  I18n.format_number("12")
        \\rescue TypeError => e
        \\  puts e.message
        \\end
        \\begin
        \\  I18n.format_number(1, colour: :red)
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\
    ;
    var buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\"2.68"
        \\"7.00"
        \\"1.5"
        \\"-1 234 567"
        \\"100.000.000.000.000.000.000"
        \\"0.30000000000000004"
        \\"1.0"
        \\"1‧234,5"
        \\"NaN"
        \\"-Infinity"
        \\"-$1,234.57"
        \\"$0.00"
        \\"¥1,235"
        \\"€9.99"
        \\"9,99·€"
        \\"9,99·$"
        \\"$5.00"
        \\"CA$5.00"
        \\["Ksh·1,500.00", "TSh·1,500", "Ksh·1,500.00", "-3,00·kr"]
        \\"12 £"
        \\"($12.00)"
        \\"%50"
        \\"33.3%"
        \\"-5‧%"
        \\"1_234_567"
        \\"USD 1_234.6"
        \\"£1_234.56"
        \\"5 pct"
        \\"EURO" is not an ISO 4217 currency code
        \\"precision: must be an Integer from 0 to 100"
        \\"12" is not a number
        \\"unknown keyword: :colour"
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: I18n collation and normalization through ICU" {
    _ = icu.api() catch return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const arena = runtime_arena.allocator();
    const source =
        \\require 'fola/i18n'
        \\words = ["öga", "zebra", "ärlig", "åsna"]
        \\p I18n.sort(words, locale: :sv), I18n.sort(words, locale: :de), words
        \\I18n.locale = :es
        \\p I18n.sort(["oso", "ñu", "nube"]), I18n.sort(["file10", "file2"], numeric: true), I18n.sort(["b", "B", "a"], case_first: :upper)
        \\people = [{ name: "Zoë" }, { name: "Émile" }, { name: "Ada" }]
        \\p I18n.sort(people, locale: :fr) { |person| person[:name] }.map { |person| person[:name] }
        \\p I18n.compare("a", "b"), I18n.compare("resume", "Résumé", strength: :primary), I18n.compare("e-mail", "email", ignore_punctuation: true), I18n.compare("b", "a")
        \\composed = "Caf\u00e9"
        \\decomposed = "Cafe\u0301"
        \\p composed == decomposed, I18n.normalize(decomposed) == composed, I18n.normalize(composed, :nfd) == decomposed
        \\p I18n.normalize("\ufb01\u2075", :nfkc), I18n.normalized?(composed), I18n.normalized?(decomposed), I18n.normalized?(decomposed, :nfd)
        \\p I18n.icu_version.is_a?(String)
        \\begin
        \\  I18n.normalize("x", :nfx)
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\begin
        \\  I18n.sort([1, 2])
        \\rescue TypeError => e
        \\  p e.message
        \\end
        \\begin
        \\  I18n.compare("a", "b", strength: :loud)
        \\rescue ArgumentError => e
        \\  p e.message
        \\end
        \\p I18n::ICUUnavailable.ancestors.include?(StandardError)
        \\
    ;
    var buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\["zebra", "åsna", "ärlig", "öga"]
        \\["ärlig", "åsna", "öga", "zebra"]
        \\["öga", "zebra", "ärlig", "åsna"]
        \\["nube", "ñu", "oso"]
        \\["file2", "file10"]
        \\["a", "B", "b"]
        \\["Ada", "Émile", "Zoë"]
        \\-1
        \\0
        \\0
        \\1
        \\false
        \\true
        \\true
        \\"fi5"
        \\true
        \\false
        \\true
        \\true
        \\":nfx is not a normalization form; use :nfc, :nfd, :nfkc or :nfkd"
        \\"1 is not a String"
        \\":loud is not a strength; use :primary, :secondary, :tertiary, :quaternary or :identical"
        \\true
        \\
    , try evalPrinted(gpa, arena, source, &buf));
}

test "e2e: Float to Integer conversions past 64 bits give big Integers" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts 1e20.to_i
        \\puts -1e20.round
        \\puts 1e20.floor + 1
        \\puts 1.5e300.ceil.to_s.length
        \\puts 1e20.divmod(4)[0]
        \\puts 9.2e18.to_i
        \\puts -9223372036854775808.0.to_i
        \\puts 3.7.truncate
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\100000000000000000000
        \\-100000000000000000000
        \\100000000000000000001
        \\301
        \\25000000000000000000
        \\9200000000000000000
        \\-9223372036854775808
        \\3
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Integer shifts promote, saturate and accept negative counts" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts 1 << 70
        \\puts (1 << 70) >> 69
        \\puts 1 << 63
        \\puts -7 >> 1
        \\puts 5 >> 64
        \\puts -5 >> 100
        \\puts 8 << -2
        \\puts 8 >> -2
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\1180591620717411303424
        \\2
        \\9223372036854775808
        \\-4
        \\0
        \\-1
        \\2
        \\32
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Class.new builds anonymous classes that a constant names" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\K = Class.new do
        \\  def hi = "hi"
        \\end
        \\B = Class.new(K) { def yo = "yo" }
        \\puts K.new.hi, B.new.hi, B.new.yo, B.superclass, K.to_s, K.inspect, K.name
        \\a = Class.new
        \\puts a.name.inspect
        \\puts a.to_s.start_with?("#<Class:0x")
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\hi
        \\hi
        \\yo
        \\K
        \\K
        \\K
        \\K
        \\nil
        \\true
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: Proc#lambda?, respond_to_missing? and 64-bit integer literals" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\puts proc { }.lambda?, lambda { }.lambda?, (-> { }).lambda?
        \\class Ghost
        \\  def method_missing(name, *args) = "mm:#{name}"
        \\  def respond_to_missing?(name, include_private = false) = name.to_s.start_with?("x")
        \\end
        \\puts Ghost.new.zap, Ghost.new.respond_to?(:xa), Ghost.new.respond_to?(:ya)
        \\puts 9223372036854775807, 9223372036854775807 + 1
        \\
    ;
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\false
        \\true
        \\true
        \\mm:zap
        \\true
        \\false
        \\9223372036854775807
        \\9223372036854775808
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}

test "e2e: defined? describes an expression without running it" {
    const gpa = std.testing.allocator;
    var runtime_arena = std.heap.ArenaAllocator.init(gpa);
    defer runtime_arena.deinit();
    const source =
        \\p defined?(x)
        \\x = 1
        \\p defined?(x), defined?(puts), defined?(String), defined?(Nope)
        \\p defined?(1 + 1), defined?("s".upcase), defined?("s".nope), defined?(nil), defined?(self)
        \\p defined?(y = 2), defined?($nope), defined?(yield)
        \\p defined?(File::SEPARATOR)
        \\def m = defined?(yield)
        \\p m, m { }
        \\
    ;
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        \\nil
        \\"local-variable"
        \\"method"
        \\"constant"
        \\nil
        \\"method"
        \\"method"
        \\nil
        \\"expression"
        \\"self"
        \\"assignment"
        \\nil
        \\nil
        \\"constant"
        \\nil
        \\"yield"
        \\
    , try evalPrinted(gpa, runtime_arena.allocator(), source, &buf));
}
