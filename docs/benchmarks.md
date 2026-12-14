# VM vs. tree-walker benchmarks

The in-process suite compares bytecode execution with tree-walking
evaluation. The [separate CLI suite](../bench/README.md) includes startup
and compares Fola with Ruby. See the [roadmap](../Fola_roadmap.md#benchmark-protocol)
for the proposed baseline.

## Methodology

The timing comparisons in `src/vm/bench_e2e.zig` follow these steps.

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
6. Checks a minimum speedup of 2× for the four recursion workloads and
   1× for the object, block and string/array workloads. The long-running
   allocation test checks memory separately.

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
- **Objects, blocks and collections** cover 200,000 calls to `Point#add`,
  200 passes of `map`, `select` and `reduce` over 1,000 items, and 20,000
  iterations of string and array construction.
- **Memory of an allocating loop** (x100,000 and x400,000, VM only; issue
  #223) -- every iteration makes an object, two arrays, a hash and a string,
  and keeps none of them. It prints time, collections, bytes allocated and
  peak heap, and asserts that 4x the iterations frees about 4x the bytes
  while the peak stays flat. On a Linux x86-64 laptop: 104 MiB allocated with
  an 8 MiB peak in about 140 ms, then 432 MiB with an 8 MiB peak in about
  560 ms. While writing this benchmark we found and fixed tombstones from
  pruning the weak string table, which made the longer run take a minute.

## Historical recursion results

Measured via `zig build bench -Doptimize=ReleaseFast` on the development
machine (native x86_64 Linux). Absolute numbers will vary by hardware; the
ratios are the meaningful part.

```
[benchmark] factorial(20) x100_000: tree-walker=16901846334ns vm=317186857ns, 53.29x faster
[benchmark] fibonacci(35): tree-walker=274395446748ns vm=5510598320ns, 49.79x faster
[benchmark] recursive function call x50_000: tree-walker=13616927278ns vm=255712482ns, 53.25x faster
[benchmark] recursive method call x50_000: tree-walker=16970244662ns vm=331571545ns, 51.18x faster
```

In this run, the factorial benchmark took about 53 times as long on the
tree walker as on the VM. The table covers recursion only.

These are **isolated runtime** results, not a claim that every Fola program
or complete `fola run` invocation is 50x faster. They exclude parsing,
translation and bytecode compilation. The separate `bench/*.fola` command-line
suite compares Fola with Ruby; it does not measure VM-versus-tree-walker
performance. Many Array, Hash, String, Range and Object methods still execute
through the tree-walker bridge even when the surrounding program runs on the
VM. The VM's clearest benefit today is reducing interpreter overhead in
compiled loops, arithmetic and recursive calls; bridge and compilation
overhead limit the benefit elsewhere.
