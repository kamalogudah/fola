//! True end-to-end tests for the VM: real Ruby source text, parsed through
//! Prism, translated to the Fola AST, compiled to bytecode, and executed by
//! `VM.run()` — verifying the whole pipeline produces the expected value and
//! output, and cross-checking every result against the tree-walking
//! evaluator (`eval.zig`) so the two execution strategies agree.
//!
//! This is issue #10's "End-to-end VM test with compiled programs" slice:
//! `1 + 2`, function calls, nested function calls, and local variables.

const std = @import("std");
const testing = std.testing;
const ast = @import("ast");
const value = @import("value");
const prism = @import("../compiler/prism.zig");
const translator = @import("../compiler/translator.zig");
const compiler = @import("../compiler/compiler.zig");
const vm_mod = @import("vm.zig");
const eval_mod = @import("eval.zig");
const env_mod = @import("env.zig");

const Value = value.Value;
const VM = vm_mod.VM;

test "Marshal source round trip preserves a symbol-keyed hash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalker(arena.allocator(), "data = {a: 1, b: [2, 3]}\nMarshal.load(Marshal.dump(data)) == data\n");
    try testing.expect(result.value.boolean);
}

test "DBM, SDBM and PStore persist across reopened handles" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const file = @import("file.zig");
    const io = file.defaultIo();
    const paths = [_][]const u8{
        ".zig-cache/fola-test-dbm", ".zig-cache/fola-test-sdbm", ".zig-cache/fola-test-pstore",
    };
    for (paths) |path| file.delete(io, path) catch {};
    defer for (paths) |path| file.delete(io, path) catch {};
    const result = try runTreeWalker(alloc,
        \\require 'dbm'
        \\require 'sdbm'
        \\require 'pstore'
        \\d = DBM.open('.zig-cache/fola-test-dbm')
        \\d['x'] = 'one'
        \\d.close
        \\d = DBM.open('.zig-cache/fola-test-dbm')
        \\s = SDBM.open('.zig-cache/fola-test-sdbm')
        \\s['x'] = 'two'
        \\s.close
        \\s = SDBM.open('.zig-cache/fola-test-sdbm')
        \\p = PStore.new('.zig-cache/fola-test-pstore')
        \\p.transaction do |store|
        \\  store['numbers'] = [2, 3]
        \\end
        \\p = PStore.new('.zig-cache/fola-test-pstore')
        \\ok = p.transaction(true) do |store|
        \\  store['numbers'] == [2, 3]
        \\end
        \\p.transaction(true) do |store|
        \\  store['numbers'][0] = 99
        \\end
        \\p = PStore.new('.zig-cache/fola-test-pstore')
        \\again = p.transaction(true) do |store|
        \\  store['numbers'] == [2, 3]
        \\end
        \\[d['x'], s['x'], ok, again] == ['one', 'two', true, true]
    );
    try testing.expect(result.value.boolean);
}

/// Runs `source` through the tree-walking evaluator, returning its result
/// value and whatever it wrote to stdout (via `puts`/`print`).
fn runTreeWalker(gpa: std.mem.Allocator, source: [:0]const u8) !struct { value: Value, output: []u8 } {
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);
    var trans = translator.Translator.init(gpa, &fola_ast, source);
    defer trans.deinit();
    const fola_node = translator.translate(&trans, root);
    try testing.expect(!trans.hasErrors());

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var env = env_mod.Environment.init(gpa, null);
    defer env.deinit();

    const result = try eval_mod.eval(fola_node, &env, gpa, &out.writer);
    return .{ .value = result, .output = try gpa.dupe(u8, out.written()) };
}

/// Runs `source` through the full compiled pipeline (Prism -> translate ->
/// compile -> `VM.run()`), returning its result value and whatever it wrote
/// to stdout (via `puts`/`print`/`call_method`).
fn runVm(gpa: std.mem.Allocator, source: [:0]const u8) !struct { value: Value, output: []u8 } {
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
    return .{ .value = result, .output = try gpa.dupe(u8, out.written()) };
}

/// Runs `source` through both execution strategies and asserts they produce
/// the same result value and the same output text.
fn expectSameResult(gpa: std.mem.Allocator, source: [:0]const u8) !void {
    const walked = try runTreeWalker(gpa, source);
    defer gpa.free(walked.output);
    const compiled = try runVm(gpa, source);
    defer gpa.free(compiled.output);

    try testing.expect(walked.value.equals(compiled.value));
    try testing.expectEqualStrings(walked.output, compiled.output);
}

