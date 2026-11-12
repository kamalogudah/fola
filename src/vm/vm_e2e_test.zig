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
const loader = @import("../compiler/loader.zig");

const Value = value.Value;
const VM = vm_mod.VM;

test "caller and caller_locations expose source call sites" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalker(arena.allocator(),
        \\def inner
        \\  [caller, caller(1, 1), caller_locations(0, 1)[0].lineno, caller_locations(0, 1)[0].label]
        \\end
        \\def outer
        \\  inner
        \\end
        \\outer
    );
    const parts = result.value.array.items;
    try testing.expectEqualStrings("(eval):5:in `inner'", parts[0].array.items[0].string);
    try testing.expectEqualStrings("(eval):7:in `outer'", parts[0].array.items[1].string);
    try testing.expectEqualStrings("(eval):7:in `outer'", parts[1].array.items[0].string);
    try testing.expectEqual(@as(i64, 5), parts[2].integer);
    try testing.expectEqualStrings("inner", parts[3].string);
}

/// Like `runTreeWalker`, with a source parser installed so `eval` and
/// `Binding#eval` can parse code at run time.
fn runTreeWalkerWithParser(gpa: std.mem.Allocator, source: [:0]const u8) !struct { value: Value, output: []u8 } {
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(gpa, &fola_ast, source);
    defer trans.deinit();
    const fola_node = translator.translate(&trans, prism.parse(prism_arena, source));
    try testing.expect(!trans.hasErrors());
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var env = env_mod.Environment.init(gpa, null);
    defer env.deinit();
    loader.install(&env);
    const result = try eval_mod.eval(fola_node, &env, gpa, &out.writer);
    return .{ .value = result, .output = try gpa.dupe(u8, out.written()) };
}

test "Kernel#eval runs code in the caller's scope, or in a binding's" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalkerWithParser(arena.allocator(),
        \\x = 1
        \\a = eval("x + 1")
        \\eval("x = 10")
        \\class Foo
        \\  def initialize
        \\    @secret = 7
        \\  end
        \\  def scope
        \\    local = 3
        \\    binding
        \\  end
        \\end
        \\b = Foo.new.scope
        \\[a, x, eval("@secret + local", b)]
    );
    const parts = result.value.array.items;
    try testing.expectEqual(@as(i64, 2), parts[0].integer);
    try testing.expectEqual(@as(i64, 10), parts[1].integer);
    try testing.expectEqual(@as(i64, 10), parts[2].integer);
}

test "Kernel#eval raises SyntaxError for code that doesn't parse" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalkerWithParser(arena.allocator(),
        \\begin
        \\  eval("1 +")
        \\  :parsed
        \\rescue SyntaxError
        \\  :syntax_error
        \\end
    );
    try testing.expectEqualStrings("syntax_error", result.value.symbol);
}

test "binding captures the scope live, in both directions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalkerWithParser(arena.allocator(),
        \\x = 1
        \\b = binding
        \\x = 5
        \\seen = b.eval("x")
        \\b.eval("x = 9")
        \\after_eval = x
        \\b.local_variable_set(:x, 42)
        \\[seen, after_eval, x, b.local_variable_get(:x), b.local_variable_defined?(:x), b.local_variable_defined?(:nope)]
    );
    const parts = result.value.array.items;
    try testing.expectEqual(@as(i64, 5), parts[0].integer);
    try testing.expectEqual(@as(i64, 9), parts[1].integer);
    try testing.expectEqual(@as(i64, 42), parts[2].integer);
    try testing.expectEqual(@as(i64, 42), parts[3].integer);
    try testing.expect(parts[4].boolean);
    try testing.expect(!parts[5].boolean);
}

test "binding outlives the method that captured it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalkerWithParser(arena.allocator(),
        \\def capture(a)
        \\  y = a * 2
        \\  binding
        \\end
        \\b = capture(3)
        \\b.local_variable_set(:y, b.local_variable_get(:y) + 1)
        \\returned = begin
        \\  b.eval("return 1")
        \\  :returned
        \\rescue LocalJumpError
        \\  :local_jump_error
        \\end
        \\[b.eval("y"), b.local_variables, returned]
    );
    const parts = result.value.array.items;
    try testing.expectEqual(@as(i64, 7), parts[0].integer);
    try testing.expectEqual(@as(usize, 2), parts[1].array.items.len);
    try testing.expectEqualStrings("a", parts[1].array.items[0].symbol);
    try testing.expectEqualStrings("y", parts[1].array.items[1].symbol);
    try testing.expectEqualStrings("local_jump_error", parts[2].symbol);
}

