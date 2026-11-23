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
const gc_heap = @import("gc_heap.zig");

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

test "__FILE__ and __LINE__ evaluate to the script path and source line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runTreeWalkerWithParser(arena.allocator(),
        \\x = __LINE__
        \\[x, __LINE__, __FILE__.class]
    );
    const items = result.value.array.items;
    try testing.expectEqual(@as(i64, 1), items[0].integer);
    try testing.expectEqual(@as(i64, 2), items[1].integer);
    try testing.expectEqualStrings("String", items[2].class.name);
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
    try testing.expectError(error.RaisedException, runTreeWalker(arena.allocator(),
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
    var machine = try VM.init(gpa, &c.chunk, &out.writer);
    defer machine.deinit();

    const result = try machine.run();
    return .{ .value = result, .output = try gpa.dupe(u8, out.written()) };
}

/// Runs `source` on the VM, expecting it to end with an uncaught
/// `class_name` exception saying `message`.
fn expectVmUncaught(gpa: std.mem.Allocator, source: [:0]const u8, class_name: []const u8, message: []const u8) !void {
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(gpa, &fola_ast, source);
    defer trans.deinit();
    const fola_node = translator.translate(&trans, prism.parse(prism_arena, source));
    try testing.expect(!trans.hasErrors());
    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(fola_node);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var machine = try VM.init(gpa, &c.chunk, &out.writer);
    defer machine.deinit();
    try testing.expectError(error.UncaughtException, machine.run());
    const exc = machine.uncaught_exception;
    try testing.expect(exc == .object);
    try testing.expectEqualStrings(class_name, exc.object.class.name);
    try testing.expectEqualStrings(message, exc.object.ivars.get("@message").?.string);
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

test "e2e VM: an undefined constant raises NameError" {
    try expectBothRaise("Missing.new", "NameError", "uninitialized constant Missing");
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

//------------------------------------------------------------------------------
// Blocks, yield, raise and begin/rescue/ensure/retry (issue #211)
//------------------------------------------------------------------------------

/// Runs `source` on the VM (under the leak-checking allocator) and on the
/// tree-walker (in an arena: its exception objects and backtraces outlive
/// `eval`), and checks both print `expected_output` and end with equal
/// values.
fn expectBothPrint(source: [:0]const u8, expected_output: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const walked = try runTreeWalker(arena.allocator(), source);
    try testing.expectEqualStrings(expected_output, walked.output);

    const gpa = testing.allocator;
    const compiled = try runVm(gpa, source);
    defer gpa.free(compiled.output);
    try testing.expectEqualStrings(expected_output, compiled.output);
    try testing.expect(walked.value.equals(compiled.value));
}

/// Runs `source` on both, expecting each to end with an uncaught exception
/// after printing `expected_output`.
fn expectBothUncaught(source: [:0]const u8, expected_output: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tree = ast.Ast.init(a);
    defer tree.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(a, &tree, source);
    defer trans.deinit();
    const node = translator.translate(&trans, prism.parse(prism_arena, source));
    try testing.expect(!trans.hasErrors());

    var walker_out: std.Io.Writer.Allocating = .init(a);
    var env = env_mod.Environment.init(a, null);
    defer env.deinit();
    try testing.expectError(error.RaisedException, eval_mod.eval(node, &env, a, &walker_out.writer));
    try testing.expectEqualStrings(expected_output, walker_out.written());

    const gpa = testing.allocator;
    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(node);
    var vm_out: std.Io.Writer.Allocating = .init(gpa);
    defer vm_out.deinit();
    var machine = try VM.init(gpa, &c.chunk, &vm_out.writer);
    defer machine.deinit();
    try testing.expectError(error.UncaughtException, machine.run());
    try testing.expectEqualStrings(expected_output, vm_out.written());
}

/// Runs `source` on both engines inside `begin ... rescue class_name =>
/// e`, checking each rescues it and reads `message` from it.
fn expectBothRaise(source: []const u8, class_name: []const u8, message: []const u8) !void {
    const gpa = testing.allocator;
    const wrapped = try std.fmt.allocPrintSentinel(gpa, "begin\n{s}\nrescue {s} => e\n  puts e.message\nend\n", .{ source, class_name }, 0);
    defer gpa.free(wrapped);
    const expected = try std.fmt.allocPrint(gpa, "{s}\n", .{message});
    defer gpa.free(expected);
    expectBothPrint(wrapped, expected) catch |err| {
        std.debug.print("raising mismatch for: {s}\n", .{source});
        return err;
    };
}

test "e2e VM: a block passed to a user method, yielded to with arguments (issue #211 acceptance)" {
    try expectBothInteger(
        \\def each_up_to(n)
        \\  i = 1
        \\  while i <= n
        \\    yield i, i * i
        \\    i += 1
        \\  end
        \\  n
        \\end
        \\total = 0
        \\each_up_to(3) do |k, sq|
        \\  puts sq
        \\  total += k
        \\end
        \\total * 100 + each_up_to(2) { |k, sq| total = total + sq }
        \\
    , 602, "1\n4\n9\n");
}

test "e2e VM: yield evaluates to the block's value, and a block's locals stay inside it" {
    try expectBothInteger(
        \\def twice
        \\  yield(yield(1))
        \\end
        \\x = 10
        \\r = twice { |v| inner = v * 3; inner + x }
        \\r
        \\
    , 49, "");
}

test "e2e VM: block params shadow outer locals; missing args are nil and extras dropped" {
    try expectBothPrint(
        \\def give
        \\  yield 1, 2, 3
        \\end
        \\def give_none
        \\  yield
        \\end
        \\x = 100
        \\puts give { |x| x }
        \\puts x
        \\puts give_none { |a, b| a == b }
        \\puts give { |a, b| a + b }
        \\
    , "1\n100\ntrue\n3\n");
}

test "e2e VM: nested blocks reach locals two scopes out" {
    try expectBothInteger(
        \\def each_of(a, b)
        \\  yield a
        \\  yield b
        \\end
        \\sum = 0
        \\each_of(1, 2) do |i|
        \\  scale = 10
        \\  each_of(i, i) do |j|
        \\    sum = sum + j * scale
        \\  end
        \\end
        \\sum
        \\
    , 60, "");
}

test "e2e VM: blocks passed to methods on objects and classes, with self from where the block was written" {
    try expectBothPrint(
        \\class Box
        \\  def initialize(v)
        \\    @v = v
        \\  end
        \\  def map_value
        \\    yield @v
        \\  end
        \\  def self.build(v)
        \\    yield new(v)
        \\  end
        \\end
        \\class Doubler
        \\  def initialize
        \\    @factor = 2
        \\  end
        \\  def run(box)
        \\    box.map_value { |v| v * @factor }
        \\  end
        \\end
        \\puts Doubler.new.run(Box.new(21))
        \\Box.build(5) { |b| b.map_value { |v| v + 1 } }
        \\
    , "42\n");
}

test "e2e VM: yield inside a block yields to the block of the method that wrote it" {
    try expectBothInteger(
        \\def inner
        \\  yield 2
        \\end
        \\def outer
        \\  inner { |n| yield(n) * 10 }
        \\end
        \\outer { |n| n + 1 }
        \\
    , 30, "");
}

test "e2e VM: block_given? inside a method and inside a block it passes on" {
    try expectBothPrint(
        \\def maybe
        \\  if block_given?
        \\    yield
        \\  else
        \\    :no_block
        \\  end
        \\end
        \\def relay
        \\  maybe { block_given? }
        \\end
        \\puts maybe
        \\puts maybe { :got_block }
        \\puts relay
        \\puts relay { 1 }
        \\
    , "no_block\ngot_block\nfalse\ntrue\n");
}

test "e2e VM: rescue matches by class and subclass, binds => e, and reads the message" {
    try expectBothPrint(
        \\class AppError < StandardError
        \\end
        \\class NotFound < AppError
        \\end
        \\def lookup(kind)
        \\  if kind == 1
        \\    raise NotFound, "missing thing"
        \\  elsif kind == 2
        \\    raise ArgumentError.new("bad arg")
        \\  elsif kind == 3
        \\    raise "plain"
        \\  end
        \\  :found
        \\end
        \\def attempt(kind)
        \\  begin
        \\    lookup(kind)
        \\  rescue TypeError, AppError => e
        \\    puts e.message
        \\    :app
        \\  rescue ArgumentError => e
        \\    puts e.message
        \\    :arg
        \\  rescue => e
        \\    puts e.message
        \\    :other
        \\  end
        \\end
        \\puts attempt(0)
        \\puts attempt(1)
        \\puts attempt(2)
        \\puts attempt(3)
        \\
    , "found\nmissing thing\napp\nbad arg\narg\nplain\nother\n");
}

test "e2e VM: raising a class uses its name as the message" {
    try expectBothPrint(
        \\class Oops < StandardError
        \\end
        \\begin
        \\  raise Oops
        \\rescue Oops => e
        \\  puts e.message
        \\end
        \\
    , "Oops\n");
}

test "e2e VM: begin/rescue value, else on success, and ensure on both paths" {
    try expectBothPrint(
        \\def run(fail_it)
        \\  begin
        \\    puts "body"
        \\    raise "boom" if fail_it
        \\    1
        \\  rescue
        \\    puts "rescued"
        \\    2
        \\  else
        \\    puts "else"
        \\    3
        \\  ensure
        \\    puts "ensure"
        \\    4
        \\  end
        \\end
        \\puts run(false)
        \\puts run(true)
        \\
    , "body\nelse\nensure\n3\nbody\nrescued\nensure\n2\n");
}

test "e2e VM: retry reruns the protected body, and ensure runs once (issue #211 acceptance)" {
    try expectBothPrint(
        \\attempts = 0
        \\result = begin
        \\  attempts += 1
        \\  raise ArgumentError, "again" if attempts < 3
        \\  attempts * 10
        \\rescue ArgumentError => e
        \\  puts e.message
        \\  retry
        \\ensure
        \\  puts "done"
        \\end
        \\puts result
        \\attempts
        \\
    , "again\nagain\ndone\n30\n");
}

test "e2e VM: locals assigned before a raise keep their values in the rescue and after" {
    try expectBothPrint(
        \\a = 1
        \\begin
        \\  b = 2
        \\  c = a + b
        \\  raise "stop"
        \\  c = 100
        \\rescue => err
        \\  d = c * 10
        \\end
        \\msg = begin
        \\  raise "inline"
        \\rescue => e
        \\  e.message
        \\end
        \\puts msg
        \\puts a + b + c + d
        \\
    , "inline\n36\n");
}

test "e2e VM: an exception raised inside a block unwinds through the yielding method" {
    try expectBothPrint(
        \\def each_item
        \\  yield 1
        \\  yield 2
        \\  puts "not reached"
        \\end
        \\seen = 0
        \\begin
        \\  each_item do |i|
        \\    seen = seen + i
        \\    raise IndexError, "at two" if i == 2
        \\  end
        \\rescue IndexError => e
        \\  puts seen
        \\end
        \\def guarded
        \\  yield
        \\rescue => e
        \\  :guarded
        \\end
        \\guarded { raise "x" }
        \\
    , "3\n");
}

test "e2e VM: a bare raise in a rescue re-raises the exception to an outer handler" {
    try expectBothPrint(
        \\begin
        \\  begin
        \\    raise KeyError, "inner"
        \\  rescue KeyError
        \\    puts "logging"
        \\    raise
        \\  end
        \\rescue IndexError => e
        \\  puts e.message
        \\end
        \\
    , "logging\ninner\n");
}

test "e2e VM: an unmatched exception runs ensure blocks, outermost last, then is uncaught" {
    try expectBothUncaught(
        \\def risky
        \\  begin
        \\    raise ArgumentError, "x"
        \\  rescue TypeError
        \\    puts "wrong rescue"
        \\  ensure
        \\    puts "inner ensure"
        \\  end
        \\end
        \\begin
        \\  risky
        \\ensure
        \\  puts "outer ensure"
        \\end
        \\
    , "inner ensure\nouter ensure\n");
}

test "e2e VM: a bare rescue catches StandardError but not Exception" {
    try expectBothUncaught(
        \\class Fatal < Exception
        \\end
        \\begin
        \\  raise Fatal
        \\rescue
        \\  puts "caught"
        \\end
        \\
    , "");
}

test "e2e VM: retry outside a rescue clause, and inside a block, is rejected" {
    const gpa = testing.allocator;
    try testing.expectError(error.UnsupportedNode, runVm(gpa, "begin\n  retry\nrescue\n  1\nend\n"));
    try testing.expectError(error.UnsupportedNode, runVm(gpa,
        \\def call_it
        \\  yield
        \\end
        \\begin
        \\  raise "x"
        \\rescue
        \\  call_it { retry }
        \\end
        \\
    ));
}

//------------------------------------------------------------------------------
// Issue #212: full `def` parameter support
//------------------------------------------------------------------------------

/// Runs `source` on the tree-walker and the VM and asserts both produce an
/// equal result value and the same output. Unlike `expectSameResult`, the
/// result is compared while the VM is still alive, so it can be an Array
/// or Hash the VM built (the VM frees those in `deinit`). The tree-walker
/// runs on an arena, since its arrays and hashes are left for a collector.
fn expectSameValue(source: [:0]const u8) !void {
    return expectSameValueWith(testing.allocator, source);
}

/// `expectSameValue`, running the VM on `gpa` (pass an arena for programs
/// whose results the VM doesn't free yet, such as big integers).
fn expectSameValueWith(gpa: std.mem.Allocator, source: [:0]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const walked = try runTreeWalker(arena.allocator(), source);

    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(gpa, &fola_ast, source);
    defer trans.deinit();
    const fola_node = translator.translate(&trans, prism.parse(prism_arena, source));
    try testing.expect(!trans.hasErrors());
    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(fola_node);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var machine = try VM.init(gpa, &c.chunk, &out.writer);
    defer machine.deinit();
    const result = try machine.run();

    try testing.expectEqualStrings(walked.output, out.written());
    if (!sameValue(walked.value, result)) {
        std.debug.print("tree-walker: {any}\nVM: {any}\n", .{ walked.value, result });
        return error.TestExpectedEqual;
    }
}

/// Like `Value.equals`, but also compares Ranges (Objects, so `equals`
/// compares them by identity) by their bounds, recursing into arrays and
/// hashes (whose order must match too), so a value built by each engine
/// can be cross-checked.
fn sameValue(a: Value, b: Value) bool {
    switch (a) {
        .array => |x| {
            if (b != .array or x.items.len != b.array.items.len) return false;
            for (x.items, b.array.items) |p, q| if (!sameValue(p, q)) return false;
            return true;
        },
        .hash => |x| {
            if (b != .hash or x.entries.count() != b.hash.entries.count()) return false;
            for (x.entries.keys(), x.entries.values(), b.hash.entries.keys(), b.hash.entries.values()) |pk, pv, qk, qv| {
                if (!std.mem.eql(u8, pk, qk) or !sameValue(pv, qv)) return false;
            }
            return true;
        },
        .object => |x| {
            const r = x.native_range orelse return a.equals(b);
            if (b != .object) return false;
            const other = b.object.native_range orelse return false;
            return std.meta.eql(r, other);
        },
        else => return a.equals(b),
    }
}

test "e2e VM: array and hash literals" {
    try expectSameValue("[1, [2, 3], {a: 1, \"b\" => [4]}, {}]\n");
}

test "e2e VM: optional parameters, with defaults that use earlier parameters" {
    try expectSameValue(
        \\def h(a, b = a + 1, c = b * 2)
        \\  [a, b, c]
        \\end
        \\[h(1), h(1, 5), h(1, 5, 6)]
        \\
    );
}

test "e2e VM: a required parameter after an optional is filled first" {
    try expectSameValue(
        \\def i(a = 1, b)
        \\  [a, b]
        \\end
        \\[i(9), i(8, 9)]
        \\
    );
}

test "e2e VM: a default can declare a local the body reads" {
    try expectSameValue(
        \\def d(a = (seen = :default))
        \\  [a, seen]
        \\end
        \\d
        \\
    );
}

test "e2e VM: *rest collects the positionals left over, between pre and post requireds" {
    try expectSameValue(
        \\def b(*rest)
        \\  rest
        \\end
        \\def c(a, *r, z)
        \\  [a, r, z]
        \\end
        \\def o(a, opt = 2, *r)
        \\  [a, opt, r]
        \\end
        \\[b, b(1), b(1, 2), c(1, 2), c(1, 2, 3, 4), o(1), o(1, 3, 5, 7)]
        \\
    );
}

test "e2e VM: required and optional keyword arguments, in any order" {
    try expectSameValue(
        \\def d(k:, j: k * 10)
        \\  [k, j]
        \\end
        \\def p2(a, k: 2)
        \\  [a, k]
        \\end
        \\[d(k: 1), d(j: 9, k: 2), p2(1), p2(1, k: 5)]
        \\
    );
}

test "e2e VM: **kwrest collects the keywords no parameter names" {
    try expectSameValue(
        \\def e(**opts)
        \\  opts
        \\end
        \\def m(k: 1, **o)
        \\  [k, o]
        \\end
        \\def l(a, **o)
        \\  [a, o]
        \\end
        \\[e, e(a: 1, b: 2), m(k: 2, z: 3), m(z: 4), l(1, x: 2), l({x: 1})]
        \\
    );
}

test "e2e VM: &blk binds the block, or nil, and still allows yield" {
    try expectSameValue(
        \\def f(&blk)
        \\  blk.call(5)
        \\end
        \\def g(&blk)
        \\  blk
        \\end
        \\def y(a, &blk)
        \\  [yield(a), blk.call(a + 1), block_given?]
        \\end
        \\t = 10
        \\[f { |x| x + t }, g, y(1) { |x| x * t }]
        \\
    );
}

test "e2e VM: a &blk passed on as a block parameter's value reaches its own scope" {
    try expectSameValue(
        \\def run(&blk)
        \\  inner(blk)
        \\end
        \\def inner(callable)
        \\  callable.call(2)
        \\end
        \\base = 40
        \\run { |x| base + x }
        \\
    );
}

test "e2e VM: every parameter kind in one method" {
    try expectSameValue(
        \\def all(a, o = 2, *rest, z, k:, j: 4, **opts, &b)
        \\  [a, o, rest, z, k, j, opts, b ? b.call : nil]
        \\end
        \\[all(1, 9, k: 3), all(1, 2, 3, 4, 5, k: 6, j: 7, x: 8) { :blk }]
        \\
    );
}

test "e2e VM: anonymous *, ** and & parameters" {
    try expectSameValue(
        \\def f(a, *, **, &)
        \\  a
        \\end
        \\f(1, 2, 3, b: 4) { }
        \\
    );
}

test "e2e VM: class methods and initialize take every parameter kind" {
    try expectSameValue(
        \\class Point
        \\  def self.origin(scale = 1, *extra, label: "o")
        \\    [scale, extra, label]
        \\  end
        \\  def initialize(x, y = 0, z: 0)
        \\    @coords = [x, y, z]
        \\  end
        \\  def coords
        \\    @coords
        \\  end
        \\end
        \\module Util
        \\  def self.pair(a, b: a)
        \\    [a, b]
        \\  end
        \\end
        \\[Point.origin, Point.origin(2, 3, label: "p"), Point.new(1).coords, Point.new(1, 2, z: 3).coords, Util.pair(5)]
        \\
    );
}

test "e2e VM: def self.foo at the top level defines a top-level method" {
    try expectSameValue(
        \\def self.twice(n = 2)
        \\  n * 2
        \\end
        \\[twice, twice(5)]
        \\
    );
}

test "e2e VM: recursion through a defaulted parameter" {
    try expectSameValue(
        \\def fact(n, acc = 1)
        \\  return acc if n <= 1
        \\  fact(n - 1, acc * n)
        \\end
        \\fact(10)
        \\
    );
}

test "e2e VM: return leaves loops and begin blocks, running ensure code innermost first" {
    try expectSameValue(
        \\def f
        \\  begin
        \\    begin
        \\      return 1
        \\    ensure
        \\      puts "inner"
        \\    end
        \\  ensure
        \\    puts "outer"
        \\  end
        \\  2
        \\end
        \\def g
        \\  begin
        \\    return :early
        \\  rescue
        \\    :rescued
        \\  end
        \\end
        \\def h(n)
        \\  i = 0
        \\  while true
        \\    i += 1
        \\    return i if i == n
        \\  end
        \\end
        \\def w
        \\  begin
        \\    raise "x"
        \\  rescue
        \\    return :from_rescue
        \\  ensure
        \\    puts "cleanup"
        \\  end
        \\end
        \\def none
        \\  return
        \\end
        \\x = f
        \\begin
        \\  raise "boom"
        \\rescue => e
        \\  y = e.message
        \\end
        \\[x, g, y, h(4), w, none]
        \\
    );
}

test "e2e VM: return from a method called with a block, and from initialize" {
    try expectSameValue(
        \\def first_big(limit)
        \\  return yield(limit) if limit > 2
        \\  :small
        \\end
        \\class Box
        \\  def initialize(v)
        \\    @v = v
        \\    return
        \\  end
        \\  def v
        \\    @v
        \\  end
        \\end
        \\[first_big(3) { |n| n * 2 }, first_big(1) { |n| n }, Box.new(7).v]
        \\
    );
}

test "e2e VM: return outside a method is rejected; in a block it returns from the method" {
    const gpa = testing.allocator;
    try testing.expectError(error.UnsupportedNode, runVm(gpa, "return 1\n"));
    try testing.expectError(error.UnsupportedNode, runVm(gpa, "class Foo\n  return\nend\n"));
    // A block outside a method has no method to return from.
    try testing.expectError(error.UnsupportedNode, runVm(gpa, "[1].each { |x| return x }\n"));
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try expectSameResult(arena.allocator(),
        \\def each_one
        \\  yield 1
        \\  yield 2
        \\end
        \\def find
        \\  each_one { |x| return x * 10 if x == 2 }
        \\  :none
        \\end
        \\find
        \\
    );
}

test "e2e VM: bad arguments raise ArgumentError with Ruby's arity messages" {
    try expectBothRaise("def f(a, b = 1)\n  a\nend\nf", "ArgumentError", "wrong number of arguments (given 0, expected 1..2)");
    try expectBothRaise("def f(a, b = 1)\n  a\nend\nf(1, 2, 3)", "ArgumentError", "wrong number of arguments (given 3, expected 1..2)");
    try expectBothRaise("def f(a, *r, z)\n  a\nend\nf(1)", "ArgumentError", "wrong number of arguments (given 1, expected 2+)");
    try expectBothRaise("def f(a)\n  a\nend\nf(1, 2)", "ArgumentError", "wrong number of arguments (given 2, expected 1)");
    try expectBothRaise("def f(k:)\n  k\nend\nf", "ArgumentError", "missing keyword");
    try expectBothRaise("def f(k: 1)\n  k\nend\nf(z: 2)", "ArgumentError", "unknown keyword");
}

test "e2e VM: String * Integer repeats the string (issue #213)" {
    try expectSameValue("[\"ab\" * 3, \"x\" * 0, \"\" * 5]\n");
}

test "e2e VM: Array << value appends in place and returns the array (issue #213)" {
    try expectSameValue(
        \\a = [1]
        \\b = a << 2
        \\a << "three" << [4]
        \\[a, b]
        \\
    );
}

test "e2e VM: String << String concatenates, as on the tree-walker (issue #213)" {
    try expectSameValue(
        \\s = "a"
        \\t = s << "b"
        \\[s, t, "x" << "y" << "z"]
        \\
    );
}

test "e2e VM: binary operators agree with the tree-walker across operand types (issue #213)" {
    const cases = [_][:0]const u8{
        "1 + 2\n",            "1 + 2.5\n",            "2.5 + 1\n",        "\"a\" + \"b\"\n",
        "5 - 7\n",            "1.5 - 1\n",            "3 * 4\n",          "2 * 1.5\n",
        "7 / 2\n",            "7.0 / 2\n",            "7 % 3\n",          "-7 % 3\n",
        "2 ** 10\n",          "6 & 3\n",              "6 | 3\n",          "6 ^ 3\n",
        "1 << 3\n",           "16 >> 2\n",            "-1 >> 5\n",        "1 == 1.0\n",
        "\"a\" == \"a\"\n",   "\"a\" == :a\n",        "nil == false\n",   "[1, [2]] == [1, [2]]\n",
        "{a: 1} == {a: 1}\n", "1 != 2\n",             "\"a\" != \"b\"\n", "1 < 2.5\n",
        "2.5 > 1\n",          "\"a\" < \"b\"\n",      "\"b\" >= \"b\"\n", "3 <= 2\n",
        "[1] << 2 << 3\n",    "\"ab\" * 2 + \"c\"\n",
    };
    for (cases) |source| {
        expectSameValue(source) catch |err| {
            std.debug.print("mismatch for: {s}", .{source});
            return err;
        };
    }
    // Big-integer results aren't freed by the VM yet, so run those on an arena.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const big_cases = [_][:0]const u8{ "2 ** 62 + 2 ** 62\n", "2 ** 40 * 2 ** 30\n", "2 ** 70\n", "1 << 70\n" };
    for (big_cases) |source| {
        expectSameValueWith(arena.allocator(), source) catch |err| {
            std.debug.print("mismatch for: {s}", .{source});
            return err;
        };
    }
}

test "e2e VM: operand-type errors match the tree-walker (issue #213)" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const cases = [_][:0]const u8{ "\"ab\" * \"c\"\n", "\"a\" << 1\n", "\"a\" + 1\n", "1 + \"a\"\n", "nil * 2\n" };
    for (cases) |source| {
        try testing.expectError(error.TypeMismatch, runTreeWalker(arena.allocator(), source));
        try expectVmUncaught(gpa, source, "TypeError", "type mismatch");
        try expectBothRaise(source, "TypeError", "type mismatch");
    }
    try testing.expectError(error.ArgumentError, runTreeWalker(arena.allocator(), "\"ab\" * -1\n"));
    try expectBothRaise("\"ab\" * -1", "ArgumentError", "wrong number of arguments");
}

test "e2e VM: ranges build and answer their own methods (issue #215)" {
    try expectSameValue(
        \\r = 1..5
        \\e = 1...5
        \\n = 2
        \\[r, e, n..n + 2, 3..1, r.begin, r.first, r.end, r.exclude_end?, e.exclude_end?,
        \\ r.size, e.size, (3..1).size, r.to_a, e.to_a, (3..1).to_a, r.include?(5), e.include?(5),
        \\ e.cover?(2.5), r.member?(0), r.to_s, e.inspect]
        \\
    );
}

test "e2e VM: splats in array literals (issue #215)" {
    try expectSameValue(
        \\a = [1, 2]
        \\h = {k: 1, "s" => [2]}
        \\[[*a, 3], [0, *a, *a], [*a], [*nil], [*1..3], [*(1...4), *h, 5], [*"x", *:y, *a, 9, 8, *[]], []]
        \\
    );
}

test "e2e VM: a splat copies, so changing the result leaves the source alone (issue #215)" {
    try expectSameValue(
        \\a = [1, 2]
        \\b = [*a]
        \\b[0] = 9
        \\[a, b]
        \\
    );
}

test "e2e VM: splat in call arguments (issue #238)" {
    try expectSameValue(
        \\def add(a, b, c = 0) = a + b + c
        \\def rest(*r) = r
        \\def kw(a, b: 1, c: 2) = [a, b, c]
        \\args = [1, 2]
        \\o = {b: 5}
        \\[add(*args), add(*args, 10), add(10, *[1], 2), rest(*[], 1, *[2, 3]), rest(*nil), kw(0, **o), kw(0, c: 9, **o), [1].push(*[2, 3])]
        \\
    );
}

test "e2e VM: splat in call arguments with a block (issue #238)" {
    try expectSameValue(
        \\def go(*x, &b) = b.call(x)
        \\go(*[1, 2], 3) { |v| v.sum }
        \\
    );
}

test "e2e VM: indexing and assigning arrays, hashes and strings (issue #215)" {
    try expectSameValue(
        \\a = [10, 20, 30]
        \\reads = [a[0], a[2], a[-1], a[-3], a[3], a[-4]]
        \\x = (a[1] = 99)
        \\a[-1] = 7
        \\a[5] = :far
        \\h = {a: 1, "b" => 2, 3 => 4}
        \\hreads = [h[:a], h["b"], h[3], h[:missing], h[nil]]
        \\h[:a] = 5
        \\h[:new] = [1]
        \\h[:new][0] = 2
        \\h[1.5] = true
        \\s = "hello"
        \\sreads = [s[0], s[-1], s[1, 3], s[9], s[5, 2], s[9, 1]]
        \\sw = (s[0] = "J")
        \\m = [[1, 2], [3, 4]]
        \\m[1][0] = m[0][1] + 10
        \\[reads, x, a, hreads, h, sreads, sw, s, m]
        \\
    );
}

test "e2e VM: collections built and modified across methods, blocks and objects (issue #215)" {
    try expectSameValue(
        \\class Grid
        \\  def initialize
        \\    @cells = {}
        \\  end
        \\  def [](key)
        \\    @cells[key]
        \\  end
        \\  def []=(key, val)
        \\    @cells[key] = val
        \\  end
        \\  def cells
        \\    @cells
        \\  end
        \\end
        \\def tally(words)
        \\  counts = {}
        \\  i = 0
        \\  while words[i]
        \\    w = words[i]
        \\    if counts[w]
        \\      counts[w] = counts[w] + 1
        \\    else
        \\      counts[w] = 1
        \\    end
        \\    i += 1
        \\  end
        \\  counts
        \\end
        \\def twice
        \\  yield 0
        \\  yield 1
        \\end
        \\g = Grid.new
        \\g[:a] = 1
        \\g[:b] = [g[:a], 2]
        \\acc = [nil, nil]
        \\twice { |i| acc[i] = (i * 10..i * 10 + 2).to_a }
        \\$table = {}
        \\$table[:list] = [*acc[1], *g[:b]]
        \\[g.cells, g[:missing], tally(["a", "b", "a", :c, "a"]), acc, $table]
        \\
    );
}

test "e2e VM: puts and print render arrays, hashes and ranges (issue #215)" {
    try expectSameValue(
        \\puts [1, "a", :b, nil, true, [2.5, []], {a: 1, "b" => nil, 2 => [:x]}]
        \\puts({})
        \\puts 1..3
        \\print 1...3, [1..2], "\n"
        \\puts []
        \\
    );
}

test "e2e VM: collection errors match the tree-walker (issue #215)" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const type_cases = [_][:0]const u8{
        "[1][\"a\"]\n", "{[1] => 2}\n", "h = {}\nh[[1]] = 2\n", "\"ab\"[0] = 1\n",
        "1..\"a\"\n",   "\"a\"..2\n",   "[1][nil] = 2\n",
    };
    for (type_cases) |source| {
        testing.expectError(error.TypeMismatch, runTreeWalker(arena.allocator(), source)) catch |err| {
            std.debug.print("tree-walker mismatch for: {s}", .{source});
            return err;
        };
        try expectVmUncaught(gpa, source, "TypeError", "type mismatch");
        try expectBothRaise(source, "TypeError", "type mismatch");
    }
    const index_cases = [_][:0]const u8{ "a = [1]\na[-5] = 2\n", "\"ab\"[5] = \"x\"\n" };
    for (index_cases) |source| {
        try testing.expectError(error.IndexError, runTreeWalker(arena.allocator(), source));
        try expectBothRaise(source, "IndexError", "index out of bounds");
    }
    try testing.expectError(error.ArgumentError, runTreeWalker(arena.allocator(), "[1][0, 1]\n"));
    try expectBothRaise("[1][0, 1]", "ArgumentError", "wrong number of arguments");
}

test "e2e VM: an array or hash that contains itself prints as [...] / {...} (issue #215)" {
    const result = try runVm(testing.allocator,
        \\a = [1]
        \\a << a
        \\h = {k: a}
        \\h[:me] = h
        \\puts a
        \\puts h
        \\
    );
    defer testing.allocator.free(result.output);
    try testing.expectEqualStrings("[1, [...]]\n{:k=>[1, [...]], :me=>{...}}\n", result.output);
}

//------------------------------------------------------------------------------
// Built-in methods shared with the tree-walker (issue #216)
//------------------------------------------------------------------------------

test "e2e VM: Integer, Float and Symbol built-ins match the tree-walker (issue #216)" {
    try expectSameValueWith(std.heap.page_allocator,
        \\[255.to_s, 255.to_s(16), -255.to_s(2), 65.chr, 7.to_f, -7.abs, 4.even?, 3.odd?,
        \\ 0.zero?, 0.nonzero?, 5.nonzero?, 5.positive?, -5.negative?, 9.succ, 9.pred,
        \\ 1234.round(-2), 15.ceil(-1), 19.floor(-1), 10.gcd(4), 6.lcm(4), -7.divmod(2),
        \\ 7.fdiv(2), -7.modulo(3), -7.remainder(3), -7.div(2), 5 <=> 3, 5.between?(1, 10),
        \\ 15.clamp(1, 10), 3.7.round, 3.14159.round(2), -3.7.ceil, 2.5.floor, 7.9.to_i,
        \\ 1e20.to_i, 2.0.to_s, 0.75.to_r, 7.0.divmod(2), 7.5.modulo(2), 1.0.quo(4), 2.5.abs,
        \\ 1.5.infinite?, 0.0.zero?, :abc.to_s, :abc.length, :a <=> :b, :a.inspect, :a.to_sym,
        \\ 3.times, 2**70, (2**70).to_s, (2**70).even?, (2**70).to_f]
        \\
    );
}

test "e2e VM: built-ins that run blocks (issue #216)" {
    try expectSameValue(
        \\out = []
        \\3.times { |i| out << i }
        \\1.upto(3) { |i| out << i * 10 }
        \\3.downto(1) { |i| out << -i }
        \\1.step(10, 4) { |i| out << i }
        \\10.step(1, -5) { |i| out << i }
        \\sum = 0
        \\r = 4.times { |i| sum += i }
        \\[out, sum, r]
        \\
    );
}

test "e2e VM: built-in blocks nest, and call methods and yield (issue #216)" {
    try expectSameValue(
        \\def twice
        \\  2.times { |i| yield i }
        \\end
        \\def grid(n)
        \\  cells = []
        \\  n.times { |i| n.times { |j| cells << [i, j] } }
        \\  cells
        \\end
        \\seen = []
        \\twice { |i| seen << i.to_s }
        \\[grid(2), seen]
        \\
    );
}

test "e2e VM: an exception raised in a built-in's block reaches an outer rescue (issue #216)" {
    try expectSameValue(
        \\log = []
        \\def deep
        \\  3.times do |i|
        \\    2.times do |j|
        \\      raise ArgumentError, i.to_s if i * 10 + j == 11
        \\    end
        \\  end
        \\end
        \\r = begin
        \\  5.times { |i| log << i; raise "stop" if i == 2 }
        \\rescue => e
        \\  e.message
        \\end
        \\inner = 0
        \\3.times do |i|
        \\  begin
        \\    raise "x" if i.odd?
        \\    inner += 1
        \\  rescue
        \\    inner += 10
        \\  end
        \\end
        \\attempts = 0
        \\outcome = begin
        \\  attempts += 1
        \\  2.times { raise "again" if attempts < 3 }
        \\  :done
        \\rescue
        \\  retry
        \\end
        \\d = begin
        \\  deep
        \\rescue ArgumentError => e
        \\  e.message
        \\end
        \\[log, r, inner, attempts, outcome, d]
        \\
    );
}

test "e2e VM: an exception from a built-in's block can go uncaught (issue #216)" {
    try expectBothUncaught(
        \\puts 1
        \\3.times { |i| raise "boom" if i == 1 }
        \\puts 2
        \\
    , "1\n");
}

test "e2e VM: objects made in a built-in's block survive collection (issue #216)" {
    try expectSameValue(
        \\class Box
        \\  def initialize(v)
        \\    @v = v
        \\  end
        \\  def v
        \\    @v
        \\  end
        \\end
        \\boxes = []
        \\2000.times { |i| boxes << Box.new(i) }
        \\total = 0
        \\boxes.each { |b| total += b.v } if false
        \\i = 0
        \\while i < 2000
        \\  total += boxes[i].v
        \\  i += 1
        \\end
        \\total
        \\
    );
}

test "e2e VM: p, pp and puts print every core value as the tree-walker does (issue #216)" {
    try expectSameValueWith(std.heap.page_allocator,
        \\p 1, "a", :b, nil, true, 2.5, [1, [nil]], {a: "x"}, 1..3
        \\x = p
        \\y = p 7
        \\z = pp 1, 2
        \\puts 2**70, 1.5, nil, :sym
        \\print 3, nil, "\n"
        \\p 2**70
        \\[x, y, z]
        \\
    );
}

test "e2e VM: nil, true and false built-ins (issue #216)" {
    try expectSameValue(
        \\[nil.to_s, nil.inspect, nil.to_a, nil.to_i, nil.to_f, true.to_s, false.inspect,
        \\ true.&(nil), false.|(1), true.^(true), nil.to_h]
        \\
    );
}

test "e2e VM: a collection during a built-in's block keeps what the block made (issue #216)" {
    const gpa = testing.allocator;
    const source: [:0]const u8 =
        \\class Box
        \\  def initialize(v)
        \\    @v = v
        \\  end
        \\  def v
        \\    @v
        \\  end
        \\end
        \\kept = []
        \\50.times { |i| kept << Box.new(i); Box.new(-1) }
        \\total = 0
        \\i = 0
        \\while i < 50
        \\  total += kept[i].v
        \\  i += 1
        \\end
        \\total
        \\
    ;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(gpa, &fola_ast, source);
    defer trans.deinit();
    const fola_node = translator.translate(&trans, prism.parse(prism_arena, source));
    try testing.expect(!trans.hasErrors());
    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(fola_node);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var machine = try VM.init(gpa, &c.chunk, &out.writer);
    defer machine.deinit();
    // Collect on every allocation.
    gc_heap.unblockCollectionForTesting();
    machine.heap.stress_interval = 1;
    const result = try machine.run();
    try testing.expectEqual(@as(i64, 1225), result.integer);
    try testing.expect(machine.heap.stats.collections >= 2);
    try testing.expect(machine.heap.stats.bytes_freed > 0);
}

//------------------------------------------------------------------------------
// Constants, namespaces and class variables (issue #217)
//------------------------------------------------------------------------------

test "e2e VM: constants nest in classes and modules, found lexically (issue #217)" {
    try expectSameValue(
        \\MAX = 10
        \\module Outer
        \\  LIMIT = MAX + 1
        \\  class Inner
        \\    SCALE = 3
        \\    def scaled(x)
        \\      x * SCALE + LIMIT
        \\    end
        \\    def self.limit
        \\      LIMIT
        \\    end
        \\    def summed
        \\      total = 0
        \\      3.times { |i| total += i * SCALE + MAX }
        \\      total
        \\    end
        \\  end
        \\  def self.inner
        \\    Inner
        \\  end
        \\end
        \\y = (MIN = 1)
        \\[MAX, MIN, y, Outer::LIMIT, Outer::Inner::SCALE, Outer::Inner.new.scaled(2),
        \\ Outer::Inner.limit, Outer::Inner.new.summed, Outer.inner == Outer::Inner, ::MAX]
        \\
    );
}

test "e2e VM: constants are inherited from superclasses and included modules (issue #217)" {
    try expectSameValue(
        \\class Base
        \\  GREETING = "hi"
        \\  def greet
        \\    GREETING
        \\  end
        \\end
        \\class Child < Base
        \\  def child_greet
        \\    GREETING + "!"
        \\  end
        \\end
        \\module Named
        \\  TAG = :named
        \\end
        \\class Tagged
        \\  include Named
        \\  def tag
        \\    TAG
        \\  end
        \\end
        \\class Shadow < Base
        \\  GREETING = "hello"
        \\end
        \\[Child.new.greet, Child.new.child_greet, Child::GREETING, Tagged.new.tag, Tagged::TAG,
        \\ Shadow::GREETING, Shadow.new.greet]
        \\
    );
}

test "e2e VM: a reopened class keeps its constants, and a nested class is its own (issue #217)" {
    try expectSameValue(
        \\class Foo
        \\  A = 1
        \\end
        \\module M
        \\  class Foo
        \\    A = 2
        \\  end
        \\end
        \\class Foo
        \\  B = A + 10
        \\end
        \\[Foo::A, Foo::B, M::Foo::A, M::Foo == Foo]
        \\
    );
}

test "e2e VM: constants of a class body outlive it: nested classes, A::B, reopening (issue #231)" {
    try expectSameValue(
        \\class A
        \\  LIMIT = 3
        \\  class B
        \\    def hi
        \\      1
        \\    end
        \\  end
        \\  def make
        \\    B.new
        \\  end
        \\  def limit
        \\    LIMIT
        \\  end
        \\end
        \\class A
        \\  class B
        \\    def two
        \\      2
        \\    end
        \\  end
        \\end
        \\b = A.new.make
        \\[b.hi, b.two, A::B.new.hi, A::B.new.two, A::LIMIT, A.new.limit, b.class == A::B]
        \\
    );
}

test "e2e VM: core classes and modules are constants (issue #217)" {
    try expectSameValue(
        \\x = Integer
        \\r = begin
        \\  raise ArgumentError, "bad"
        \\rescue StandardError => e
        \\  e.message
        \\end
        \\[x == Integer, ::Integer == Integer, Math == Math, String == Integer, r,
        \\ Math::PI, Math::E, Float::INFINITY, StandardError == ::StandardError]
        \\
    );
}

test "e2e VM: undefined and misplaced constants are errors on both engines (issue #217)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cases = [_][:0]const u8{
        "Missing\n",
        "module M\n  class C\n  end\nend\nC\n",
        "module M\nend\nM::Missing\n",
        "MAX = 1\nmodule M\nend\nM::MAX\n",
        "class A\n  def f\n    HIDDEN\n  end\nend\nclass B\n  HIDDEN = 1\nend\nA.new.f\n",
    };
    for (cases) |source| {
        testing.expectError(error.RaisedException, runTreeWalker(arena.allocator(), source)) catch |err| {
            std.debug.print("tree-walker mismatch for: {s}", .{source});
            return err;
        };
        testing.expectError(error.UncaughtException, runVm(testing.allocator, source)) catch |err| {
            std.debug.print("VM mismatch for: {s}", .{source});
            return err;
        };
    }
    try expectBothRaise("Missing", "NameError", "uninitialized constant Missing");
    try expectBothRaise("module M\nend\nM::Missing", "NameError", "uninitialized constant M::Missing");
    try expectVmUncaught(testing.allocator, "x = 5\nx::Y\n", "TypeError", "type mismatch");
}

