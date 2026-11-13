//! VM vs. tree-walker benchmarks (Week 12 milestone, issue #12): compares
//! `eval.zig`'s tree-walking evaluator against `vm.zig`'s bytecode VM on the
//! same compiled/translated program, isolating interpreter runtime from
//! parse/translate/compile overhead. See `docs/benchmarks.md` for
//! methodology and how to run these (`zig build bench -Doptimize=ReleaseFast`
//! — these are not part of the default `zig build test` step because
//! fibonacci(35) alone is ~29.8M recursive calls and would make the default
//! test suite unacceptably slow, especially since these test modules don't
//! forward `-Doptimize`... except this one, which sets it explicitly; see
//! `build.zig`'s `bench_test_mod`).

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
const gc_heap = @import("gc_heap.zig");

const Value = value.Value;
const VM = vm_mod.VM;

/// Monotonic nanosecond timestamp. Same idiom as `vm.zig`'s inline-cache
/// benchmark: this Zig version's `std.time` no longer exposes a
/// `Timer`/`Instant` outside the async `Io` interface, so this reaches
/// straight for libc's `clock_gettime`.
fn nowNs() i128 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// Parses and translates `source` once. Excluded from all timed regions
/// below -- parsing/translation is shared front-end work, not part of what
/// interpreter-vs-VM is comparing.
fn parseAndTranslate(gpa: std.mem.Allocator, fola_ast: *ast.Ast, source: [:0]const u8) !ast.Node {
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);
    var trans = translator.Translator.init(gpa, fola_ast, source);
    defer trans.deinit();
    const node = translator.translate(&trans, root);
    try testing.expect(!trans.hasErrors());
    return node;
}

const TimedResult = struct { ns: i128, value: Value };

/// Times only `eval_mod.eval(...)` -- environment setup is excluded since
/// the VM's equivalent (`VM.init`) is similarly cheap/excluded below.
fn timeTreeWalker(gpa: std.mem.Allocator, node: ast.Node) !TimedResult {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var env = env_mod.Environment.init(gpa, null);
    defer env.deinit();

    const start = nowNs();
    const result = try eval_mod.eval(node, &env, gpa, &out.writer);
    const ns = nowNs() - start;
    return .{ .ns = ns, .value = result };
}

/// Times only `VM.init(...)` + `.run()` -- compilation is excluded since
/// it's a front-end step, not interpreter runtime.
fn timeVm(gpa: std.mem.Allocator, node: ast.Node) !TimedResult {
    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(node);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    const start = nowNs();
    var machine = try VM.init(gpa, &c.chunk, &out.writer);
    defer machine.deinit();
    const result = try machine.run();
    const ns = nowNs() - start;
    return .{ .ns = ns, .value = result };
}

/// Runs one benchmark: parses/translates `source` once, times both
/// execution strategies, asserts they agree (a "faster but wrong" VM
/// defeats the point), prints timings and the speedup ratio, and asserts a
/// lenient sanity floor -- not the 10x milestone target -- so a broken
/// benchmark or a severe regression fails loudly without this test being
/// flaky over noisy CI wall-clock timing near the actual target ratio.
fn runBenchmark(gpa: std.mem.Allocator, name: []const u8, source: [:0]const u8, min_speedup: f64) !void {
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const node = try parseAndTranslate(gpa, &fola_ast, source);

    const walked = try timeTreeWalker(gpa, node);
    const compiled = try timeVm(gpa, node);

    try testing.expect(walked.value.equals(compiled.value));

    const tree_walker_ns: f64 = @floatFromInt(walked.ns);
    const vm_ns: f64 = @floatFromInt(@max(compiled.ns, 1));
    const speedup = tree_walker_ns / vm_ns;

    std.debug.print(
        "\n[benchmark] {s}: tree-walker={d}ns vm={d}ns, {d:.2}x faster\n",
        .{ name, walked.ns, compiled.ns, speedup },
    );

    try testing.expect(speedup >= min_speedup);
}

test "benchmark: factorial(20) x100_000" {
    const source =
        \\def factorial(n)
        \\  if n <= 1
        \\    1
        \\  else
        \\    n * factorial(n - 1)
        \\  end
        \\end
        \\i = 0
        \\result = 0
        \\while i < 100000
        \\  result = factorial(20)
        \\  i = i + 1
        \\end
        \\result
    ;
    try runBenchmark(testing.allocator, "factorial(20) x100_000", source, 2.0);
}

test "benchmark: fibonacci(35)" {
    const source =
        \\def fibonacci(n)
        \\  if n <= 1
        \\    n
        \\  else
        \\    fibonacci(n - 1) + fibonacci(n - 2)
        \\  end
        \\end
        \\fibonacci(35)
    ;
    try runBenchmark(testing.allocator, "fibonacci(35)", source, 2.0);
}

test "benchmark: recursive function call (count_down(30) x50_000)" {
    // Call/return overhead through the direct `call` path for top-level
    // functions, with minimal arithmetic. The method-call benchmark below
    // runs the same recursion through `call_method` on an object, so the
    // two together show what name-based dispatch costs. See
    // docs/benchmarks.md.
    const source =
        \\def count_down(n)
        \\  if n <= 0
        \\    0
        \\  else
        \\    count_down(n - 1)
        \\  end
        \\end
        \\i = 0
        \\result = 0
        \\while i < 50000
        \\  result = count_down(30)
        \\  i = i + 1
        \\end
        \\result
    ;
    try runBenchmark(testing.allocator, "recursive function call x50_000", source, 2.0);
}