test "a block's binding sees the locals the block closes over" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalkerWithParser(arena.allocator(),
        \\outer = 1
        \\captured = nil
        \\[10].each { |item| inner = 2; captured = binding }
        \\captured.local_variable_set(:outer, 5)
        \\[captured.local_variables, outer, captured.eval("item + inner")]
    );
    const parts = result.value.array.items;
    const names = parts[0].array.items;
    try testing.expectEqual(@as(usize, 4), names.len);
    try testing.expectEqualStrings("item", names[0].symbol);
    try testing.expectEqualStrings("inner", names[1].symbol);
    try testing.expectEqual(@as(i64, 5), parts[1].integer);
    try testing.expectEqual(@as(i64, 12), parts[2].integer);
}

test "binding in a case/in guard copies the pattern variables" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalkerWithParser(arena.allocator(),
        \\outer = 0
        \\b = nil
        \\case [1, 2]
        \\in [first, second] if (b = binding)
        \\  :matched
        \\end
        \\b.local_variable_set(:outer, 3)
        \\[b.local_variable_get(:first), b.local_variable_get(:second), outer]
    );
    const parts = result.value.array.items;
    try testing.expectEqual(@as(i64, 1), parts[0].integer);
    try testing.expectEqual(@as(i64, 2), parts[1].integer);
    try testing.expectEqual(@as(i64, 3), parts[2].integer);
}

test "Kernel#open opens files like File.open, and defers to to_open" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalkerWithParser(arena.allocator(),
        \\class Source
        \\  def to_open
        \\    "opened"
        \\  end
        \\end
        \\first_line = open("build.zig") { |f| f.gets }
        \\handle = open("build.zig")
        \\closed_after = handle.closed?
        \\handle.close
        \\[first_line.size > 0, closed_after, open(Source.new), open(Source.new) { |s| s.upcase }]
    );
    const parts = result.value.array.items;
    try testing.expect(parts[0].boolean);
    try testing.expect(!parts[1].boolean);
    try testing.expectEqualStrings("opened", parts[2].string);
    try testing.expectEqualStrings("OPENED", parts[3].string);
}

test "user-defined eval and open methods take precedence over Kernel's" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalkerWithParser(arena.allocator(),
        \\class Door
        \\  def open
        \\    :door_open
        \\  end
        \\  def eval(x)
        \\    :door_eval
        \\  end
        \\  def run
        \\    [open, eval("1")]
        \\  end
        \\end
        \\Door.new.run
    );
    const parts = result.value.array.items;
    try testing.expectEqualStrings("door_open", parts[0].symbol);
    try testing.expectEqualStrings("door_eval", parts[1].symbol);
}

test "raised exception retains file and line backtrace after unwinding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tree = ast.Ast.init(arena.allocator());
    defer tree.deinit();
    const source: [:0]const u8 = "def crash\n raise 'boom'\nend\ncrash\n";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(arena.allocator(), &tree, source);
    defer trans.deinit();
    const node = translator.translate(&trans, prism.parse(prism_arena, source));
    try testing.expect(!trans.hasErrors());
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    defer out.deinit();
    var env = env_mod.Environment.init(arena.allocator(), null);
    defer env.deinit();
    env.script_path = "sample.rb";
    try testing.expectError(error.RaisedException, eval_mod.eval(node, &env, arena.allocator(), &out.writer));
    const trace = env.pending_exception.object.ivars.get("@backtrace").?.array.items;
    try testing.expectEqualStrings("sample.rb:2:in `raise'", trace[0].string);
    try testing.expectEqualStrings("sample.rb:4:in `crash'", trace[1].string);
}