test "e2e VM: \"1 + 2\" evaluates to 3" {
    const gpa = testing.allocator;
    const result = try runVm(gpa, "1 + 2\n");
    defer gpa.free(result.output);

    try testing.expectEqual(@as(i64, 3), result.value.integer);
}

test "e2e VM: \"1 + 2\" matches the tree-walker's result" {
    try expectSameResult(testing.allocator, "1 + 2\n");
}

test "e2e VM: function calls -- def add(a, b); a + b; end; add(3, 4)" {
    const gpa = testing.allocator;
    const source = "def add(a, b)\n  a + b\nend\nadd(3, 4)\n";
    const result = try runVm(gpa, source);
    defer gpa.free(result.output);

    try testing.expectEqual(@as(i64, 7), result.value.integer);
}

test "e2e VM: function calls match the tree-walker's result" {
    try expectSameResult(testing.allocator, "def add(a, b)\n  a + b\nend\nadd(3, 4)\n");
}

test "e2e VM: puts add(3, 4) prints 7 through the VM's call_method/puts path" {
    const gpa = testing.allocator;
    const source = "def add(a, b)\n  a + b\nend\nputs add(3, 4)\n";
    const result = try runVm(gpa, source);
    defer gpa.free(result.output);

    try testing.expect(result.value == .nil);
    try testing.expectEqualStrings("7\n", result.output);
}

test "e2e VM: puts add(3, 4) matches the tree-walker's output" {
    try expectSameResult(testing.allocator, "def add(a, b)\n  a + b\nend\nputs add(3, 4)\n");
}

test "e2e VM: nested function calls -- double(x) calls add(x, x)" {
    const gpa = testing.allocator;
    const source =
        \\def add(a, b)
        \\  a + b
        \\end
        \\def double(x)
        \\  add(x, x)
        \\end
        \\double(5)
        \\
    ;
    const result = try runVm(gpa, source);
    defer gpa.free(result.output);

    try testing.expectEqual(@as(i64, 10), result.value.integer);
}

test "e2e VM: nested function calls match the tree-walker's result" {
    const source =
        \\def add(a, b)
        \\  a + b
        \\end
        \\def double(x)
        \\  add(x, x)
        \\end
        \\double(5)
        \\
    ;
    try expectSameResult(testing.allocator, source);
}

test "e2e VM: nested function calls three levels deep" {
    const gpa = testing.allocator;
    const source =
        \\def inc(x)
        \\  x + 1
        \\end
        \\def inc_twice(x)
        \\  inc(inc(x))
        \\end
        \\def inc_thrice(x)
        \\  inc(inc_twice(x))
        \\end
        \\inc_thrice(10)
        \\
    ;
    const result = try runVm(gpa, source);
    defer gpa.free(result.output);

    try testing.expectEqual(@as(i64, 13), result.value.integer);
}

test "e2e VM: three-level-deep nested calls match the tree-walker's result" {
    const source =
        \\def inc(x)
        \\  x + 1
        \\end
        \\def inc_twice(x)
        \\  inc(inc(x))
        \\end
        \\def inc_thrice(x)
        \\  inc(inc_twice(x))
        \\end
        \\inc_thrice(10)
        \\
    ;
    try expectSameResult(testing.allocator, source);
}

test "e2e VM: local variables -- x = 9; y = x + 1; y" {
    const gpa = testing.allocator;
    const source = "x = 9\ny = x + 1\ny\n";
    const result = try runVm(gpa, source);
    defer gpa.free(result.output);

    try testing.expectEqual(@as(i64, 10), result.value.integer);
}

test "e2e VM: local variables match the tree-walker's result" {
    try expectSameResult(testing.allocator, "x = 9\ny = x + 1\ny\n");
}

test "e2e VM: a function using local variables in its body" {
    const gpa = testing.allocator;
    const source =
        \\def sum_and_double(a, b)
        \\  total = a + b
        \\  total + total
        \\end
        \\sum_and_double(3, 4)
        \\
    ;
    const result = try runVm(gpa, source);
    defer gpa.free(result.output);

    try testing.expectEqual(@as(i64, 14), result.value.integer);
}

test "e2e VM: a function using local variables in its body matches the tree-walker" {
    const source =
        \\def sum_and_double(a, b)
        \\  total = a + b
        \\  total + total
        \\end
        \\sum_and_double(3, 4)
        \\
    ;
    try expectSameResult(testing.allocator, source);
}