test "e2e VM: class variables are shared by a class, its instances and subclasses (issue #217)" {
    try expectSameValue(
        \\class Counter
        \\  @@count = 0
        \\  def self.count
        \\    @@count
        \\  end
        \\  def initialize
        \\    @@count += 1
        \\  end
        \\end
        \\class SubCounter < Counter
        \\  def bump
        \\    2.times { @@count += 10 }
        \\    @@count
        \\  end
        \\end
        \\module Config
        \\  @@level = :info
        \\  def self.level
        \\    @@level
        \\  end
        \\end
        \\Counter.new
        \\Counter.new
        \\bumped = SubCounter.new.bump
        \\[Counter.count, bumped, SubCounter.count, Config.level]
        \\
    );
}

test "e2e VM: class variable errors raise NameError and RuntimeError (issue #217)" {
    try expectBothPrint(
        \\class A
        \\  def self.read
        \\    @@x
        \\  end
        \\end
        \\class B < A
        \\  @@x = 1
        \\  def self.read_b
        \\    @@x
        \\  end
        \\end
        \\p B.read_b
        \\begin
        \\  A.read
        \\rescue NameError => e
        \\  puts e.message
        \\end
        \\begin
        \\  @@top
        \\rescue RuntimeError => e
        \\  puts e.message
        \\end
        \\
    , "1\nuninitialized class variable @@x in A\nclass variable access from toplevel\n");
}