test "debugger and binding.irb invoke the installed breakpoint hook" {
    const Hook = struct {
        var hits: usize = 0;
        fn pause(binding: *value.BindingObject, writer: *std.Io.Writer) void {
            _ = binding;
            _ = writer;
            hits += 1;
        }
    };
    Hook.hits = 0;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tree = ast.Ast.init(arena.allocator());
    defer tree.deinit();
    const source: [:0]const u8 = "x = 4\ndebugger\nbinding.irb\nx\n";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(arena.allocator(), &tree, source);
    defer trans.deinit();
    const node = translator.translate(&trans, prism.parse(prism_arena, source));
    try testing.expect(!trans.hasErrors());
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    defer out.deinit();
    var env = env_mod.Environment.init(arena.allocator(), null);
    defer env.deinit();
    env.debugger_hook = Hook.pause;
    const result = try eval_mod.eval(node, &env, arena.allocator(), &out.writer);
    try testing.expectEqual(@as(i64, 4), result.integer);
    try testing.expectEqual(@as(usize, 2), Hook.hits);
}

test "begin rescue ensure matches exception class and binds exception" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalker(arena.allocator(),
        \\begin
        \\  raise ArgumentError, "test"
        \\rescue ArgumentError => e
        \\  puts e.class.name == "ArgumentError"
        \\ensure
        \\  puts true
        \\end
    );
    try testing.expectEqualStrings("true\ntrue\n", result.output);
}

test "retry reruns protected body and ensure runs once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalker(arena.allocator(),
        \\attempts = 0
        \\begin
        \\  attempts += 1
        \\  raise ArgumentError, "again" if attempts == 1
        \\  attempts
        \\rescue ArgumentError => e
        \\  retry
        \\ensure
        \\  puts "done"
        \\end
    );
    try testing.expectEqual(@as(i64, 2), result.value.integer);
    try testing.expectEqualStrings("done\n", result.output);
}

test "unmatched exception propagates after ensure" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tree = ast.Ast.init(arena.allocator());
    defer tree.deinit();
    const source: [:0]const u8 = "begin\n raise ArgumentError, 'x'\nrescue TypeError\n false\nensure\n puts true\nend\n";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(arena.allocator(), &tree, source);
    defer trans.deinit();
    const node = translator.translate(&trans, prism.parse(prism_arena, source));
    try testing.expect(!trans.hasErrors());
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    defer out.deinit();
    var env = env_mod.Environment.init(arena.allocator(), null);
    defer env.deinit();
    try testing.expectError(error.RaisedException, eval_mod.eval(node, &env, arena.allocator(), &out.writer));
    try testing.expectEqualStrings("true\n", out.written());
}

test "exception globals and inheritance are visible in rescue" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalker(arena.allocator(),
        \\begin
        \\  raise ArgumentError, "bad input"
        \\rescue StandardError => e
        \\  [$! == e, $@ == e.backtrace, e.message == "bad input", e.class.superclass.name == "StandardError"]
        \\end
    );
    for (result.value.array.items) |item| try testing.expect(item.boolean);
}

test "ensure runs on return from a method" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalker(arena.allocator(),
        \\def answer
        \\  begin
        \\    return 42
        \\  ensure
        \\    puts "finished"
        \\  end
        \\end
        \\answer
    );
    try testing.expectEqual(@as(i64, 42), result.value.integer);
    try testing.expectEqualStrings("finished\n", result.output);
}

test "actors exchange messages and return a final result" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalker(arena.allocator(),
        \\actor = Ractor.new do
        \\  first = Ractor.receive
        \\  Ractor.yield(first + 1)
        \\  Ractor.receive * 2
        \\end
        \\actor.send(4)
        \\first = actor.take
        \\actor.send(6)
        \\[first, actor.take, actor.alive?]
    );
    try testing.expectEqual(@as(i64, 5), result.value.array.items[0].integer);
    try testing.expectEqual(@as(i64, 12), result.value.array.items[1].integer);
    try testing.expect(!result.value.array.items[2].boolean);
}

