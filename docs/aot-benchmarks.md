# AOT optimization benchmarks

This benchmark plan targets the supported AOT subset. It records build cost,
generated Zig size, executable size, and process runtime independently; do not
combine them into one score. The tree-walker and VM are reference execution
engines, while the AOT executable is measured as a fresh process.

## Workloads

Keep the same source fixtures for all engines and verify output and exit status
before recording a timing:

| Workload | What it measures |
| --- | --- |
| Integer loop | Arithmetic and loop lowering |
| Recursive calls | Call overhead (add once AOT supports functions) |
| Collection-heavy | Allocation and collection operations (add once supported) |
| Empty program / trivial output | Process startup and minimum executable footprint |

The current AOT subset supports integer loops and output, but not functions or
collections. Those rows are intentionally deferred until the feature baseline
supports them; unsupported workloads must not be replaced by unlike programs.

## Measurement procedure

Use a ReleaseFast build and record the Fola revision, Zig version, OS/CPU, and
optimization settings. For every fixture:

1. Build with `fola build --aot --release --emit-zig /tmp/<name>.zig <name>.fola -o /tmp/<name>`.
2. Measure compilation wall time separately from execution. Repeat at least
   five times and report the median; do not include fixture creation or engine
   startup in the compile measurement.
3. Record generated source bytes (`wc -c /tmp/<name>.zig`) and executable
   bytes (`wc -c /tmp/<name>`). Report stripped status consistently.
4. Run the executable repeatedly with output redirected to a file and report
   median wall time. Measure the interpreter and VM with the same fixture and
   output handling, after checking stdout, stderr, and exit status for parity.
5. Keep cold startup as its own measurement: launch a trivial executable for
   each sample, including process creation and exit, and subtract no guessed
   fixed overhead.

For numeric workloads, report both end-to-end process time and (where the
existing VM benchmark harness can isolate it) engine-only runtime. They answer
different questions. Never mix compiler time into runtime or compare an
isolated VM call with AOT process startup.

## Baseline status

No AOT baseline is recorded yet. The AOT parity suite and its supported
feature baseline must be established before representative cross-engine
numbers can be published. The existing `docs/benchmarks.md` numbers compare the
VM with the tree-walker only and are not an AOT baseline. Record measured
results here, with the machine and revision, before applying further
optimizations. In particular, recursion and collection results remain pending
until those constructs are supported and parity-tested in AOT.

## Optimization currently enabled

The backend folds literal-only integer addition, subtraction, multiplication,
and negation when checked arithmetic proves the result fits in `i64`. It also
removes an `if` branch or `while` loop only for a literal `true`/`false`
condition. Calls, mutable locals, divisions, modulo, comparisons, and
overflowing expressions are not speculatively simplified. This is deliberately
conservative until broader semantic analysis and AOT parity coverage exist.