test "e2e VM: objects held only by constants and class variables survive collection (issue #217)" {
    try expectSameValue(
        \\class Box
        \\  def initialize(v)
        \\    @v = v
        \\  end
        \\  def v
        \\    @v
        \\  end
        \\end
        \\class Registry
        \\  FIRST = Box.new(1)
        \\  @@second = Box.new(2)
        \\  def self.second
        \\    @@second
        \\  end
        \\end
        \\TOP = Box.new(3)
        \\3000.times { |i| Box.new(i) }
        \\[Registry::FIRST.v, Registry.second.v, TOP.v]
        \\
    );
}

test "e2e VM: && || and or skip the right side when the left decides (issue #218)" {
    try expectSameValue(
        \\def t(v)
        \\  $log << v
        \\  v
        \\end
        \\$log = []
        \\r = [t(nil) && t(1), t(false) || t(2), t(3) && t(4), t(nil) || t(false), (t(nil) or t(:x)), (t(1) and t(nil))]
        \\[r, $log]
    );
}

test "e2e VM: ||=, &&= and op= on locals, ivars, globals, index and attribute targets (issue #218)" {
    try expectSameValue(
        \\class Counter
        \\  def n
        \\    @n
        \\  end
        \\  def n=(v)
        \\    @n = v
        \\  end
        \\  def initialize
        \\    @n = 0
        \\  end
        \\  def bump
        \\    @hits ||= 0
        \\    @hits += 1
        \\    @cache ||= {}
        \\    @cache[:k] ||= @hits
        \\    @flag &&= :never
        \\    [@hits, @cache, @flag]
        \\  end
        \\end
        \\def recv
        \\  $calls += 1
        \\  $arr
        \\end
        \\$calls = 0
        \\$arr = [1, 2]
        \\a = (recv[0] += 10)
        \\b = (recv[1] ||= 99)
        \\recv[2] ||= 5
        \\recv[0] &&= recv[0] * 2
        \\c = Counter.new
        \\c.n += 3
        \\c.n ||= 100
        \\c.n &&= c.n * 2
        \\c.bump
        \\x = nil
        \\x ||= 1
        \\x &&= x + 1
        \\y ||= :set
        \\z = 5
        \\z ||= 6
        \\h = {a: [1]}
        \\h[:a][0] += 1
        \\h[:b] ||= []
        \\h[:b] <<= 3
        \\$g ||= 4
        \\$g += 1
        \\[$arr, $calls, a, b, c.n, c.bump, x, y, z, h, $g]
    );
}