test "actor messages copy nested mutable values in both directions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalker(arena.allocator(),
        \\source = [[1], {name: 'before'}]
        \\actor = Actor.new do
        \\  message = Actor.receive
        \\  message[0][0] = 7
        \\  Actor.yield(message)
        \\  message[1][:name] = 'inside'
        \\  message[0][0]
        \\end
        \\actor.send(source)
        \\copy = actor.take
        \\value = actor.take
        \\[source[0][0], source[1][:name], copy[0][0], copy[1][:name], value]
    );
    const items = result.value.array.items;
    try testing.expectEqual(@as(i64, 1), items[0].integer);
    try testing.expectEqualStrings("before", items[1].string);
    try testing.expectEqual(@as(i64, 7), items[2].integer);
    try testing.expectEqualStrings("before", items[3].string);
    try testing.expectEqual(@as(i64, 7), items[4].integer);
}

test "actor block cannot capture its creator's local variable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.UndefinedVariable, runTreeWalker(arena.allocator(),
        \\secret = [1]
        \\actor = Ractor.new { secret }
        \\actor.take
    ));
}

test "actor startup arguments are copied before its block runs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalker(arena.allocator(),
        \\source = [3]
        \\actor = Ractor.new(source) do |message|
        \\  message[0] = 9
        \\  message
        \\end
        \\received = actor.take
        \\[source[0], received[0]]
    );
    try testing.expectEqual(@as(i64, 3), result.value.array.items[0].integer);
    try testing.expectEqual(@as(i64, 9), result.value.array.items[1].integer);
}

test "actors reject unshareable message objects" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.RaisedException, runTreeWalker(arena.allocator(),
        \\actor = Ractor.new { Ractor.receive }
        \\actor.send(Object.new)
    ));
}

test "actors cannot reach shared thread state" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.UndefinedConstant, runTreeWalker(arena.allocator(),
        \\actor = Ractor.new { Thread.main }
        \\actor.take
    ));
}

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

test "FFI loads libc and calls getpid through the interpreter" {
    const source =
        \\require 'ffi'
        \\module LibC
        \\  extend FFI::Library
        \\  ffi_lib FFI::LIBC
        \\  attach_function :getpid, [], :int
        \\end
        \\LibC.getpid == Process.pid
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const walked = try runTreeWalker(arena.allocator(), source);
    try testing.expect(walked.value.boolean);
}

test "FFI converts signed int string pointer and void with aliases and fallback loading" {
    const source =
        \\require 'ffi'
        \\module C
        \\  extend FFI::Library
        \\  ffi_lib ['fola-library-that-does-not-exist.so', 'c']
        \\  attach_function :absolute, :abs, [:int], :int
        \\  attach_function :find, :strchr, [:string, :int], :string
        \\  attach_function :strdup, [:string], :pointer
        \\  attach_function :strcmp, [:pointer, :string], :int
        \\  attach_function :free, [:pointer], :void
        \\end
        \\p = C.strdup('shared')
        \\[C.absolute(-42), C.find('hello', 108), C.find('hello', 120), C.strcmp(p, 'shared'), p.address > 0, C.free(p), C.free(nil)] == [42, 'llo', nil, 0, true, nil, nil]
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const walked = try runTreeWalker(arena.allocator(), source);
    try testing.expect(walked.value.boolean);
}

test "FFI struct maps aligned fields and shares memory with C" {
    const source =
        \\require 'ffi'
        \\module C
        \\  extend FFI::Library
        \\  ffi_lib
    ++ " '" ++ @import("ffi_fixture").path ++ "'\n" ++
        \\  attach_function :fola_record_clear, [:pointer], :void
        \\  attach_function :fola_negative, [], :int
        \\  attach_function :fola_six, [:int, :int, :int, :int, :int, :int], :int
        \\end
        \\class Record < FFI::Struct
        \\  layout :number, :int, :text, :string, :data, :pointer
        \\end
        \\r = Record.new
        \\r[:number] = -17
        \\r[:text] = 'hello'
        \\before = [r[:number], r[:text], r[:data], Record.offset_of(:number), Record.offset_of(:text) >= 4]
        \\C.fola_record_clear(r.to_ptr)
        \\[before, r[:number], r[:text], C.fola_negative, C.fola_six(1, 2, 3, 4, 5, 6)] == [[-17, 'hello', nil, 0, true], 0, nil, -123, 21]
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const walked = try runTreeWalker(arena.allocator(), source);
    try testing.expect(walked.value.boolean);
}