test "benchmark: recursive method call (counter.count_down(30) x50_000)" {
    // The same recursion as count_down above, but as an instance method:
    // the outer `counter.count_down(30)` and the inner bare
    // `count_down(n - 1)` both dispatch through `call_method` (class
    // lookup plus the per-call-site inline cache), and the method reads an
    // ivar on every call.
    const source =
        \\class Counter
        \\  def initialize(floor)
        \\    @floor = floor
        \\  end
        \\  def count_down(n)
        \\    if n <= @floor
        \\      @floor
        \\    else
        \\      count_down(n - 1)
        \\    end
        \\  end
        \\end
        \\counter = Counter.new(0)
        \\i = 0
        \\result = 0
        \\while i < 50000
        \\  result = counter.count_down(30)
        \\  i = i + 1
        \\end
        \\result
    ;
    try runBenchmark(testing.allocator, "recursive method call x50_000", source, 2.0);
}

test "benchmark: method calls on objects (Point#add x200_000)" {
    // Receiver-qualified calls with arguments across two classes at one
    // call site, so the inline cache sees more than one receiver class.
    const source =
        \\class Point
        \\  def initialize(x, y)
        \\    @x = x
        \\    @y = y
        \\  end
        \\  def x
        \\    @x
        \\  end
        \\  def y
        \\    @y
        \\  end
        \\  def add(other)
        \\    Point.new(@x + other.x, @y + other.y)
        \\  end
        \\end
        \\p = Point.new(0, 0)
        \\one = Point.new(1, 2)
        \\i = 0
        \\while i < 200000
        \\  p = p.add(one)
        \\  i = i + 1
        \\end
        \\p.x + p.y
    ;
    try runBenchmark(testing.allocator, "method calls on objects x200_000", source, 1.0);
}

test "benchmark: blocks (map/select/reduce over 1_000 x200)" {
    const source =
        \\data = []
        \\i = 0
        \\while i < 1000
        \\  data << i
        \\  i = i + 1
        \\end
        \\total = 0
        \\n = 0
        \\while n < 200
        \\  total = total + data.map { |x| x * 2 }.select { |x| x % 3 == 0 }.reduce(0) { |a, b| a + b }
        \\  n = n + 1
        \\end
        \\total
    ;
    try runBenchmark(testing.allocator, "blocks x200", source, 1.0);
}

test "benchmark: string and array building (x20_000)" {
    const source =
        \\words = []
        \\i = 0
        \\while i < 20000
        \\  words << "w" + i.to_s
        \\  i = i + 1
        \\end
        \\total = 0
        \\words.each { |w| total = total + w.length }
        \\total
    ;
    try runBenchmark(testing.allocator, "string and array building x20_000", source, 1.0);
}

/// Runs `source` on the VM, returning its heap's counters.
fn vmHeapStats(gpa: std.mem.Allocator, source: [:0]const u8) !gc_heap.Stats {
    var fola_ast = ast.Ast.init(gpa);
    defer fola_ast.deinit();
    const node = try parseAndTranslate(gpa, &fola_ast, source);
    var c = compiler.Compiler.init(gpa);
    defer c.deinit();
    try c.compileProgram(node);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var machine = try VM.init(gpa, &c.chunk, &out.writer);
    defer machine.deinit();
    const start = nowNs();
    _ = try machine.run();
    const ns = nowNs() - start;
    const stats = machine.heap.stats;
    std.debug.print(
        "  {d}ms, {d} collections, {d:.1} MiB allocated, {d:.1} MiB peak\n",
        .{ @divTrunc(ns, std.time.ns_per_ms), stats.collections, mib(stats.bytes_freed + stats.bytes_live), mib(stats.peak_bytes) },
    );
    return stats;
}

fn mib(bytes: usize) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
}

/// A loop that makes an object, an array, a hash and a string every
/// iteration and keeps none of them.
fn allocatingLoop(comptime iterations: []const u8) [:0]const u8 {
    return 
    \\class Box
    \\  def initialize(v)
    \\    @v = v
    \\    @items = [v, v + 1]
    \\  end
    \\  def v
    \\    @v
    \\  end
    \\end
    \\i = 0
    \\sum = 0
    \\while i < 
    ++ iterations ++
        \\
        \\  h = {box: Box.new(i), list: [i, "item " + i.to_s]}
        \\  sum += h[:box].v
        \\  i += 1
        \\end
        \\sum
    ;
}

test "benchmark: memory of a long-running loop that allocates (issue #223)" {
    // The VM's heap must stay bounded however long the loop runs: 4x the
    // iterations allocates about 4x the bytes, but the peak stays near the
    // collection threshold. (Where the heap can't collect, it's a plain
    // allocator and there's nothing to measure.)
    if (!gc_heap.supported) return error.SkipZigTest;
    gc_heap.unblockCollectionForTesting();
    std.debug.print("\n[benchmark] allocating loop x100_000:\n", .{});
    const short = try vmHeapStats(testing.allocator, allocatingLoop("100000"));
    std.debug.print("[benchmark] allocating loop x400_000:\n", .{});
    const long = try vmHeapStats(testing.allocator, allocatingLoop("400000"));
    try testing.expect(long.collections > short.collections);
    try testing.expect(long.bytes_freed > 3 * short.bytes_freed);
    try testing.expect(long.peak_bytes < 2 * short.peak_bytes);
}