test "e2e VM: break, next and redo in while and until loops (issue #218)" {
    try expectSameValue(
        \\i = 0
        \\r1 = while true
        \\  i += 1
        \\  next if i == 2
        \\  break i * 10 if i > 3
        \\end
        \\n = 0
        \\r2 = until n >= 3 do n += 1 end
        \\tries = 0
        \\j = 0
        \\while j < 3
        \\  j += 1
        \\  tries += 1
        \\  redo if tries == 2
        \\end
        \\k = 0
        \\begin k += 1 end while false
        \\m = 0
        \\begin m += 1 end until true
        \\outer = []
        \\a = 0
        \\while a < 3
        \\  a += 1
        \\  b = 0
        \\  while true
        \\    b += 1
        \\    break if b >= a
        \\    next
        \\  end
        \\  outer << [a, b]
        \\end
        \\r3 = while false do end
        \\[i, r1, n, r2, j, tries, k, m, outer, r3]
    );
}

test "e2e VM: break and next from the middle of an expression, and through ensure (issue #218)" {
    try expectSameValue(
        \\def pair(a, b)
        \\  [a, b]
        \\end
        \\i = 0
        \\r = while true
        \\  i += 1
        \\  x = pair(i, i > 2 ? (break [:out, i]) : 0)
        \\end
        \\log = []
        \\k = 0
        \\r2 = while true
        \\  begin
        \\    k += 1
        \\    next if k == 1
        \\    break k if k == 3
        \\  ensure
        \\    log << k
        \\  end
        \\end
        \\caught = while true
        \\  begin
        \\    break :left
        \\  rescue
        \\    :never
        \\  end
        \\end
        \\after = begin
        \\  raise "boom"
        \\rescue => e
        \\  e.message
        \\end
        \\[r, x, r2, log, caught, after]
    );
}

test "e2e VM: next in a block (issue #218)" {
    try expectSameValue(
        \\def each_of(list)
        \\  i = 0
        \\  out = []
        \\  while i < list.size
        \\    out << yield(list[i])
        \\    i += 1
        \\  end
        \\  out
        \\end
        \\squares = each_of([1, 2, 3, 4]) do |e|
        \\  next 0 if e % 2 == 0
        \\  e * e
        \\end
        \\log = []
        \\each_of([1, 2]) do |e|
        \\  begin
        \\    next
        \\  ensure
        \\    log << e
        \\  end
        \\end
        \\inner = each_of([1, 2]) do |e|
        \\  t = 0
        \\  while true
        \\    t += 1
        \\    break if t == e
        \\  end
        \\  t
        \\end
        \\nested = each_of([1, 2]) { |x| each_of([x, 9]) { |y| next -y if y == 9; y } }
        \\[squares, log, inner, nested]
    );
}

test "e2e VM: redo in a block is rejected by the compiler (issue #218)" {
    const gpa = testing.allocator;
    try testing.expectError(error.UnsupportedNode, runVm(gpa, "[1, 2].each { |e| redo }\n"));
    // The tree-walker ends the call the block was passed to.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const walked = try runTreeWalker(arena.allocator(),
        \\def twice
        \\  i = 0
        \\  while i < 2
        \\    yield i
        \\    i += 1
        \\  end
        \\  :finished
        \\end
        \\[[1, 2, 3].each { |e| break e * 100 if e == 2 }, twice { |i| break :early if i == 1 }, twice { |i| i }]
    );
    const parts = walked.value.array.items;
    try testing.expectEqual(@as(i64, 200), parts[0].integer);
    try testing.expectEqualStrings("early", parts[1].symbol);
    try testing.expectEqualStrings("finished", parts[2].symbol);
}

test "e2e VM: return from inside loops, case and begin (issue #218)" {
    try expectSameValue(
        \\def find(list, want)
        \\  i = 0
        \\  while i < list.size
        \\    return i if list[i] == want
        \\    i += 1
        \\  end
        \\  nil
        \\end
        \\def kind(x)
        \\  case x
        \\  when Integer
        \\    return :int if x > 0
        \\    :non_positive
        \\  else
        \\    return
        \\  end
        \\end
        \\def scan(list)
        \\  for e in list
        \\    begin
        \\      return [e, $done] if e > 1
        \\    ensure
        \\      $done = e
        \\    end
        \\  end
        \\end
        \\def multi
        \\  return 1, [2]
        \\end
        \\[find([5, 6, 7], 6), find([1], 9), kind(3), kind(-1), kind("s"), scan([1, 2, 3]), $done, multi]
    );
}

test "e2e VM: case/when with ===, several conditions, no subject and else (issue #218)" {
    try expectSameValue(
        \\module Shape
        \\end
        \\class Sq
        \\  include Shape
        \\end
        \\class Even
        \\  def self.===(x)
        \\    Integer === x && x % 2 == 0
        \\  end
        \\end
        \\class Exact
        \\  def initialize(v)
        \\    @v = v
        \\  end
        \\  def ===(x)
        \\    x == @v
        \\  end
        \\end
        \\def classify(x)
        \\  case x
        \\  when 1, 2 then :small
        \\  when Even then :even
        \\  when 10..20 then :teen
        \\  when Exact.new(:magic) then :magic
        \\  when String, Symbol then :text
        \\  when Shape then :shape
        \\  when nil then :none
        \\  when Float then :float
        \\  else :other
        \\  end
        \\end
        \\def sign(n)
        \\  case
        \\  when n < 0 then -1
        \\  when n == 0 then 0
        \\  else 1
        \\  end
        \\end
        \\r = []
        \\for x in [1, 2, 4, 13, :magic, "s", :t, Sq.new, nil, 2.5, 7, [1]] do r << classify(x) end
        \\[r, sign(-3), sign(0), sign(9), (case 5 when 1 then :one end), Integer === 3, String === 3, 3 === 3, (1..2) === 5, Object === nil]
    );
}

test "e2e VM: for loops over arrays, ranges and hashes (issue #218)" {
    try expectSameValue(
        \\s = 0
        \\r1 = for v in [1, 2, 3] do s += v end
        \\pairs = []
        \\for k, val in {x: 1, y: 2}
        \\  pairs << [k, val]
        \\end
        \\r2 = for q in 1..5 do break q * 10 if q == 3 end
        \\odds = []
        \\for o in 1...8
        \\  next if o % 2 == 0
        \\  odds << o
        \\end
        \\grid = []
        \\for a in [1, 2]
        \\  for b in [3, 4]
        \\    grid << a * b
        \\  end
        \\end
        \\tries = 0
        \\for t in [1, 2]
        \\  tries += 1
        \\  redo if tries == 1
        \\end
        \\[s, v, r1, pairs, k, r2, q, odds, grid, tries]
    );
}

test "e2e VM: multiple assignment and destructuring (issue #218)" {
    try expectSameValue(
        \\class Pt
        \\  def x
        \\    @x
        \\  end
        \\  def x=(v)
        \\    @x = v
        \\  end
        \\  def y
        \\    @y
        \\  end
        \\  def y=(v)
        \\    @y = v
        \\  end
        \\end
        \\a, b = 1, 2
        \\a, b = b, a
        \\h, *t = [1, 2, 3]
        \\*init, last = [1, 2, 3]
        \\f, (g1, g2), *m, l = 1, [2, 3], 4, 5, 6
        \\c, d = 9
        \\e1, e2, e3 = [1, 2]
        \\p1, *p2, p3, p4 = [1, 2]
        \\only, = [7, 8]
        \\skip, * = [5, 6]
        \\arr = [0, 0, 0]
        \\arr[0], arr[2] = :p, :q
        \\pt = Pt.new
        \\pt.x, pt.y = 3, 4
        \\$ga, $gb = :g, :h
        \\v = (w1, w2 = 10, 20)
        \\[a, b, h, t, init, last, f, g1, g2, m, l, c, d, e1, e2, e3, p1, p2, p3, p4, only, skip, arr, pt.x, pt.y, $ga, $gb, v, w1, w2]
    );
}

test "e2e VM: multiple assignment into ivars and class variables (issue #218)" {
    try expectSameValue(
        \\class Box
        \\  @@count = 0
        \\  def fill(list)
        \\    @first, *@rest = list
        \\    @@count, @last = list.size, list[-1]
        \\    [@first, @rest, @last, @@count]
        \\  end
        \\end
        \\Box.new.fill([1, 2, 3])
    );
}

test "e2e VM: ~, ternaries, until and statement modifiers (issue #218)" {
    try expectSameValue(
        \\x = 0
        \\x += 1 until x == 5
        \\y = x > 3 ? :big : :small
        \\z = 2 unless false
        \\out = []
        \\out << x while out.size < 2
        \\[~5, ~-1, ~0, x, y, z, out]
    );
}

test "e2e VM: case/in value patterns, alternatives, pins and captures (issue #219)" {
    try expectSameValue(
        \\module Shape
        \\end
        \\class Sq
        \\  include Shape
        \\end
        \\def kind(x)
        \\  case x
        \\  in 0 then :zero
        \\  in 1 | 2 | 3 then :small
        \\  in 10..20 then :teen
        \\  in Integer => n if n < 0 then [:negative, n]
        \\  in Integer then :int
        \\  in "a" | :a then :letter
        \\  in String => s then [:string, s]
        \\  in nil then :none
        \\  in true | false then :bool
        \\  in Shape then :shape
        \\  in Float then :float
        \\  else :other
        \\  end
        \\end
        \\LIMIT = 5
        \\def pinned(x, expected)
        \\  case x
        \\  in ^expected then :same
        \\  in ^(expected + 1) then :next
        \\  in LIMIT then :limit
        \\  else :different
        \\  end
        \\end
        \\class Box
        \\  def initialize(v)
        \\    @v = v
        \\  end
        \\  def same?(x)
        \\    case x
        \\    in ^@v then true
        \\    else false
        \\    end
        \\  end
        \\end
        \\r = []
        \\for x in [0, 2, 15, -4, 99, "a", :a, "zz", nil, false, Sq.new, 2.5, [1]] do r << kind(x) end
        \\[r, pinned(3, 3), pinned(4, 3), pinned(5, 1), pinned(9, 1), Box.new(7).same?(7), Box.new(7).same?(8)]
    );
}

test "e2e VM: case/in array, find and hash patterns, nested, with rests (issue #219)" {
    try expectSameValue(
        \\def shape(x)
        \\  case x
        \\  in [] then [:empty]
        \\  in [a] then [:one, a]
        \\  in [Integer => a, Integer => b] then [:pair, a + b]
        \\  in [first, *rest, last] if rest.size > 2 then [:long, first, rest, last]
        \\  in [_, _, *] then [:many]
        \\  in {name: String => name, tags: [*, :admin, *]} then [:admin, name]
        \\  in {name:, age: 18..150 => age} then [:adult, name, age]
        \\  in {name:, **rest} if rest.size > 1 then [:extra, name, rest]
        \\  in {point: {x: 0, y:}} then [:on_axis, y]
        \\  in {} then [:empty_hash]
        \\  in {only:, **nil} then [:only, only]
        \\  else [:other]
        \\  end
        \\end
        \\def find(list)
        \\  case list
        \\  in [*pre, 3, x, *post] then [pre, x, post]
        \\  in [*, String => s, *] then [:string, s]
        \\  else :none
        \\  end
        \\end
        \\[
        \\  shape([]), shape([7]), shape([1, 2]), shape([1, :b]), shape([1, 2, 3, 4, 5]), shape([1, 2, 3]),
        \\  shape({name: "ann", tags: [:x, :admin]}), shape({name: "bo", age: 20}), shape({name: "cy", age: 3, a: 1}),
        \\  shape({name: "di", a: 1}), shape({point: {x: 0, y: 4}}), shape({}), shape({only: 1}), shape({only: 1, b: 2}),
        \\  shape(5),
        \\  find([1, 2, 3, 4, 5]), find([3, 9]), find([1, 3]), find([1, "s", "t"]), find([]), find(:nope),
        \\]
    );
}

test "e2e VM: case/in guards with if and unless, and bindings outside the case (issue #219)" {
    try expectSameValue(
        \\def check(pair)
        \\  case pair
        \\  in [a, b] unless a == b then [:differ, a, b]
        \\  in [a, a2] if a.even? then [:same_even, a]
        \\  in [a, _] then [:same, a]
        \\  end
        \\end
        \\case [1, [2, 3]]
        \\in [x, [y, z]]
        \\end
        \\w = 0
        \\for i in [1, 2, 3] do
        \\  case [i, i * 10]
        \\  in [1, v] then w += v
        \\  in [n, v] if n > 2 then w += v * 100
        \\  else w += 1
        \\  end
        \\end
        \\[check([1, 2]), check([4, 4]), check([3, 3]), x, y, z, w]
    );
}

test "e2e VM: deconstruct and deconstruct_keys on user classes (issue #219)" {
    try expectSameValue(
        \\class Point
        \\  def seen
        \\    @seen
        \\  end
        \\  def initialize(x, y)
        \\    @x = x
        \\    @y = y
        \\  end
        \\  def deconstruct
        \\    [@x, @y]
        \\  end
        \\  def deconstruct_keys(keys)
        \\    @seen = keys
        \\    {x: @x, y: @y}
        \\  end
        \\end
        \\class Other
        \\end
        \\def where(p)
        \\  case p
        \\  in Point(x: 0, y: 0) then :origin
        \\  in Point[0, y] then [:y_axis, y]
        \\  in Point(x:, y: 0) then [:x_axis, x]
        \\  in [x, y] then [:array, x, y]
        \\  in Point then :point
        \\  else :unknown
        \\  end
        \\end
        \\a = Point.new(0, 0)
        \\b = Point.new(3, 4)
        \\keys = case b
        \\  in {x:, **rest} then [x, rest, b.seen]
        \\  end
        \\[where(a), where(Point.new(0, 5)), where(Point.new(6, 0)), where(b), where(Other.new), where([1, 2]), a.seen, keys]
    );
}

test "e2e VM: one-line pattern matches with in and => (issue #219)" {
    try expectSameValue(
        \\config = {db: {user: "admin", port: 5432}}
        \\config => {db: {user:, port:}}
        \\ok = (5 in Integer)
        \\no = ([1, 2] in [_])
        \\if {status: 200} in {status: 200..299}
        \\  good = true
        \\end
        \\[user, port, ok, no, good, (nil => nil)]
    );
}

test "e2e VM: no matching pattern raises NoMatchingPatternError, which rescue catches (issue #219)" {
    try expectSameValue(
        \\def try_match(x)
        \\  case x
        \\  in Integer then :int
        \\  end
        \\rescue NoMatchingPatternError => e
        \\  [:rescued, e.message]
        \\end
        \\def required(x)
        \\  x => [a]
        \\  a
        \\rescue StandardError => e
        \\  :standard
        \\end
        \\[try_match(1), try_match("s"), required([9]), required([1, 2])]
    );
    try expectBothUncaught("case 2\nin 1\n  true\nend\n", "");
    try expectBothUncaught("{a: 1} => {b:}\n", "");
}

test "e2e VM: deconstruct returning the wrong type raises TypeError (issue #219)" {
    try expectSameValue(
        \\class Bad
        \\  def deconstruct
        \\    5
        \\  end
        \\  def deconstruct_keys(keys)
        \\    [1]
        \\  end
        \\end
        \\r = []
        \\begin
        \\  case Bad.new
        \\  in [x] then r << x
        \\  end
        \\rescue TypeError => e
        \\  r << e.message
        \\end
        \\begin
        \\  Bad.new in {a:}
        \\rescue TypeError => e
        \\  r << e.message
        \\end
        \\r
    );
}