test "FFI reports missing libraries symbols and invalid signatures" {
    const source =
        \\require 'ffi'
        \\module C
        \\  extend FFI::Library
        \\  ffi_lib 'c'
        \\  attach_function :abs, [:int], :int
        \\end
        \\missing_library = false
        \\begin
        \\  C.ffi_lib 'fola-library-that-does-not-exist.so'
        \\rescue LoadError
        \\  missing_library = true
        \\end
        \\missing_symbol = false
        \\begin
        \\  C.attach_function :fola_missing_symbol, [], :int
        \\rescue FFI::NotFoundError
        \\  missing_symbol = true
        \\end
        \\bad_signature = false
        \\begin
        \\  C.attach_function :abs, [:void], :int
        \\rescue ArgumentError
        \\  bad_signature = true
        \\end
        \\bad_type = false
        \\begin
        \\  C.abs('wrong')
        \\rescue TypeError
        \\  bad_type = true
        \\end
        \\[missing_library, missing_symbol, bad_signature, bad_type, C.abs(-2)] == [true, true, true, true, 2]
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const walked = try runTreeWalker(arena.allocator(), source);
    try testing.expect(walked.value.boolean);
}

test "FFI callbacks capture locals survive calls and reenter native functions" {
    const source =
        \\require 'ffi'
        \\module C
        \\  extend FFI::Library
        \\  ffi_lib
    ++ " '" ++ @import("ffi_fixture").path ++ "'\n" ++
        \\  attach_function :fola_apply, [:pointer, :int], :int
        \\  attach_function :fola_save_callback, [:pointer], :void
        \\  attach_function :fola_call_saved, [:int], :int
        \\  attach_function :fola_negative, [], :int
        \\  attach_function :fola_apply_string, [:pointer, :string], :string
        \\end
        \\def make_callback
        \\  offset = 7
        \\  FFI::Function.new(:int, [:int]) { |value| value + offset + C.fola_negative }
        \\end
        \\callback = make_callback
        \\C.fola_save_callback(callback.to_ptr)
        \\text = FFI::Function.new(:string, [:string]) { |value| value + '!' }
        \\[C.fola_apply(callback, 10), C.fola_call_saved(20), C.fola_apply_string(text, 'hello')] == [-106, -96, 'hello!']
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const walked = try runTreeWalker(arena.allocator(), source);
    try testing.expect(walked.value.boolean);
}

test "FFI memory pointers and arrays share mutations with C" {
    const source =
        \\require 'ffi'
        \\module C
        \\  extend FFI::Library
        \\  ffi_lib
    ++ " '" ++ @import("ffi_fixture").path ++ "'\n" ++
        \\  attach_function :increment, :fola_increment, [:pointer, :int], :int
        \\  attach_function :increment_array, :fola_increment, [:int_array, :int], :int
        \\  attach_function :fola_string_count, [:string_array], :int
        \\end
        \\buffer = FFI::MemoryPointer.new(:int, 3)
        \\buffer.write_array_of_int([1, -2, 3])
        \\sum = C.increment(buffer.to_ptr, 3)
        \\values = [4, 5]
        \\array_sum = C.increment_array(values, 2)
        \\text = FFI::MemoryPointer.new(:char, 16)
        \\text.write_string('shared')
        \\[sum, buffer.read_array_of_int(3), buffer.read_int, buffer.size, array_sum, values, C.fola_string_count(['a', 'b']), C.fola_string_count([]), C.fola_string_count(nil), text.read_string] == [5, [2, -1, 4], 2, 12, 11, [5, 6], 2, 0, 0, 'shared']
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const walked = try runTreeWalker(arena.allocator(), source);
    try testing.expect(walked.value.boolean);
}

test "FFI callback errors return through C and memory bounds are checked" {
    const source =
        \\require 'ffi'
        \\module C
        \\  extend FFI::Library
        \\  ffi_lib
    ++ " '" ++ @import("ffi_fixture").path ++ "'\n" ++
        \\  attach_function :fola_apply, [:pointer, :int], :int
        \\end
        \\callback = FFI::Function.new(:int, [:int]) { |value| raise 'callback failed' }
        \\raised = false
        \\begin
        \\  C.fola_apply(callback, 1)
        \\rescue RuntimeError
        \\  raised = true
        \\end
        \\bounds = false
        \\buffer = FFI::MemoryPointer.new(:int)
        \\begin
        \\  buffer.read_array_of_int(2)
        \\rescue ArgumentError
        \\  bounds = true
        \\end
        \\valid = FFI::Function.new(:int, [:int]) { |value| value - 1 }
        \\[raised, bounds, C.fola_apply(valid, 0)] == [true, true, -1]
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const walked = try runTreeWalker(arena.allocator(), source);
    try testing.expect(walked.value.boolean);
}

