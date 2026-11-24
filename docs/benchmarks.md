# VM vs. tree-walker benchmarks

Week 12's milestone (`fola_plan.md`) is:

> The factorial(20) benchmark runs 10x faster in bytecode VM than tree-walker.

This doc covers how that's measured, what each benchmark isolates, and the
results. These in-process benchmarks isolate execution of selected programs;
they do not predict the same speedup for an end-to-end Fola command or for
programs dominated by bridged standard-library methods.

## Methodology

Benchmarks live in `src/vm/bench_e2e.zig`. Each one:

1. Parses and translates a Fola source string once (Prism parse ->
   `translator.translate`), **outside** any timed region -- front-end work
   isn't part of what's being compared.
2. Times the tree-walker: a fresh `Environment`, then only the
   `eval.zig` `eval(...)` call.
3. Times the VM: compiles the same AST to a `Chunk` (untimed, same reasoning
   as parsing), then only `VM.init(...)` + `.run()`.
4. Asserts both strategies produced the same result value -- a "faster but
   wrong" VM defeats the point.
5. Prints wall-clock nanoseconds for each and the speedup ratio, using the
   same `clock_gettime(MONOTONIC)`-based timer as the existing inline-cache
   benchmark in `vm.zig` (this Zig version's `std.time` doesn't expose a
   `Timer`/`Instant` outside the async `Io` interface).
6. Asserts a lenient sanity floor (VM at least 2x faster) rather than the
   10x milestone target itself, so the test fails loudly on a broken
   benchmark or a severe regression without being flaky about hitting
   exactly 10x under noisy timing.

Iteration counts are baked into the Fola source itself via a `while` loop
(for the two benchmarks cheap enough that a single call wouldn't be
measurable), rather than re-invoking parse/compile/run from the host in a
loop -- that would reintroduce front-end overhead into the measurement.

### How to run

```
zig build bench -Doptimize=ReleaseFast
```

`-Doptimize=ReleaseFast` matters here specifically: the `bench` step's test
module is the only one in `build.zig` that forwards `-Doptimize` (the
others default to Debug regardless of the flag), and fibonacci(35) alone is
~29.8M recursive calls -- Debug timings aren't representative and the run
takes much longer. `bench` is a separate, opt-in step, not part of the
default `zig build test`, for the same reason: it would make the default
test suite unacceptably slow.

## The benchmarks

- **`factorial(20)` x100,000** -- a single `factorial(20)` call is too cheap
  to time reliably, so the Fola source loops it 100,000 times. Isolates
  arithmetic-heavy shallow recursion (depth 20, one multiply per frame).
- **`fibonacci(35)`** -- naive recursive fib, called once (~29.8M calls is
  plenty on its own). Isolates call volume under exponential branching
  recursion.
- **`recursive function call` (count_down(30) x50,000)** -- a single
  self-recursive top-level function with minimal arithmetic (`n <= 0`
  check, `n - 1`), looped 50,000 times. Isolates call/return overhead
  through the VM's direct `call` opcode, distinct from factorial/fibonacci's
  arithmetic.
- **`recursive method call` (counter.count_down(30) x50,000)** -- the same
  recursion as an instance method on a `Counter` object. Both the outer
  `counter.count_down(30)` and the inner bare `count_down(n - 1)` go through
  `call_method` (class lookup plus the per-call-site inline cache), and each
  call reads an ivar (`@floor`). Compared with the function-call benchmark,
  this shows the cost of name-based method dispatch.
- **Memory of an allocating loop** (x100,000 and x400,000, VM only; issue
  #223) -- every iteration makes an object, two arrays, a hash and a string,
  and keeps none of them. It prints time, collections, bytes allocated and
  peak heap, and asserts that 4x the iterations frees about 4x the bytes
  while the peak stays flat. On a Linux x86-64 laptop: 104 MiB allocated with
  an 8 MiB peak in about 140 ms, then 432 MiB with an 8 MiB peak in about
  560 ms. While writing this benchmark we found and fixed tombstones from
  pruning the weak string table, which made the longer run take a minute.

Until issue #209, the compiler couldn't compile `class` definitions, so
method calls on objects only ran on the tree-walker and the
function-call benchmark stood in for them.

## Bug found and fixed while building these benchmarks

Writing these surfaced two pre-existing VM bugs that had gone unnoticed
because no existing test exercised recursion, `if`, or `while` through the
full compiled pipeline:

1. **`compiler.zig`'s `compileDef`** registered a top-level function into
   `top_level_functions` (the table `compileCall` checks to emit a direct
   `push_const`/`call` instead of the unsupported `call_method` dynamic
   -dispatch path) only *after* compiling its body. A self-recursive
   function's call to itself was therefore always compiled *before* its own
   entry existed, so it fell through to `call_method` -- which has no
   `self` to dispatch on at top level, misresolving instantly to
   `error.InvalidOpcode`. Fixed by registering the function before
   compiling its body (the function's `bytecode_start` is already known at
   that point).
2. **`vm.zig`'s `run()`** main opcode switch was missing handlers for
   `sub`/`mul`/`div`/`mod`/`pow`, all comparisons, `and_op`/`or_op`/`not_op`,
   bitwise/shift ops, `negate`, `push_nil`/`push_true`/`push_false`, and
   `jump_if_false`/`jump_if_true` -- every one of them fell through to
   `error.InvalidOpcode` despite `compiler.zig` already compiling them.
   Existing VM e2e tests only exercised `add`, locals, and non-recursive
   calls, so this was never caught. Fixed by wiring each through the
   existing `Value` arithmetic/comparison methods (mirroring the pattern
   already used for `.add`), matching `eval.zig`'s semantics for booleans,
   comparisons, and short-circuit-free `and`/`or`. `mul`/`lshift` only cover
   the numeric paths -- the tree-walker's extra sugar for those two
   (string-repeat, array/string append) isn't replicated; see the doc
   comment atop `vm.zig`.

Without both fixes, none of the first three benchmarks -- or any Fola program
using recursion, `if`, or `while` -- could run on the VM at all.

## Results

Measured via `zig build bench -Doptimize=ReleaseFast` on the development
machine (native x86_64 Linux). Absolute numbers will vary by hardware; the
ratios are the meaningful part.

```
[benchmark] factorial(20) x100_000: tree-walker=16901846334ns vm=317186857ns, 53.29x faster
[benchmark] fibonacci(35): tree-walker=274395446748ns vm=5510598320ns, 49.79x faster
[benchmark] recursive function call x50_000: tree-walker=13616927278ns vm=255712482ns, 53.25x faster
[benchmark] recursive method call x50_000: tree-walker=16970244662ns vm=331571545ns, 51.18x faster
```

**Milestone met**: factorial(20) is ~53x faster in the VM than the
tree-walker, well past the 10x target. Method calls on objects run about 30% slower
than plain function calls in the VM (332ms vs. 256ms for the same
recursion), which is the cost of `call_method`'s cached lookup and the
ivar read.

These are **isolated runtime** results, not a claim that every Fola program
or complete `fola run` invocation is 50x faster. They exclude parsing,
translation and bytecode compilation. The separate `bench/*.fola` command-line
suite compares Fola with Ruby; it does not measure VM-versus-tree-walker
performance. Many Array, Hash, String, Range and Object methods still execute
through the tree-walker bridge even when the surrounding program runs on the
VM. The VM's clearest benefit today is reducing interpreter overhead in
compiled loops, arithmetic and recursive calls; bridge and compilation
overhead limit the benefit elsewhere.