test "e2e VM: super with explicit, empty and implicit arguments (issue #220)" {
    try expectSameValue(
        \\class Animal
        \\  def initialize(name, sound)
        \\    @name = name
        \\    @sound = sound
        \\  end
        \\  def speak(times)
        \\    @name + " says " + @sound * times
        \\  end
        \\  def describe
        \\    "animal"
        \\  end
        \\  def name
        \\    @name
        \\  end
        \\end
        \\class Dog < Animal
        \\  def initialize(name)
        \\    super(name, "woof")
        \\  end
        \\  def speak(times)
        \\    said = super
        \\    said + "!"
        \\  end
        \\  def describe
        \\    "dog, " + super()
        \\  end
        \\end
        \\class Puppy < Dog
        \\  def speak(times)
        \\    super(times + 1) + "?"
        \\  end
        \\end
        \\d = Dog.new("Rex")
        \\pup = Puppy.new("Bit")
        \\[d.speak(2), d.describe, pup.speak(1), pup.describe, pup.name]
    );
}

test "e2e VM: super continues through included modules and the superclass chain (issue #220)" {
    try expectSameValue(
        \\class Base
        \\  def greet
        \\    "Base"
        \\  end
        \\end
        \\module Loud
        \\  def greet
        \\    parts = super
        \\    parts + " Loud"
        \\  end
        \\end
        \\module Polite
        \\  def greet
        \\    parts = super
        \\    parts + " Polite"
        \\  end
        \\end
        \\class Child < Base
        \\  include Loud
        \\  include Polite
        \\  def greet
        \\    parts = super
        \\    parts + " Child"
        \\  end
        \\end
        \\class Grandchild < Child
        \\end
        \\[Child.new.greet, Grandchild.new.greet]
    );
}

test "e2e VM: super in class methods (issue #220)" {
    try expectSameValue(
        \\class Shape
        \\  def self.create(n)
        \\    "shape " + n.to_s
        \\  end
        \\  def self.kind
        \\    "shape"
        \\  end
        \\end
        \\class Square < Shape
        \\  def self.create(n)
        \\    made = super
        \\    made + " (square)"
        \\  end
        \\  def self.kind
        \\    "square < " + super()
        \\  end
        \\end
        \\class Tile < Square
        \\  def self.create(n)
        \\    super(n * 2)
        \\  end
        \\end
        \\[Square.create(1), Square.kind, Tile.create(2), Tile.kind]
    );
}

test "e2e VM: super passes on the method's block, or its own (issue #220)" {
    try expectSameValue(
        \\class Base
        \\  def each_twice(x)
        \\    [yield(x), yield(x + 1)]
        \\  end
        \\  def given?
        \\    block_given?
        \\  end
        \\end
        \\class Child < Base
        \\  def each_twice(x)
        \\    super
        \\  end
        \\  def given?
        \\    super
        \\  end
        \\end
        \\class Other < Base
        \\  def each_twice(x)
        \\    super(x) { |v| v * 100 }
        \\  end
        \\end
        \\c = Child.new
        \\[c.each_twice(1) { |v| v * 10 }, c.given?, c.given? { 1 }, Other.new.each_twice(1) { |v| v }]
    );
}

test "e2e VM: implicit super forwards rest and keyword parameters; super works inside a block (issue #220)" {
    try expectSameValue(
        \\class Base
        \\  def collect(a, *rest, k: 0, **opts)
        \\    [a, rest, k, opts]
        \\  end
        \\  def add(x)
        \\    x + 1
        \\  end
        \\  def twice
        \\    [yield(1), yield(2)]
        \\  end
        \\end
        \\class Child < Base
        \\  def collect(a, *rest, k: 0, **opts)
        \\    super
        \\  end
        \\  def add(x)
        \\    twice { |i| super(x * i) }
        \\  end
        \\end
        \\c = Child.new
        \\[c.collect(1, 2, 3, k: 4, z: 5), c.collect(1), c.add(10)]
    );
}

test "e2e VM: super with no next method fails on both engines (issue #220)" {
    const source =
        \\class Lone
        \\  def go
        \\    super
        \\  end
        \\end
        \\Lone.new.go
    ;
    try expectBothRaise(source, "NoMethodError", "super: no superclass method 'go' for an instance of Lone");
}

test "e2e VM: super outside a method doesn't compile (issue #220)" {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const source = "class Foo\n  super\nend\n";
    var trans = translator.Translator.init(gpa, &fola_ast, source);
    defer trans.deinit();
    const node = translator.translate(&trans, prism.parse(prism_arena, source));
    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    try testing.expectError(error.UnsupportedNode, c.compileProgram(node));
}

//------------------------------------------------------------------------------
// Runtime errors as Ruby exceptions, SystemStackError, and how exceptions
// are reported (issue #221)
//------------------------------------------------------------------------------

test "e2e VM: runtime failures raise core exceptions with Ruby's messages (issue #221)" {
    try expectBothRaise("1 / 0", "ZeroDivisionError", "divided by 0");
    try expectBothRaise("1 + nil", "TypeError", "type mismatch");
    try expectBothRaise("nil.upcase", "NoMethodError", "undefined method 'upcase' for nil");
    try expectBothRaise("true.frobnicate", "NoMethodError", "undefined method 'frobnicate' for true");
    try expectBothRaise("5.frobnicate", "NoMethodError", "undefined method 'frobnicate' for an instance of Integer");
    try expectBothRaise("class Foo\nend\nFoo.new.bar", "NoMethodError", "undefined method 'bar' for an instance of Foo");
    try expectBothRaise("class Foo\nend\nFoo.zap", "NoMethodError", "undefined method 'zap' for class Foo");
    try expectBothRaise("module M\nend\nM.new", "NoMethodError", "undefined method 'new' for module M");
    try expectBothRaise("nonexistent_helper(1)", "NoMethodError", "undefined method 'nonexistent_helper' for main");
    try expectBothRaise("def helper\n  missing_inside\nend\nhelper", "NoMethodError", "undefined method 'missing_inside' for main");
    try expectBothRaise("class Foo\n  def go\n    gone\n  end\nend\nFoo.new.go", "NoMethodError", "undefined method 'gone' for an instance of Foo");
    try expectBothRaise("def f(a)\n  a\nend\nf", "ArgumentError", "wrong number of arguments (given 0, expected 1)");
    try expectBothRaise("def f\n  yield\nend\nf", "LocalJumpError", "no block given (yield)");
    // A NoMethodError is a NameError, as in Ruby.
    try expectBothRaise("nil.upcase", "NameError", "undefined method 'upcase' for nil");
}

test "e2e VM: a rescued runtime failure retries, runs ensure, and unwinds out of blocks (issue #221)" {
    try expectBothPrint(
        \\def risky(d)
        \\  10 / d
        \\end
        \\attempts = 0
        \\d = 0
        \\begin
        \\  attempts += 1
        \\  puts risky(d)
        \\rescue ZeroDivisionError => e
        \\  puts e.message
        \\  d = 2
        \\  retry
        \\ensure
        \\  puts "ensure"
        \\end
        \\puts attempts
        \\total = 0
        \\begin
        \\  3.times { |i| total += 10 / (1 - i) }
        \\rescue ZeroDivisionError
        \\  puts "block"
        \\end
        \\puts total
        \\
    , "divided by 0\n5\nensure\n2\nblock\n10\n");
}

/// Under `zig build test-vm-gc-stress` (`FOLA_GC_STRESS=1`), collect only
/// every `interval` allocations until the returned guard's `restore`: a
/// program 10,000 calls deep scans a stack that deep on every collection,
/// so collecting on every allocation there takes minutes.
fn sparserGcStress(comptime interval: [:0]const u8) struct {
    old: ?[:0]const u8,
    fn restore(self: @This()) void {
        const old = self.old orelse return;
        _ = setenv("FOLA_GC_STRESS", old, 1);
        std.heap.c_allocator.free(old);
    }
} {
    const old = std.c.getenv("FOLA_GC_STRESS") orelse return .{ .old = null };
    const saved = std.heap.c_allocator.dupeZ(u8, std.mem.span(old)) catch return .{ .old = null };
    _ = setenv("FOLA_GC_STRESS", interval ++ "", 1);
    return .{ .old = saved };
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

test "e2e VM: runaway recursion raises SystemStackError, and the program carries on (issue #221)" {
    const stress = sparserGcStress("1000");
    defer stress.restore();
    try expectBothPrint(
        \\def down(n)
        \\  down(n + 1)
        \\end
        \\begin
        \\  down(0)
        \\rescue SystemStackError => e
        \\  puts e.message
        \\end
        \\def again(n)
        \\  n
        \\end
        \\puts again(7)
        \\
    , "stack level too deep\n7\n");
    // Recursing through blocks a built-in runs nests the dispatch loop in
    // Zig too.
    try expectBothPrint(
        \\def nest(n)
        \\  1.times { nest(n + 1) }
        \\end
        \\begin
        \\  nest(0)
        \\rescue SystemStackError => e
        \\  puts e.message
        \\end
        \\
    , "stack level too deep\n");
}

test "e2e VM: SystemStackError isn't a StandardError (issue #221)" {
    const stress = sparserGcStress("1000");
    defer stress.restore();
    try expectBothPrint(
        \\def down(n)
        \\  down(n + 1)
        \\end
        \\begin
        \\  begin
        \\    down(0)
        \\  rescue => e
        \\    puts "standard"
        \\  end
        \\rescue Exception => e
        \\  puts e.message
        \\end
        \\
    , "stack level too deep\n");
}

test "e2e VM: raise forms and Exception#message/to_s, re-raising with a bare raise (issue #221)" {
    try expectBothPrint(
        \\begin
        \\  raise "plain"
        \\rescue RuntimeError => e
        \\  puts e.message
        \\end
        \\begin
        \\  raise ArgumentError
        \\rescue ArgumentError => e
        \\  puts e.message
        \\end
        \\begin
        \\  raise TypeError, "typed"
        \\rescue TypeError => e
        \\  puts e.to_s
        \\end
        \\begin
        \\  raise IndexError.new("built")
        \\rescue IndexError => e
        \\  puts e.message
        \\end
        \\begin
        \\  begin
        \\    1 / 0
        \\  rescue ZeroDivisionError
        \\    raise
        \\  end
        \\rescue ZeroDivisionError => e
        \\  puts e.message
        \\end
        \\
    , "plain\nArgumentError\ntyped\nbuilt\ndivided by 0\n");
}

/// `text` without its backtrace lines (`\tfrom ...`), for an exception
/// the tree-walker gives a backtrace where the VM doesn't: one created but
/// never raised (the tree-walker records where it was created), or a
/// runtime failure such as `1 / 0` (the tree-walker records none).
fn withoutBacktrace(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "\tfrom ")) continue;
        if (!first) try out.append(gpa, '\n');
        first = false;
        try out.appendSlice(gpa, line);
    }
    return out.toOwnedSlice(gpa);
}

test "e2e VM: Exception#full_message is the uncaught-exception report (issue #221)" {
    const source =
        \\e = ArgumentError.new("bad")
        \\print e.full_message
        \\print e.full_message(highlight: false)
        \\
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const walked = try runTreeWalker(a, source);
    const compiled = try runVm(a, source);
    const expected = "(eval): bad (ArgumentError)\n(eval): bad (ArgumentError)\n";
    try testing.expectEqualStrings(expected, compiled.output);
    try testing.expectEqualStrings(expected, try withoutBacktrace(a, walked.output));
}

/// Runs `source` (as the script `t.rb`) on both engines, expecting it to
/// end with an uncaught exception that each reports as `fola run` would,
/// as `expected`: the VM exactly, the tree-walker apart from the backtrace
/// unless `walker_traced` (see `withoutBacktrace`).
fn expectBothReport(source: [:0]const u8, expected: []const u8, walker_traced: bool) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tree = ast.Ast.init(a);
    defer tree.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(a, &tree, source);
    defer trans.deinit();
    const node = translator.translate(&trans, prism.parse(prism_arena, source));
    try testing.expect(!trans.hasErrors());

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var env = env_mod.Environment.init(a, null);
    defer env.deinit();
    env.script_path = "t.rb";
    const err = if (eval_mod.eval(node, &env, a, &discard.writer)) |_| return error.TestExpectedError else |e| e;
    var walker_report: std.Io.Writer.Allocating = .init(a);
    try eval_mod.reportError(&walker_report.writer, "t.rb", err, &env);
    const walked = walker_report.written();
    try testing.expectEqualStrings(
        if (walker_traced) expected else try withoutBacktrace(a, expected),
        if (walker_traced) walked else try withoutBacktrace(a, walked),
    );

    const gpa = testing.allocator;
    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    c.chunk.file = "t.rb";
    try c.compileProgram(node);
    var machine = try VM.init(gpa, &c.chunk, &discard.writer);
    defer machine.deinit();
    try testing.expectError(error.UncaughtException, machine.run());
    var vm_report: std.Io.Writer.Allocating = .init(a);
    try machine.writeUncaught(&vm_report.writer, "t.rb");
    try testing.expectEqualStrings(expected, vm_report.written());
}

test "e2e VM: an uncaught exception is reported as the tree-walker reports it (issues #221, #222)" {
    try expectBothReport("raise ArgumentError, \"bad\"\n", "t.rb: bad (ArgumentError)\n\tfrom t.rb:1:in `raise'\n", true);
    try expectBothReport("raise \"plain\"\n", "t.rb: plain (RuntimeError)\n\tfrom t.rb:1:in `raise'\n", true);
    try expectBothReport("def f\n  nil.zork\nend\nf\n",
        "t.rb: undefined method 'zork' for nil (NoMethodError)\n\tfrom t.rb:2:in `zork'\n\tfrom t.rb:4:in `f'\n", true);
    try expectBothReport("class Oops < StandardError\nend\nraise Oops\n", "t.rb: Oops (Oops)\n\tfrom t.rb:3:in `raise'\n", true);
    try expectBothReport("def f(a)\nend\n\nf\n",
        "t.rb: wrong number of arguments (given 0, expected 1) (ArgumentError)\n\tfrom t.rb:4:in `f'\n", true);
    // The tree-walker gives a runtime failure no backtrace; the VM names
    // the operator, as Ruby does.
    try expectBothReport("1 / 0\n", "t.rb: divided by 0 (ZeroDivisionError)\n\tfrom t.rb:1:in `/'\n", false);
    try expectBothReport("def f\n  1.times do |x|\n    x / 0\n  end\nend\nf\n",
        "t.rb: divided by 0 (ZeroDivisionError)\n\tfrom t.rb:3:in `/'\n\tfrom t.rb:2:in `times'\n\tfrom t.rb:6:in `f'\n", false);
}

test "e2e VM: Exception#backtrace lists the call sites, as on the tree-walker (#222)" {
    // Through a method called with `call` and with `call_method`, a block
    // run by a built-in (`times`), `yield`, `new` and `super`: `yield` and
    // `super` add no entry of their own, on either engine.
    try expectBothPrint(
        \\def fetch(x)
        \\  raise "boom" if x > 1
        \\  fetch(x + 1)
        \\end
        \\def outer
        \\  1.times do |i|
        \\    fetch(i + 1)
        \\  end
        \\end
        \\def through
        \\  yield
        \\end
        \\class A
        \\  def initialize
        \\    raise "init"
        \\  end
        \\  def m
        \\    raise "m"
        \\  end
        \\end
        \\class B < A
        \\  def initialize
        \\  end
        \\  def m
        \\    through { super }
        \\  end
        \\end
        \\begin
        \\  outer
        \\rescue => e
        \\  p e.backtrace
        \\end
        \\begin
        \\  A.new
        \\rescue => e
        \\  p e.backtrace
        \\end
        \\begin
        \\  B.new.m
        \\rescue => e
        \\  p e.backtrace
        \\end
        \\nil
        \\
    ,
        \\["(eval):2:in `raise'", "(eval):3:in `fetch'", "(eval):7:in `fetch'", "(eval):6:in `times'", "(eval):29:in `outer'"]
        \\["(eval):15:in `raise'", "(eval):34:in `new'"]
        \\["(eval):18:in `raise'", "(eval):25:in `through'", "(eval):39:in `m'"]
        \\
    );
}