test "FFI void callbacks receive struct pointers and C observes field writes" {
    const source =
        \\require 'ffi'
        \\module C
        \\  extend FFI::Library
        \\  ffi_lib
    ++ " '" ++ @import("ffi_fixture").path ++ "'\n" ++
        \\  attach_function :fola_apply_void, [:pointer, :pointer], :void
        \\  attach_function :fola_record_clear, [:pointer], :void
        \\end
        \\class Record < FFI::Struct
        \\  layout :number, :int, :text, :string, :data, :pointer
        \\end
        \\record = Record.new
        \\record[:number] = 12
        \\record[:text] = 'owned'
        \\record[:data] = FFI::MemoryPointer.new(:int)
        \\callback = FFI::Function.new(:void, [:pointer]) { |pointer| C.fola_record_clear(pointer) }
        \\C.fola_apply_void(callback, record)
        \\[record[:number], record[:text], record[:data]] == [0, nil, nil]
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const walked = try runTreeWalker(arena.allocator(), source);
    try testing.expect(walked.value.boolean);
}

test "FFI rejects invalid arrays callbacks and buffer sizes before calling C" {
    const source =
        \\require 'ffi'
        \\module C
        \\  extend FFI::Library
        \\  ffi_lib
    ++ " '" ++ @import("ffi_fixture").path ++ "'\n" ++
        \\  attach_function :fola_increment, [:int_array, :int], :int
        \\  attach_function :fola_apply, [:pointer, :int], :int
        \\end
        \\errors = 0
        \\begin
        \\  C.fola_increment([1, 'wrong'], 2)
        \\rescue TypeError
        \\  errors += 1
        \\end
        \\begin
        \\  FFI::Function.new(:int, [:void]) { 1 }
        \\rescue ArgumentError
        \\  errors += 1
        \\end
        \\begin
        \\  FFI::MemoryPointer.new(:int, -1)
        \\rescue ArgumentError
        \\  errors += 1
        \\end
        \\begin
        \\  FFI::MemoryPointer.new(:int, 0).read_int
        \\rescue ArgumentError
        \\  errors += 1
        \\end
        \\begin
        \\  FFI::MemoryPointer.new(:char, 2).write_string('too long')
        \\rescue ArgumentError
        \\  errors += 1
        \\end
        \\begin
        \\  C.attach_function :fola_increment, [], :int_array
        \\rescue ArgumentError
        \\  errors += 1
        \\end
        \\bad = FFI::Function.new(:int, [:int]) { |value| 'wrong' }
        \\begin
        \\  C.fola_apply(bad, 1)
        \\rescue TypeError
        \\  errors += 1
        \\end
        \\errors == 7
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const walked = try runTreeWalker(arena.allocator(), source);
    try testing.expect(walked.value.boolean);
}

test "native extension loads Zig shared library once and calls registered methods" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalker(arena.allocator(), "first = require './" ++ @import("native_fixture").path ++ "'\n" ++
        "second = require './" ++ @import("native_fixture").path ++ "'\n" ++
        "[first, second, NativeMath.add(19, 23)]");
    try testing.expect(result.value.array.items[0].boolean);
    try testing.expect(!result.value.array.items[1].boolean);
    try testing.expectEqual(@as(i64, 42), result.value.array.items[2].integer);
}

test "native extension rejects invalid arguments and propagates native errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalker(arena.allocator(), "require './" ++ @import("native_fixture").path ++ "'\n" ++
        \\errors = 0
        \\begin
        \\  NativeMath.add('bad', 2)
        \\rescue TypeError
        \\  errors += 1
        \\end
        \\begin
        \\  NativeMath.add(2147483647 * 2147483647 * 2, 2147483647 * 2147483647 * 2)
        \\rescue RuntimeError
        \\  errors += 1
        \\end
        \\errors
    );
    try testing.expectEqual(@as(i64, 2), result.value.integer);
}