test "e2e VM: a re-raised exception keeps the backtrace of where it was first raised" {
    const gpa = testing.allocator;
    const result = try runVm(gpa,
        \\def f
        \\  raise "x"
        \\end
        \\def g
        \\  f
        \\rescue => e
        \\  raise e
        \\end
        \\begin
        \\  begin
        \\    g
        \\  ensure
        \\    nil
        \\  end
        \\rescue => e
        \\  p e.backtrace
        \\end
        \\
    );
    defer gpa.free(result.output);
    try testing.expectEqualStrings("[\"(eval):2:in `raise'\", \"(eval):5:in `f'\", \"(eval):11:in `g'\"]\n", result.output);
}

test "e2e VM: an exception that was never raised has no backtrace" {
    const gpa = testing.allocator;
    const result = try runVm(gpa, "ArgumentError.new(\"x\").backtrace\n");
    defer gpa.free(result.output);
    try testing.expect(result.value == .nil);
}

test "e2e VM: caller and caller_locations list the enclosing call sites, as on the tree-walker" {
    try expectBothPrint(
        \\def inner
        \\  x = [caller, caller(1, 1), caller_locations(0, 1)[0].lineno, caller_locations(0, 1)[0].label,
        \\       caller_locations[1].path, caller_locations[0].to_s, caller(5)]
        \\  p x
        \\end
        \\def outer
        \\  inner
        \\end
        \\outer
        \\nil
        \\
    ,
        \\[["(eval):7:in `inner'", "(eval):9:in `outer'"], ["(eval):9:in `outer'"], 7, "inner", "(eval)", "(eval):7:in `inner'", []]
        \\
    );
}

test "e2e VM: caller at the top level is empty" {
    const gpa = testing.allocator;
    const result = try runVm(gpa, "p caller\n");
    defer gpa.free(result.output);
    try testing.expectEqualStrings("[]\n", result.output);
}

//------------------------------------------------------------------------------
// Garbage collection of every heap value (issue #223)
//------------------------------------------------------------------------------

const Collected = struct { result: Value, stats: gc_heap.Stats, strings: usize };

/// Runs `source` on the VM, collecting every `interval` allocations, and
/// returns its result (an Integer, or another value that needs no heap),
/// the heap's counters and how many runtime strings are still interned.
fn runVmCollecting(source: [:0]const u8, interval: usize) !Collected {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(gpa, &fola_ast, source);
    defer trans.deinit();
    const fola_node = translator.translate(&trans, prism.parse(prism_arena, source));
    try testing.expect(!trans.hasErrors());
    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(fola_node);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var machine = try VM.init(gpa, &c.chunk, &out.writer);
    defer machine.deinit();
    gc_heap.unblockCollectionForTesting();
    machine.heap.stress_interval = interval;
    const result = try machine.run();
    return .{ .result = result, .stats = machine.heap.stats, .strings = machine.strings.count() };
}

test "e2e VM: values held only by containers, ivars, globals and constants survive collection (issue #223)" {
    if (!gc_heap.supported) return error.SkipZigTest;
    const run = try runVmCollecting(
        \\class Node
        \\  @registry = []
        \\  def self.registry
        \\    @registry
        \\  end
        \\  def initialize(name, child)
        \\    @name = name
        \\    @child = child
        \\  end
        \\  def name
        \\    @name
        \\  end
        \\  def child
        \\    @child
        \\  end
        \\end
        \\TABLE = {}
        \\$list = []
        \\i = 0
        \\while i < 30
        \\  n = Node.new("node " + i.to_s, [i, {k: "v" + i.to_s}])
        \\  Node.registry << n
        \\  TABLE["n" + i.to_s] = n
        \\  $list << [n, 2 ** 70 + i]
        \\  i += 1
        \\end
        \\ok = 0
        \\i = 0
        \\while i < 30
        \\  n = TABLE["n" + i.to_s]
        \\  ok += 1 if n.name == "node " + i.to_s
        \\  ok += 1 if n.child[1][:k] == "v" + i.to_s
        \\  ok += 1 if Node.registry[i].name == n.name
        \\  ok += 1 if $list[i][1] - 2 ** 70 == i
        \\  i += 1
        \\end
        \\ok
        \\
    , 1);
    try testing.expectEqual(@as(i64, 120), run.result.integer);
    try testing.expect(run.stats.collections > 100);
}

test "e2e VM: a long loop that keeps nothing it makes stays within a bounded heap (issue #223)" {
    if (!gc_heap.supported) return error.SkipZigTest;
    const run = try runVmCollecting(
        \\class Box
        \\  def initialize(v)
        \\    @v = [v, {v: v}]
        \\  end
        \\end
        \\i = 0
        \\while i < 20000
        \\  b = Box.new(i)
        \\  s = "item " + i.to_s
        \\  i += 1
        \\end
        \\i
        \\
    , 256);
    try testing.expectEqual(@as(i64, 20000), run.result.integer);
    // Without collection every iteration's object, arrays, hash and
    // string would still be on the heap.
    try testing.expect(run.stats.bytes_freed > 10 * run.stats.peak_bytes);
}

test "e2e VM: runtime strings the program drops leave the intern table (issue #223)" {
    if (!gc_heap.supported) return error.SkipZigTest;
    const run = try runVmCollecting(
        \\i = 0
        \\keep = "kept " + 1.to_s
        \\while i < 5000
        \\  s = "s" + i.to_s
        \\  i += 1
        \\end
        \\keep == "kept 1" ? i : -1
        \\
    , 64);
    try testing.expectEqual(@as(i64, 5000), run.result.integer);
    try testing.expect(run.strings < 1000);
}

test "e2e VM: a program larger than 64 KB of bytecode compiles and runs (issue #224)" {
    const gpa = testing.allocator;
    var src: std.Io.Writer.Allocating = .init(gpa);
    defer src.deinit();
    // Jumps and handler targets past offset 65535 used to be rejected
    // (`JumpTooFar`); this program puts a def, a loop, an if/else and a
    // rescue handler all beyond that point.
    try src.writer.writeAll("x = 0\n");
    for (0..7000) |_| try src.writer.writeAll("x += 1\n");
    try src.writer.writeAll(
        \\def late(n)
        \\  n > 3 ? n * 2 : 0
        \\end
        \\i = 0
        \\while i < 5
        \\  i += 1
        \\end
        \\r = begin
        \\  raise "boom"
        \\rescue
        \\  late(i)
        \\end
        \\x + r
        \\
    );
    const source = try gpa.dupeZ(u8, src.written());
    defer gpa.free(source);

    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(gpa, &fola_ast, source);
    defer trans.deinit();
    const node = translator.translate(&trans, prism.parse(prism_arena, source));
    try testing.expect(!trans.hasErrors());
    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(node);
    try testing.expect(c.chunk.code.items.len > std.math.maxInt(u16));

    const run = try runVm(gpa, source);
    defer gpa.free(run.output);
    try testing.expectEqual(@as(i64, 7010), run.value.integer);
}

//------------------------------------------------------------------------------
// The top-level main object, and programs split across files (issue #225)
//------------------------------------------------------------------------------

const vm_file = @import("file.zig");
const vm_dir = @import("dir.zig");

/// A scratch directory under `.zig-cache/tmp` for a multi-file program.
const Project = struct {
    tmp: std.testing.TmpDir,
    dir: []const u8,
    gpa: std.mem.Allocator,

    fn init(gpa: std.mem.Allocator) !Project {
        const tmp = std.testing.tmpDir(.{});
        const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        return .{ .tmp = tmp, .dir = dir, .gpa = gpa };
    }

    fn deinit(self: *Project) void {
        self.gpa.free(self.dir);
        self.tmp.cleanup();
    }

    /// The path of `name` in the project (caller frees).
    fn path(self: Project, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ self.dir, name });
    }

    /// Write `name` (and the directories above it) with `text`.
    fn write(self: Project, name: []const u8, text: []const u8) !void {
        const full = try self.path(name);
        defer self.gpa.free(full);
        try vm_dir.makePath(vm_file.defaultIo(), vm_file.dirname(full));
        _ = try vm_file.writeFile(vm_file.defaultIo(), full, text, false);
    }

    const Run = struct { output: []u8, uncaught: ?[]const u8 = null };

    /// Run the file `main` of the project on the VM, with `lib` (relative
    /// to the project) on `$LOAD_PATH`. Free the result's `output`.
    fn run(self: Project, main: []const u8, lib: []const []const u8) !Run {
        const gpa = self.gpa;
        const main_path = try self.path(main);
        defer gpa.free(main_path);
        const source = try vm_file.readFile(vm_file.defaultIo(), gpa, main_path);
        defer gpa.free(source);
        const source_z = try gpa.dupeZ(u8, source);
        defer gpa.free(source_z);

        var libs = try gpa.alloc([]const u8, lib.len);
        defer {
            for (libs) |l| gpa.free(l);
            gpa.free(libs);
        }
        for (lib, 0..) |l, i| libs[i] = try self.path(l);

        var fola_ast = ast.Ast.init(gpa);
        defer fola_ast.deinit();
        const prism_arena = prism.pm_arena_new();
        defer prism.pm_arena_free(prism_arena);
        var trans = translator.Translator.init(gpa, &fola_ast, source_z);
        defer trans.deinit();
        const node = translator.translate(&trans, prism.parse(prism_arena, source_z));
        try testing.expect(!trans.hasErrors());
        var c = compiler.Compiler.init(gpa);
        defer c.deinit();
        c.chunk.file = main_path;
        try c.compileProgram(node);

        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var machine = try VM.init(gpa, &c.chunk, &out.writer);
        defer machine.deinit();
        machine.parser = loader.parseSource;
        machine.lib_paths = libs;
        machine.program_name = main_path;
        var uncaught: ?[]const u8 = null;
        _ = machine.run() catch |err| switch (err) {
            error.UncaughtException => {
                var report: std.Io.Writer.Allocating = .init(gpa);
                defer report.deinit();
                try machine.writeUncaught(&report.writer, main_path);
                uncaught = try gpa.dupe(u8, report.written());
            },
            else => return err,
        };
        return .{ .output = try gpa.dupe(u8, out.written()), .uncaught = uncaught };
    }
};

fn expectProject(project: Project, main: []const u8, lib: []const []const u8, expected: []const u8) !void {
    const result = try project.run(main, lib);
    defer project.gpa.free(result.output);
    defer if (result.uncaught) |u| project.gpa.free(u);
    if (result.uncaught) |u| std.debug.print("uncaught:\n{s}\n", .{u});
    try testing.expect(result.uncaught == null);
    try testing.expectEqualStrings(expected, result.output);
}

test "e2e VM: the top-level self is main" {
    const gpa = testing.allocator;
    const result = try runVm(gpa,
        \\puts self
        \\p self
        \\def whoami
        \\  self
        \\end
        \\puts whoami
        \\
    );
    defer gpa.free(result.output);
    try testing.expectEqualStrings("main\nmain\nmain\n", result.output);
}

test "e2e VM: top-level defs are private methods of Object" {
    const gpa = testing.allocator;
    const result = try runVm(gpa,
        \\def helper(n)
        \\  n * 2
        \\end
        \\class Widget
        \\  def run
        \\    helper(4)
        \\  end
        \\  def run_with_self
        \\    self.helper(5)
        \\  end
        \\  def self.build
        \\    helper(6)
        \\  end
        \\end
        \\puts Widget.new.run
        \\puts Widget.new.run_with_self
        \\puts Widget.build
        \\def twice
        \\  yield 1
        \\  yield 2
        \\end
        \\twice { |x| puts helper(x) }
        \\puts self.helper(7)
        \\begin
        \\  Widget.new.helper(1)
        \\rescue NoMethodError => e
        \\  puts e.message
        \\end
        \\begin
        \\  5.helper(1)
        \\rescue NoMethodError => e
        \\  puts e.message
        \\end
        \\begin
        \\  nil.helper(1)
        \\rescue NoMethodError => e
        \\  puts e.message
        \\end
        \\
    );
    defer gpa.free(result.output);
    try testing.expectEqualStrings(
        "8\n10\n12\n2\n4\n14\n" ++
            "private method 'helper' called for an instance of Widget\n" ++
            "private method 'helper' called for an instance of Integer\n" ++
            "private method 'helper' called for nil\n",
        result.output,
    );
}

test "e2e VM: a later def of a top-level method replaces the earlier one at every call" {
    const gpa = testing.allocator;
    const result = try runVm(gpa,
        \\def pick
        \\  1
        \\end
        \\def use_it
        \\  pick
        \\end
        \\puts use_it
        \\def pick
        \\  2
        \\end
        \\puts use_it
        \\puts pick
        \\
    );
    defer gpa.free(result.output);
    try testing.expectEqualStrings("1\n2\n2\n", result.output);
}

test "e2e VM: require_relative loads a file once and shares its methods, classes and constants" {
    const gpa = testing.allocator;
    var project = try Project.init(gpa);
    defer project.deinit();
    try project.write("main.fola",
        \\secret = 1
        \\puts require_relative("helper")
        \\puts require_relative("helper.fola")
        \\puts require_relative("./sub/../helper")
        \\puts greet("world")
        \\puts Greeter.new("Ada").hello
        \\puts LIMIT
        \\puts secret
        \\
    );
    try project.write("helper.fola",
        \\puts self
        \\secret = 42
        \\LIMIT = 3
        \\def greet(name)
        \\  "hello, " + name
        \\end
        \\class Greeter
        \\  def initialize(name)
        \\    @name = name
        \\  end
        \\  def hello
        \\    greet(@name)
        \\  end
        \\end
        \\
    );
    try expectProject(project, "main.fola", &.{},
        "main\ntrue\nfalse\nfalse\nhello, world\nhello, Ada\n3\n1\n");
}

test "e2e VM: require finds files on $LOAD_PATH, tries .fola then .rb, and records $LOADED_FEATURES" {
    const gpa = testing.allocator;
    var project = try Project.init(gpa);
    defer project.deinit();
    try project.write("main.fola",
        \\puts $LOAD_PATH.length
        \\puts require("both")
        \\puts require("both.rb")
        \\puts require("plain")
        \\puts require("plain.rb")
        \\puts require("util/deep")
        \\puts require("json")
        \\puts require("json")
        \\puts $LOADED_FEATURES.length
        \\puts $LOADED_FEATURES[4]
        \\
    );
    try project.write("lib/both.fola", "puts \"both.fola\"\n");
    try project.write("lib/both.rb", "puts \"both.rb\"\n");
    try project.write("lib/plain.rb", "puts \"plain.rb\"\n");
    try project.write("lib/util/deep.fola", "puts \"deep\"\n");
    try expectProject(project, "main.fola", &.{"lib"},
        "1\nboth.fola\ntrue\nboth.rb\ntrue\nplain.rb\ntrue\nfalse\ndeep\ntrue\ntrue\nfalse\n5\njson.rb\n");
}

test "e2e VM: required files can require others, relative to themselves and through the load path, and cycles end" {
    const gpa = testing.allocator;
    var project = try Project.init(gpa);
    defer project.deinit();
    try project.write("main.fola",
        \\require "app/models"
        \\puts Model.describe
        \\
    );
    try project.write("lib/app/models.fola",
        \\puts "models"
        \\require_relative "base"
        \\require "app/helpers"
        \\class Model < Base
        \\  def self.describe
        \\    name + ": " + shout("model")
        \\  end
        \\end
        \\
    );
    try project.write("lib/app/base.fola",
        \\puts "base"
        \\require "app/models"
        \\class Base
        \\  def self.name
        \\    "base"
        \\  end
        \\end
        \\
    );
    try project.write("lib/app/helpers.fola",
        \\puts "helpers"
        \\def shout(text)
        \\  text + "!"
        \\end
        \\
    );
    try expectProject(project, "main.fola", &.{"lib"}, "models\nbase\nhelpers\nbase: model!\n");
}