//------------------------------------------------------------------------------
// Classes, modules, ivars and method calls compiled from source (issue #209)
//------------------------------------------------------------------------------

/// Asserts `source` runs on the VM to the integer `expected`, printing
/// `expected_output`, and that the tree-walker agrees on both.
fn expectBothInteger(source: [:0]const u8, expected: i64, expected_output: []const u8) !void {
    const gpa = testing.allocator;
    const compiled = try runVm(gpa, source);
    defer gpa.free(compiled.output);
    try testing.expectEqual(expected, compiled.value.integer);
    try testing.expectEqualStrings(expected_output, compiled.output);
    try expectSameResult(testing.allocator, source);
}

test "e2e VM: a class with ivars, inheritance and method calls (issue #209 acceptance)" {
    try expectBothInteger(
        \\class Animal
        \\  def initialize(name_len, legs)
        \\    @name_len = name_len
        \\    @legs = legs
        \\  end
        \\  def legs
        \\    @legs
        \\  end
        \\  def describe
        \\    legs * 10 + @name_len
        \\  end
        \\end
        \\class Dog < Animal
        \\  def initialize(name_len)
        \\    @name_len = name_len
        \\    @legs = 4
        \\    @tricks = 0
        \\  end
        \\  def learn(n)
        \\    @tricks = @tricks + n
        \\    self
        \\  end
        \\  def tricks
        \\    @tricks
        \\  end
        \\end
        \\d = Dog.new(3)
        \\d.learn(2).learn(5)
        \\puts d.describe
        \\puts d.tricks
        \\a = Animal.new(5, 2)
        \\a.describe + d.tricks
        \\
    , 32, "43\n7\n");
}

test "e2e VM: module methods mixed in with include can call the including class's methods" {
    try expectBothInteger(
        \\module Greeter
        \\  def greet
        \\    puts "hello"
        \\    secret + 1
        \\  end
        \\end
        \\class Person
        \\  include Greeter
        \\  def secret
        \\    41
        \\  end
        \\end
        \\Person.new.greet
        \\
    , 42, "hello\n");
}

test "e2e VM: class methods and a top-level def called from a method" {
    try expectBothInteger(
        \\class Counter
        \\  def self.starting_at(n)
        \\    c = new
        \\    c.set(n)
        \\  end
        \\  def set(n)
        \\    @count = n
        \\    self
        \\  end
        \\  def increment
        \\    @count = @count + 1
        \\    self
        \\  end
        \\  def count
        \\    @count
        \\  end
        \\  def double
        \\    @count = helper(@count)
        \\    self
        \\  end
        \\end
        \\def helper(x)
        \\  x * 2
        \\end
        \\Counter.starting_at(5).increment.double.count
        \\
    , 12, "");
}

test "e2e VM: overridden methods dispatch on the receiver's class at one call site" {
    // `sq.twice` calls `area` on self from a Shape method, so that single
    // call site sees Square and (through `Shape.new(i).twice`) Shape
    // receivers, and has to keep them apart in its inline cache.
    try expectBothInteger(
        \\class Shape
        \\  def initialize(n)
        \\    @n = n
        \\  end
        \\  def area
        \\    0
        \\  end
        \\  def twice
        \\    area * 2
        \\  end
        \\end
        \\class Square < Shape
        \\  def area
        \\    @n * @n
        \\  end
        \\end
        \\class Circle < Shape
        \\  def area
        \\    3 * @n * @n
        \\  end
        \\end
        \\total = 0
        \\i = 0
        \\while i < 10
        \\  total = total + Square.new(i).twice + Circle.new(i).twice + Shape.new(i).twice
        \\  i = i + 1
        \\end
        \\total
        \\
    , 2 * 285 + 2 * 3 * 285, "");
}

test "e2e VM: reopening a class keeps its existing methods" {
    try expectBothInteger(
        \\class Counter
        \\  def set(n)
        \\    @count = n
        \\    self
        \\  end
        \\  def count
        \\    @count
        \\  end
        \\end
        \\class Counter
        \\  def double
        \\    @count = @count * 2
        \\    self
        \\  end
        \\end
        \\Counter.new.set(6).double.count
        \\
    , 12, "");
}

test "e2e VM: a method redefined after a call site has run takes effect" {
    // `read`'s `b.value` call site has cached Box#value by the time the
    // class is reopened; redefining the method must invalidate that cache.
    try expectBothInteger(
        \\class Box
        \\  def value
        \\    1
        \\  end
        \\end
        \\def read(b)
        \\  b.value
        \\end
        \\b = Box.new
        \\first = read(b)
        \\class Box
        \\  def value
        \\    10
        \\  end
        \\end
        \\first + read(b)
        \\
    , 11, "");
}

test "e2e VM: a class body evaluates to its last expression" {
    try expectBothInteger("x = class Seven\n  7\nend\nx\n", 7, "");
}

test "e2e VM: class-level ivars and self in a class body" {
    try expectBothInteger(
        \\class Config
        \\  @limit = 3
        \\  def self.limit
        \\    @limit
        \\  end
        \\  def self.bump
        \\    @limit = @limit + 1
        \\  end
        \\  self.bump
        \\end
        \\Config.limit
        \\
    , 4, "");
}

test "e2e VM: reopening a class with a different superclass reports SuperclassMismatch" {
    const gpa = testing.allocator;
    try testing.expectError(error.SuperclassMismatch, runVm(gpa,
        \\class A
        \\end
        \\class B
        \\end
        \\class A < B
        \\end
        \\
    ));
}

test "tree-walker: reopening with another superclass, or as the wrong kind, raises TypeError" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalker(arena.allocator(),
        \\class A
        \\end
        \\class B
        \\end
        \\module M
        \\end
        \\def attempt
        \\  yield
        \\  "no error"
        \\rescue TypeError => e
        \\  e.message
        \\end
        \\[attempt { class A < B; end }, attempt { class M; end }, attempt { module A; end }, attempt { class A < Object; end }]
    );
    const parts = result.value.array.items;
    try testing.expectEqualStrings("superclass mismatch for class A", parts[0].string);
    try testing.expectEqualStrings("M is not a class", parts[1].string);
    try testing.expectEqualStrings("A is not a module", parts[2].string);
    try testing.expectEqualStrings("no error", parts[3].string);
}

test "tree-walker: a reopened module adds methods seen by classes that already include it" {
    try expectSameResult(testing.allocator,
        \\module Sized
        \\  def size
        \\    2
        \\  end
        \\end
        \\class Pair
        \\  include Sized
        \\end
        \\module Sized
        \\  def double_size
        \\    size * 2
        \\  end
        \\end
        \\Pair.new.double_size
        \\
    );
}

test "e2e VM: an undefined constant reports UndefinedConstant" {
    try testing.expectError(error.UndefinedConstant, runVm(testing.allocator, "Missing.new\n"));
}

test "e2e VM: $count = 0; $count += 1 (issue #210 acceptance)" {
    try expectBothInteger("$count = 0\n$count += 1\n$count\n", 1, "");
}

test "e2e VM: globals are shared across methods, class bodies and loops" {
    try expectBothInteger(
        \\$calls = 0
        \\def tick
        \\  $calls += 1
        \\end
        \\class Tracker
        \\  $calls = $calls + 10
        \\  def bump
        \\    tick
        \\    $calls
        \\  end
        \\end
        \\i = 0
        \\while i < 3
        \\  tick
        \\  i += 1
        \\end
        \\puts $calls
        \\Tracker.new.bump
        \\
    , 14, "13\n");
}

test "e2e VM: a global assignment evaluates to the assigned value" {
    try expectBothInteger("x = ($g = 5) + 1\nx + $g\n", 11, "");
}

test "e2e VM: an unset global reads as nil" {
    try expectSameResult(testing.allocator, "$never_set\n");
    const result = try runVm(testing.allocator, "$never_set\n");
    defer testing.allocator.free(result.output);
    try testing.expect(result.value == .nil);
}

test "e2e VM: $PROGRAM_NAME and $0 are nil without a script path, as on the tree-walker" {
    try expectSameResult(testing.allocator, "$0\n");
    try expectSameResult(testing.allocator, "$PROGRAM_NAME\n");
}