test "e2e VM: load runs a file every time and without recording it" {
    const gpa = testing.allocator;
    var project = try Project.init(gpa);
    defer project.deinit();
    try project.write("main.fola",
        \\$count = 0
        \\puts load("tick.fola")
        \\load "tick.fola"
        \\puts $count
        \\puts $LOADED_FEATURES.length
        \\
    );
    try project.write("lib/tick.fola", "$count += 1\n");
    // `load` looks in the load path, then the current directory.
    try expectProject(project, "main.fola", &.{"lib"}, "true\n2\n0\n");
}

test "e2e VM: a missing file raises LoadError, and a file that raises can be required again" {
    const gpa = testing.allocator;
    var project = try Project.init(gpa);
    defer project.deinit();
    try project.write("main.fola",
        \\begin
        \\  require "nokogiri"
        \\rescue LoadError => e
        \\  puts e.message
        \\end
        \\begin
        \\  require_relative "nope"
        \\rescue LoadError => e
        \\  puts "LoadError"
        \\end
        \\begin
        \\  require_relative "flaky"
        \\rescue RuntimeError => e
        \\  puts "failed: " + e.message
        \\end
        \\puts $LOADED_FEATURES.length
        \\begin
        \\  require_relative "flaky"
        \\rescue RuntimeError => e
        \\  puts "failed again: " + e.message
        \\end
        \\
    );
    try project.write("flaky.fola", "puts \"flaky runs\"\nraise \"boom\"\n");
    try expectProject(project, "main.fola", &.{},
        "cannot load such file -- nokogiri\nLoadError\nflaky runs\nfailed: boom\n0\nflaky runs\nfailed again: boom\n");
}

test "e2e VM: a syntax error in a required file is a SyntaxError naming the file" {
    const gpa = testing.allocator;
    var project = try Project.init(gpa);
    defer project.deinit();
    try project.write("main.fola",
        \\begin
        \\  require_relative "broken"
        \\rescue SyntaxError => e
        \\  puts e.message
        \\end
        \\
    );
    try project.write("broken.fola", "x = 1\ndef (\n");
    const result = try project.run("main.fola", &.{});
    defer gpa.free(result.output);
    try testing.expect(result.uncaught == null);
    try testing.expect(std.mem.indexOf(u8, result.output, "/broken.fola:2: ") != null);
}

test "e2e VM: a backtrace names the file each frame is in" {
    const gpa = testing.allocator;
    var project = try Project.init(gpa);
    defer project.deinit();
    try project.write("main.fola",
        \\require_relative "boom"
        \\begin
        \\  explode
        \\rescue => e
        \\  puts e.backtrace[0]
        \\  puts e.backtrace[1]
        \\end
        \\
    );
    try project.write("boom.fola",
        \\
        \\def explode
        \\  raise "bang"
        \\end
        \\
    );
    const result = try project.run("main.fola", &.{});
    defer gpa.free(result.output);
    try testing.expect(result.uncaught == null);
    var lines = std.mem.splitScalar(u8, result.output, '\n');
    const raised = lines.next().?;
    const called = lines.next().?;
    // Required files are named by their absolute path, the main script as it was given.
    try testing.expect(std.fs.path.isAbsolute(raised));
    try testing.expect(std.mem.endsWith(u8, raised, "/boom.fola:3:in `raise'"));
    try testing.expect(std.mem.endsWith(u8, called, "/main.fola:3:in `explode'"));
}

test "e2e VM: a required file runs under a collector that collects constantly" {
    const gpa = testing.allocator;
    var project = try Project.init(gpa);
    defer project.deinit();
    try project.write("main.fola",
        \\require_relative "lib"
        \\total = 0
        \\i = 0
        \\while i < 300
        \\  total += 10 if build(i) == "item-x-item"
        \\  i += 1
        \\end
        \\puts total
        \\
    );
    try project.write("lib.fola",
        \\def build(i)
        \\  "item-" + "x" + "-item"
        \\end
        \\
    );
    // Whatever the loaded file's code refers to survives collections.
    const result = try project.run("main.fola", &.{});
    defer gpa.free(result.output);
    defer if (result.uncaught) |u| gpa.free(u);
    if (result.uncaught) |u| std.debug.print("uncaught:\n{s}\n", .{u});
    try testing.expect(result.uncaught == null);
    try testing.expectEqualStrings("3000\n", result.output);
}

//------------------------------------------------------------------------------
// Threads, Mutex, Queue, ConditionVariable, Fiber and Ractor (issue #226)
//
// The programs are the tree-walker's concurrency tests (`zig build
// test-thread` runs both), written with what the VM compiles so far: `while`
// loops and `times` where those use `map`/`each`.
//------------------------------------------------------------------------------

/// Runs `source` on the VM, collecting every `interval` allocations (0: only
/// when the heap grows), and asserts it printed `expected`.
fn expectThreadsPrint(source: [:0]const u8, expected: []const u8, interval: usize) !void {
    const gpa = testing.allocator;
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(gpa, &fola_ast, source);
    defer trans.deinit();
    const fola_node = translator.translate(&trans, prism.parse(prism_arena, source));
    try testing.expect(!trans.hasErrors());
    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(fola_node);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var machine = try VM.init(gpa, &c.chunk, &out.writer);
    defer machine.deinit();
    // The tree-walker's own thread tests turn collection off for the process.
    gc_heap.unblockCollectionForTesting();
    machine.heap.stress_interval = interval;
    _ = machine.run() catch |err| {
        std.debug.print("uncaught {s}: {s}\noutput so far:\n{s}\n", .{ @errorName(err), if (machine.uncaught_exception == .object) (machine.uncaught_exception.object.ivars.get("@message") orelse Value{ .string = "" }).string else "", out.written() });
        return err;
    };
    try testing.expectEqualStrings(expected, out.written());
}

fn expectThreads(source: [:0]const u8, expected: []const u8) !void {
    try expectThreadsPrint(source, expected, 0);
    // And under a collector that runs constantly: the other threads' stacks
    // and frames must survive it.
    if (gc_heap.supported) try expectThreadsPrint(source, expected, 3);
}

test "e2e: Thread on the VM: threads increment a shared counter under a mutex" {
    try expectThreads(
        \\mutex = Mutex.new
        \\count = 0
        \\threads = []
        \\i = 0
        \\while i < 10
        \\  threads << Thread.new do
        \\    mutex.synchronize { count += 1 }
        \\  end
        \\  i += 1
        \\end
        \\j = 0
        \\while j < threads.size
        \\  threads[j].join
        \\  j += 1
        \\end
        \\puts count == 10
        \\
    , "true\n");
    // Enough iterations that the scheduler hands the lock on in the middle
    // of the loops.
    try expectThreadsPrint(
        \\mutex = Mutex.new
        \\count = 0
        \\threads = []
        \\i = 0
        \\while i < 20
        \\  threads << Thread.new do
        \\    k = 0
        \\    while k < 400
        \\      mutex.synchronize { count += 1 }
        \\      k += 1
        \\    end
        \\  end
        \\  i += 1
        \\end
        \\threads.size.times { |n| threads[n].join }
        \\p count
        \\
    , "8000\n", 0);
}

test "e2e: Thread on the VM: new, join, value, status, and kill" {
    try expectThreads(
        \\p Thread.new(3, 4) { |a, b| a * b }.value
        \\t = Thread.new { 1 }
        \\p t.join == t
        \\p t.alive?
        \\sleeper = Thread.new { sleep 10 }
        \\Thread.pass while sleeper.status == "run"
        \\p sleeper.status
        \\sleeper.kill
        \\sleeper.join
        \\p sleeper.alive?
        \\p sleeper.status
        \\p Thread.current == Thread.main
        \\p Thread.list.size
        \\named = Thread.new { 1 }
        \\named.name = "worker"
        \\p named.name
        \\
    ,
        \\12
        \\true
        \\false
        \\"sleep"
        \\false
        \\false
        \\true
        \\1
        \\"worker"
        \\
    );
}

test "e2e: Thread on the VM: busy threads are preempted, and sleep, wakeup, and join time out" {
    try expectThreadsPrint(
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
        \\order << 3 if b.join(0.001) == nil
        \\a.join
        \\b.join
        \\p order.size
        \\
    , "true\nnil\n:woke\n0\n3\n", 0);
}

test "e2e: Thread on the VM: thread-local storage" {
    try expectThreads(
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
    , "[1, 2, [:x], true]\nnil\n:main\n[]\n");
}

test "e2e: Mutex on the VM: lock, unlock, try_lock, and ownership" {
    try expectThreads(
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
    , "false\ntrue\ntrue\nfalse\nfalse\nfalse\n:done\nfalse\ntrue\n");
}

test "e2e: Queue on the VM: SizedQueue preserves order and blocks producers and consumers" {
    try expectThreads(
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
    , "true\n2\n:a\n:b\ntrue\n[1, 2]\n1\n2\n");
}

test "e2e: ConditionVariable on the VM: wait, signal, and broadcast" {
    try expectThreads(
        \\m = Mutex.new
        \\cv = ConditionVariable.new
        \\ready = Queue.new
        \\results = Queue.new
        \\workers = []
        \\2.times do |i|
        \\  workers << Thread.new do
        \\    m.lock
        \\    ready.push(i)
        \\    cv.wait(m)
        \\    results.push(m.owned?)
        \\    m.unlock
        \\  end
        \\end
        \\2.times { ready.pop }
        \\cv.broadcast
        \\workers[0].join
        \\workers[1].join
        \\p results.size
        \\p results.pop
        \\p results.pop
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
    , "2\ntrue\ntrue\ntrue\n");
}

test "e2e: ConditionVariable on the VM: waiters wake in order and a waiter never takes its own signal" {
    try expectThreads(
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
    , "[0, 1, 2]\nfalse\n:woken\n");
}

test "e2e: Fiber on the VM: resume and yield pass values in both directions" {
    try expectThreads(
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
    , "false\n[3, 4]\n18\n42\nfalse\n");
}

test "e2e: Fiber on the VM: a fiber yields from inside a block a built-in is running" {
    try expectThreads(
        \\total = 0
        \\f = Fiber.new do
        \\  3.times { |i| total += Fiber.yield(i) }
        \\  :done
        \\end
        \\p f.resume
        \\p f.resume(10)
        \\p f.resume(20)
        \\p f.resume(30)
        \\p total
        \\p f.alive?
        \\
    , "0\n1\n2\n:done\n60\nfalse\n");
}

test "e2e: Fiber on the VM: errors, thread identity, and suspended fibers at shutdown" {
    try expectThreads(
        \\f = Fiber.new { [Thread.current == Thread.main, Thread.list.size] }
        \\p f.resume[0]
        \\p Thread.list.size
        \\Fiber.new { 1 }
        \\g = Fiber.new { Fiber.yield(1); 2 }
        \\p g.resume
        \\
    , "true\n1\n1\n");
    const gpa = testing.allocator;
    try expectVmUncaught(gpa, "Fiber.yield\n", "FiberError", "attempt to yield on a root fiber");
    try expectVmUncaught(gpa, "f = Fiber.new { 1 }\nf.resume\nf.resume\n", "FiberError", "dead fiber called");
}

test "e2e: Queue on the VM: nonblocking errors" {
    const gpa = testing.allocator;
    try expectVmUncaught(gpa, "Queue.new.pop(true)\n", "ThreadError", "queue empty");
    try expectVmUncaught(gpa, "q = SizedQueue.new(1)\nq.push(1)\nq.push(2, true)\n", "ThreadError", "queue full");
    try expectVmUncaught(gpa, "SizedQueue.new(0)\n", "ArgumentError", "queue size must be positive");
}

test "e2e: Thread on the VM: errors raise ThreadError, and join re-raises a thread's exception" {
    const gpa = testing.allocator;
    const cases = [_]struct { source: [:0]const u8, class_name: []const u8, message: []const u8 }{
        .{ .source = "m = Mutex.new\nm.lock\nm.lock\n", .class_name = "ThreadError", .message = "deadlock; recursive locking" },
        .{ .source = "Mutex.new.unlock\n", .class_name = "ThreadError", .message = "Attempt to unlock a mutex which is not locked" },
        .{ .source = "m = Mutex.new\nThread.new { m.lock; sleep }\nThread.pass until m.locked?\nm.unlock\n", .class_name = "ThreadError", .message = "Attempt to unlock a mutex which is locked by another thread/fiber" },
        .{ .source = "Thread.current.join\n", .class_name = "ThreadError", .message = "Target thread must not be current thread" },
        .{ .source = "Thread.new\n", .class_name = "ThreadError", .message = "must be called with a block" },
        .{ .source = "t = Thread.new { raise \"boom\" }\nt.join\n", .class_name = "RuntimeError", .message = "boom" },
        .{ .source = "m = Mutex.new\nm.synchronize { raise \"inside\" }\n", .class_name = "RuntimeError", .message = "inside" },
    };
    for (cases) |case| try expectVmUncaught(gpa, case.source, case.class_name, case.message);
    // `synchronize` releases the lock when its block raises, and the thread
    // that raised has no status.
    try expectThreads(
        \\m = Mutex.new
        \\t = Thread.new { m.synchronize { raise "x" } }
        \\Thread.pass while t.alive?
        \\p m.locked?
        \\p t.status
        \\begin
        \\  t.join
        \\rescue => e
        \\  puts e.message
        \\end
        \\
    , "false\nnil\nx\n");
}

test "e2e: Thread on the VM: threads still running when the program ends are stopped" {
    try expectThreads(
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
    , "bye\n");
}

test "e2e: Thread on the VM: a thread started by a thread reaches the locals of both" {
    try expectThreads(
        \\total = 0
        \\m = Mutex.new
        \\outer = Thread.new do
        \\  extra = 100
        \\  inner = Thread.new { m.synchronize { total += 5 + extra } }
        \\  inner.join
        \\  m.synchronize { total += 1 }
        \\end
        \\outer.join
        \\p total
        \\
    , "106\n");
}

test "e2e: Thread on the VM: every thread's values survive collection" {
    // Each worker keeps its strings only in its own locals, on its own
    // stack, while the others run and collect.
    try expectThreadsPrint(
        \\results = Queue.new
        \\workers = []
        \\4.times do |n|
        \\  workers << Thread.new(n) do |id|
        \\    list = []
        \\    j = 0
        \\    while j < 120
        \\      list << "item-" + id.to_s + "-" + j.to_s
        \\      Thread.pass if j % 40 == 0
        \\      j += 1
        \\    end
        \\    results.push(list.size)
        \\    list[119]
        \\  end
        \\end
        \\4.times { |n| puts workers[n].value }
        \\p results.size
        \\
    , "item-0-119\nitem-1-119\nitem-2-119\nitem-3-119\n4\n", 5);
}

test "e2e: Thread on the VM: Ractors run isolated and exchange copies" {
    try expectThreads(
        \\r = Ractor.new(5) { |n| n * 2 }
        \\p r.take
        \\echo = Ractor.new do
        \\  msg = Ractor.receive
        \\  Ractor.yield(msg + 1)
        \\  :bye
        \\end
        \\echo.send(41)
        \\p echo.take
        \\p echo.take
        \\p echo.alive?
        \\data = ["a", [1, 2]]
        \\copy = Ractor.new(data) { |d| d[1] << 3; d }.take
        \\p copy
        \\p data
        \\
    , "10\n42\n:bye\nfalse\n[\"a\", [1, 2, 3]]\n[\"a\", [1, 2]]\n");
    const gpa = testing.allocator;
    try expectVmUncaught(gpa, "x = 1\nRactor.new { x }.take\n", "Ractor::IsolationError", "can not isolate a Proc because it accesses outer variables");
    try expectVmUncaught(gpa, "$g = 1\nRactor.new { $g }.take\n", "Ractor::IsolationError", "global variables are not available inside a Ractor");
    try expectVmUncaught(gpa, "Ractor.new { 1 }.send(Object.new)\n", "Ractor::IsolationError", "message contains an unshareable object");
}

/// A VM session (a REPL) over an empty chunk, fed one input at a time.
const Session = struct {
    gpa: std.mem.Allocator,
    chunk: compiler.Chunk = .{},
    out: std.Io.Writer.Allocating,
    machine: VM = undefined,

    fn start(self: *Session, gpa: std.mem.Allocator) !void {
        self.* = .{ .gpa = gpa, .out = .init(gpa) };
        self.machine = try VM.init(gpa, &self.chunk, &self.out.writer);
        self.machine.parser = loader.parseSource;
        self.machine.locals_parser = loader.parseWithLocals;
        try self.machine.startSession();
    }

    fn deinit(self: *Session) void {
        self.machine.deinit();
        self.chunk.deinit(self.gpa);
        self.out.deinit();
    }

    fn input(self: *Session, source: []const u8) !VM.InputResult {
        return self.machine.runInput("(repl)", source);
    }
};

test "VM session: locals, methods, classes and constants persist between inputs" {
    var session: Session = undefined;
    try session.start(testing.allocator);
    defer session.deinit();

    try testing.expectEqual(@as(i64, 3), (try session.input("x = 3")).value.integer);
    try testing.expectEqual(@as(i64, 7), (try session.input("y = x + 4")).value.integer);
    try testing.expectEqual(@as(i64, 10), (try session.input("x + y")).value.integer);
    _ = try session.input("def double(n) = n * 2");
    try testing.expectEqual(@as(i64, 14), (try session.input("double(y)")).value.integer);
    _ = try session.input("class Counter\n  def initialize; @n = 0; end\n  def bump; @n += 1; end\nend");
    _ = try session.input("c = Counter.new");
    _ = try session.input("c.bump");
    try testing.expectEqual(@as(i64, 2), (try session.input("c.bump")).value.integer);
    _ = try session.input("LIMIT = 5");
    try testing.expectEqual(@as(i64, 5), (try session.input("LIMIT")).value.integer);
    _ = try session.input("puts x");
    try testing.expectEqualStrings("3\n", session.out.written());
}

test "VM session: an uncaught exception or a syntax error ends only its input" {
    var session: Session = undefined;
    try session.start(testing.allocator);
    defer session.deinit();

    _ = try session.input("a = 1");
    const raised = try session.input("b = 2\nraise ArgumentError, 'boom'");
    try testing.expectEqualStrings("ArgumentError", raised.exception.object.class.name);
    // The variable the failed input introduced is still there, and so is `a`.
    try testing.expectEqual(@as(i64, 3), (try session.input("a + b")).value.integer);
    const broken = try session.input("def (");
    try testing.expect(broken == .syntax_error);
    try testing.expectEqual(@as(i64, 1), (try session.input("a")).value.integer);
    // A rescue inside an input works, and a later raise is still catchable.
    try testing.expectEqualStrings("caught", (try session.input("begin; 1 / 0; rescue; 'caught'; end")).value.string);
    try testing.expectEqual(@as(i64, 2), (try session.input("c = 2")).value.integer);
}

test "VM session: blocks and require work across inputs" {
    var session: Session = undefined;
    try session.start(testing.allocator);
    defer session.deinit();

    _ = try session.input("total = 0");
    _ = try session.input("3.times { |i| total += i + 1 }");
    try testing.expectEqual(@as(i64, 6), (try session.input("total")).value.integer);
    const missing = try session.input("require 'nope_not_there'");
    try testing.expectEqualStrings("LoadError", missing.exception.object.class.name);
    try testing.expectEqual(@as(i64, 6), (try session.input("total")).value.integer);
}

/// Runs `source` on the VM with a parser installed, so `eval` can compile
/// code at run time.
fn runVmWithParser(gpa: std.mem.Allocator, source: [:0]const u8) !struct { value: Value, output: []u8 } {
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(gpa, &fola_ast, source);
    defer trans.deinit();
    const node = translator.translate(&trans, prism.parse(prism_arena, source));
    try testing.expect(!trans.hasErrors());
    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(node);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var machine = try VM.init(gpa, &c.chunk, &out.writer);
    defer machine.deinit();
    machine.parser = loader.parseSource;
    machine.locals_parser = loader.parseWithLocals;
    const result = machine.run() catch |err| {
        if (err == error.UncaughtException and machine.uncaught_exception == .object) {
            const exc = machine.uncaught_exception.object;
            std.debug.print("uncaught {s}: {s}\n", .{ exc.class.name, if (exc.ivars.get("@message")) |m| m.string else "" });
        }
        return err;
    };
    return .{ .value = result, .output = try gpa.dupe(u8, out.written()) };
}

test "VM eval: runs a string in the caller's scope" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runVmWithParser(arena.allocator(),
        \\x = 1
        \\a = eval("x + 1")
        \\eval("x = 10")
        \\def twice(n)
        \\  eval("n * 2")
        \\end
        \\sum = 0
        \\3.times { |i| sum += eval("i + x") }
        \\puts a
        \\puts x
        \\puts twice(21)
        \\puts sum
        \\puts eval("[x, x].length")
    );
    try testing.expectEqualStrings("2\n10\n42\n33\n2\n", result.output);
}

test "VM eval: syntax errors and exceptions are catchable, and a user eval method wins" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runVmWithParser(arena.allocator(),
        \\class Calc
        \\  def eval(expr) = "calc:" + expr
        \\  def run = eval("1 + 1")
        \\end
        \\r = begin
        \\  eval("1 +")
        \\rescue SyntaxError
        \\  "syntax"
        \\end
        \\q = begin
        \\  eval("1 / 0")
        \\rescue ZeroDivisionError
        \\  "zero"
        \\end
        \\n = 5
        \\puts r
        \\puts q
        \\puts Calc.new.run
        \\puts local_variables.length
        \\puts eval("def evald = 7; evald")
    );
    try testing.expectEqualStrings("syntax\nzero\ncalc:1 + 1\n3\n7\n", result.output);
}

test "VM eval: instance_eval and class_eval of a string" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runVmWithParser(arena.allocator(),
        \\class Box
        \\  def initialize; @v = 9; end
        \\end
        \\b = Box.new
        \\k = 3
        \\Box.class_eval("def doubled = @v * 2")
        \\puts b.instance_eval("@v + k")
        \\puts b.doubled
    );
    try testing.expectEqualStrings("12\n18\n", result.output);
}

test "VM: attr_reader, attr_writer and attr_accessor match the tree-walker" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try expectSameResult(arena.allocator(),
        \\class P
        \\  attr_accessor :x, :y
        \\  attr_reader :z
        \\  attr_writer :w
        \\  def initialize(x); @x = x; @z = 9; end
        \\  def w_val; @w; end
        \\end
        \\a = P.new(1)
        \\a.y = 5
        \\a.x += 2
        \\a.w = 7
        \\puts a.x, a.y, a.z, a.w_val
        \\begin
        \\  a.z = 1
        \\rescue NoMethodError
        \\  puts "no writer"
        \\end
        \\
    );
}

test "VM: JSON.parse, generate and pretty_generate match the tree-walker" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try expectSameResult(arena.allocator(),
        \\class Pt
        \\  def initialize(x); @x = x; end
        \\  def to_json(*a); "{\"pt\":" + @x.to_s + "}"; end
        \\end
        \\class Tag
        \\  def to_s; "tag!"; end
        \\end
        \\h = {name: "a", list: [1, 2.5, nil, true], nested: {k: "v"}}
        \\s = JSON.generate(h)
        \\puts s
        \\puts JSON.pretty_generate(h)
        \\puts JSON.parse(s) == h
        \\puts JSON.generate(JSON.parse(s, symbolize_names: false))
        \\puts JSON.generate([Pt.new(3), Tag.new, {k: Pt.new(4)}])
        \\puts [1, "a"].to_json
        \\begin
        \\  JSON.parse("{bad")
        \\rescue JSON::ParserError => e
        \\  puts "parser: " + e.message
        \\end
        \\begin
        \\  JSON.generate(Float::NAN)
        \\rescue JSON::GeneratorError => e
        \\  puts "gen: " + e.message
        \\end
        \\begin
        \\  JSON.parse("nope")
        \\rescue JSON::JSONError
        \\  puts "json error"
        \\end
        \\
    );
}

test "VM: Array, Hash, String and Range methods match the tree-walker" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try expectSameResult(arena.allocator(),
        \\class Pt
        \\  attr_reader :x
        \\  def initialize(x); @x = x; end
        \\  def to_s; "Pt" + @x.to_s; end
        \\end
        \\a = [3, 1, 2]
        \\puts a.map { |i| i * 2 }.inspect
        \\puts a.sort.inspect
        \\puts a.select { |i| i > 1 }.inspect
        \\puts a.each_with_index.map { |v, i| v * i }.inspect
        \\puts a.inject(0) { |s, i| s + i }
        \\puts [Pt.new(1), Pt.new(2)].map { |p| p.to_s }.join(",")
        \\puts [Pt.new(1), Pt.new(2)].map { |p| p.x }.sum
        \\h = {a: 1, b: 2}
        \\puts h.inspect
        \\h.each { |k, v| puts k.to_s + "=" + v.to_s }
        \\puts h.map { |k, v| v }.inspect
        \\puts "hello".upcase
        \\puts "a,b,c".split(",").inspect
        \\puts((1..5).map { |i| i * i }.inspect)
        \\puts (1..4).select { |i| i > 2 }.inspect
        \\puts Math.sqrt(16)
        \\puts Pt.new(2).is_a?(Pt)
        \\puts Pt.new(2).respond_to?(:x)
        \\puts format("%05.1f|%s", 3.14159, "z")
        \\begin
        \\  [1].fetch(9)
        \\rescue IndexError => e
        \\  puts "idx: " + e.message
        \\end
        \\begin
        \\  [1, 2].each { |i| raise "in block " + i.to_s }
        \\rescue => e
        \\  puts e.message
        \\end
        \\
    );
}

test "VM: at_exit blocks run last-in first-out when the program ends" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try runVm(arena.allocator(),
        \\x = 1
        \\at_exit { puts "bye " + x.to_s }
        \\at_exit { puts "first" }
        \\x = 2
        \\puts "main"
        \\
    );
    try testing.expectEqualStrings("main\nfirst\nbye 2\n", result.output);
}

test "VM: ARGV and ENV come from the embedder" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const source: [:0]const u8 = "puts ARGV.inspect\nputs ENV[\"FOLA_TEST\"]\nputs ENV.key?(\"NOPE_X\")\n";
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(gpa, &fola_ast, source);
    defer trans.deinit();
    const node = translator.translate(&trans, prism.parse(prism_arena, source));
    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(node);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var machine = try VM.init(gpa, &c.chunk, &out.writer);
    defer machine.deinit();
    var environ = std.process.Environ.Map.init(gpa);
    defer environ.deinit();
    try environ.put("FOLA_TEST", "yes");
    machine.environ = &environ;
    machine.argv = &.{ "one", "two" };
    _ = try machine.run();
    try testing.expectEqualStrings("[\"one\", \"two\"]\nyes\nfalse\n", out.written());
}

test "VM: string interpolation matches the tree-walker" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try expectSameResult(arena.allocator(),
        \\class Pt
        \\  def initialize(x); @x = x; end
        \\  def to_s; "Pt(#{@x})"; end
        \\  def show; "x is #@x"; end
        \\end
        \\n = 5
        \\name = "fola"
        \\puts "hello #{name}!"
        \\puts "#{n} + #{n} = #{n + n}"
        \\puts "#{name}"
        \\puts "pt: #{Pt.new(3)} and #{Pt.new(4).show}"
        \\puts "nil: [#{nil}] sym: #{:a} float: #{1.5} arr: #{[1, "b"]}"
        \\puts "nested #{"inner #{n}"} done"
        \\puts "a" "b#{n}"
        \\
    );
}

test "VM: break in a block ends the call the block was given to" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try expectSameResult(arena.allocator(),
        \\def each_twice
        \\  yield 1
        \\  yield 2
        \\  yield 3
        \\  :finished
        \\end
        \\def with_ensure
        \\  yield 1
        \\  yield 2
        \\ensure
        \\  puts "ensure ran"
        \\end
        \\def pass_through
        \\  [10, 20, 30].each { |v| yield v }
        \\  :not_broken
        \\end
        \\r = [1, 2, 3].each { |i| break i * 10 if i == 2 }
        \\puts r
        \\puts [1, 2, 3].each { |i| break }.inspect
        \\puts [4, 5, 6].map { |i| break "early" if i == 5; i }
        \\r = each_twice { |i| break i + 100 if i == 2 }
        \\puts r
        \\puts each_twice { |i| i }
        \\r = with_ensure { |i| break "from ensure" }
        \\puts r
        \\r = (1..10).each { |i| break i if i * i > 20 }
        \\puts r
        \\r = [1, 2].each { |i| [10, 20].each { |j| break j if j == 20 }; puts "outer " + i.to_s }
        \\puts r.inspect
        \\r = [1, 2, 3].each do |i|
        \\  begin
        \\    break "in begin" if i == 2
        \\  rescue => e
        \\    puts "wrongly rescued"
        \\  end
        \\end
        \\puts r
        \\r = [1, 2, 3].each do |i|
        \\  begin
        \\    raise "x" if i == 2
        \\  rescue => e
        \\    break "rescued then broke"
        \\  end
        \\end
        \\puts r
        \\def rec(n)
        \\  return :base if n == 0
        \\  [1].each { |i| break rec(n - 1) }
        \\end
        \\puts rec(3)
        \\x = 0
        \\[1, 2, 3].each { |i| x += i; break if x > 2 }
        \\puts x
        \\h = {a: 1, b: 2}
        \\r = h.each { |k, v| break k if v == 2 }
        \\puts r
        \\puts pass_through { |i| break i if i == 20 }
        \\n = 0
        \\r = while true
        \\  n += 1
        \\  break n if n == 3
        \\end
        \\puts r
        \\r = loop do
        \\  n += 1
        \\  break n * 2 if n > 5
        \\end
        \\puts r
        \\
    );
}

test "e2e VM: a program with more than 65,536 constants compiles and runs (issue #232)" {
    const gpa = testing.allocator;
    var src: std.Io.Writer.Allocating = .init(gpa);
    defer src.deinit();
    // Integer literals aren't deduplicated, so each `x += 1` adds a
    // constant. Method names, a class, an ivar, a global and a rescue
    // handler all come after the 16-bit limit and index the pool past it.
    try src.writer.writeAll("x = 0\n");
    for (0..70_000) |_| try src.writer.writeAll("x += 1\n");
    try src.writer.writeAll(
        \\class Late
        \\  def initialize
        \\    @n = 5
        \\  end
        \\  def twice
        \\    @n * 2
        \\  end
        \\end
        \\$g = Late.new.twice
        \\r = begin
        \\  raise "boom"
        \\rescue
        \\  $g
        \\end
        \\x + r
        \\
    );
    const source = try gpa.dupeZ(u8, src.written());
    defer gpa.free(source);

    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    var trans = translator.Translator.init(gpa, &fola_ast, source);
    defer trans.deinit();
    const node = translator.translate(&trans, prism.parse(prism_arena, source));
    try testing.expect(!trans.hasErrors());
    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(node);
    try testing.expect(c.chunk.constants.count() > std.math.maxInt(u16) + 1);

    const run = try runVm(gpa, source);
    defer gpa.free(run.output);
    try testing.expectEqual(@as(i64, 70_010), run.value.integer);
}
