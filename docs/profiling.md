# Profiling

`require 'profile'` loads `Profile`, the built-in CPU and memory profiler. It
needs no build flags or external tools, and works in every runtime: `fola run`,
the WASI module and the browser.

`fola run --profile` selects the tree walker even when combined with `--vm`.
Its timings describe evaluator execution. To profile a whole program, run

```sh
fola run --profile app.fola                 # text report on stderr
fola run --profile=profile.html app.fola    # HTML report with a flame graph
fola run --profile=app.folded app.fola      # collapsed stacks for flame graph tools
```

The extension picks the format: `.html`/`.htm` for the HTML report,
`.folded`, `.collapsed` or `.stacks` for collapsed stacks, and anything else
for the text report. The report is written however the program ends,
including when it raises. While `--profile` is on, `Profile.start` in the
program returns `false`, since a profile is already running.

Or profile just part of a program:

```ruby
require 'profile'

Profile.start
# ... code to profile ...
Profile.stop
Profile.print_report
```

```text
Fola profile: 398.47 ms, 363 samples (1.000 ms interval)

CPU (by self time)
    %self    self ms   total ms     calls  samples  function
    72.6%    289.462    289.462     21891      275  Object#fib
    15.7%     62.456     97.059      2000       54  block (demo.fola:19)
     8.7%     34.636     34.636      2001       34  Point#initialize
     1.8%      7.258    105.157         1        0  Object#build_points
     1.0%      3.846    398.465         1        0  <main>
     0.2%      0.807      0.840         1        0  Point.origin

Hotspots (>= 5.0% of the time in their own code)
   1. Object#fib: 72.6% self (289.462 ms in 21891 calls), on top in 75.8% of samples
   2. block (demo.fola:19): 15.7% self (62.456 ms in 2000 calls), on top in 14.9% of samples
   3. Point#initialize: 8.7% self (34.636 ms in 2001 calls), on top in 9.4% of samples

Hottest stacks (by samples)
    16.5%       60  <main>;Object#fib;Object#fib;Object#fib;...;Object#fib
    14.9%       54  <main>;Object#build_points;block (demo.fola:19)
    14.0%       51  <main>;Object#fib;Object#fib;Object#fib;...;Object#fib
    13.8%       50  <main>;Object#fib;Object#fib;Object#fib;...;Object#fib
    11.6%       42  <main>;Object#fib;Object#fib;Object#fib;...;Object#fib
  ... 9 more (Profile.flamegraph has them all)

Allocations: 29924 (29.5 MiB)
   %bytes        bytes    allocs  function
    81.1%     25043304     21891  Object#fib
     9.7%      2993496      4002  Point#initialize
     9.2%      2839832      4013  block (demo.fola:19)
     0.0%         3296        13  <main>
     0.0%         1560         3  Point.origin
     0.0%         1168         2  Object#build_points

Objects allocated (by type)
      count        bytes  type (created most by)
       2001       384192  Point (block (demo.fola:19): 2000)
          1           24  Array (Object#build_points: 1)
```

(The recursive `fib` stacks are abbreviated with `...` here.)

## API

| Method | Does |
| --- | --- |
| `Profile.start(interval: 0.001)` | Start profiling the calling thread, discarding the last results. `interval` is the sampling period in seconds (default 1 ms). Returns `false` if a profile is already running. |
| `Profile.stop` | Stop, keeping the results. Returns whether a profile was running. |
| `Profile.profile(interval:) { ... }` | Profile a block. Stops however the block ends, and returns the block's value. |
| `Profile.print_report(format: :text, limit: 20, threshold: 0.05)` | Print the report to stdout, `limit` rows per table. |
| `Profile.report(format: :text, limit: 20, threshold: 0.05)` | The same report, as a String. `format` is `:text`, `:html` or `:collapsed`. |
| `Profile.save(path, format:, limit:, threshold:)` | Write the report to `path`, in the format its extension names unless `format:` is given (see above). Returns `path`. |
| `Profile.hotspots(limit: 10, threshold: 0.05)` | The hotspots (below) as an Array of Hashes, or `nil` before the first `start`. |
| `Profile.flamegraph` | The collapsed stacks (below) as a String, or `nil` before the first `start`. |
| `Profile.result` | The raw data as a Hash (below), or `nil` before the first `start`. |
| `Profile.running?` | Whether a profile is running. |
| `Profile.reset` | Stop and discard the results. |

A report taken while the profile is still running covers the time up to now.
It is marked `[still running]`.

### `Profile.result`

```ruby
{
  running: false,
  elapsed_ms: 398.5,
  interval_ms: 1.0,
  samples: 363,
  functions: [
    { name: "Object#fib", calls: 21891, self_ms: 289.5, total_ms: 289.5,
      self_samples: 275, total_samples: 275,
      allocations: 21891, allocated_bytes: 25043304 },
    # ...
  ],
  allocations: { count: 29924, bytes: 30881896 },
  objects: { "Point" => 2001, "Array" => 1 },
  types: { "Point" => { count: 2001, bytes: 384192 }, "Array" => { count: 1, bytes: 24 } },
  stacks: { "<main>;Object#build_points;block (demo.fola:19)" => 54, ... }
}
```

`stacks` holds *collapsed stacks*: each sampled call stack, root first and
joined with `;`, with the number of samples that saw it. `objects` counts
instances by type, and `types` adds their bytes.

## Hotspots

A *hotspot* is a function that spends at least `threshold` (default 5%) of
the profile's elapsed time in its own code, not counting the Fola methods and
blocks it calls. Hotspots are ranked by that self time, which is measured
exactly, so they're found even in profiles too short to take samples. Where
there are samples, the report also gives how often each hotspot was on top
of the stack.

```ruby
Profile.hotspots(limit: 3)
# => [{ name: "Object#fib", self_percent: 72.6, self_ms: 289.5, total_ms: 289.5,
#       calls: 21891, self_samples: 275, total_samples: 275 }, ...]
```

The text report also lists the *hottest stacks*: the call paths sampled most
often. They show which caller a hot function was busy for.

## Flame graphs

The HTML report (`fola run --profile=profile.html`,
`Profile.save("profile.html")` or `Profile.report(format: :html)`) is a
single file with no external dependencies. It holds the hotspots, a flame
graph of the samples, and the CPU, allocation and type tables. In the flame
graph each box is a function, as wide as its share of the samples, with the
functions it called stacked on top of it. Hover a box for its full name and
sample count.

For other tools, `Profile.flamegraph` (or a `.folded` file) gives the
collapsed stacks, one per line, sorted:

```text
<main>;Object#build_points;block (demo.fola:19) 56
<main>;Object#build_points;block (demo.fola:19);Point#initialize 38
<main>;Object#fib;Object#fib;Object#fib 1
<main>;Object#fib;Object#fib;Object#fib;Object#fib;Object#fib;Object#fib 1
...
```

This is the input format of [`flamegraph.pl`](https://github.com/brendangregg/FlameGraph),
[inferno](https://github.com/jonhoo/inferno) and
[speedscope](https://www.speedscope.app/):

```sh
fola run --profile=app.folded app.fola
flamegraph.pl app.folded > app.svg
```

A `;` inside a frame's name (which can only come from a file name) is written
as `,`, since `;` separates frames.

## What is measured

**Calls and time.** Every call of a method or block written in Fola is a
frame. Each frame records:

- `calls`: how many times it ran.
- `self`: time in its own code, not counting the Fola methods and blocks it
  called.
- `total`: time including its callees. For a recursive method this counts the
  outermost call only, so the time isn't counted twice.

Methods are labelled `Class#method` and singleton methods `Class.method`.
Top-level methods are `Object#name`, as in Ruby. Blocks are labelled
`block (file:line)`, where `line` is the line of the block's first statement.
`<main>` is the code outside any profiled frame, including the method
`Profile.start` was called from.

Builtin methods (`Array#each`, `String#+`, `puts`, ...) aren't frames: their
time and allocations count towards the Fola code that called them.

**Samples.** Each time the sampling interval elapses, the profiler records
the current call stack. A function's samples on top of the stack (its
*hotspot* share) estimate where time goes. Its samples anywhere on the stack
(`total_samples`) estimate the time spent inside it. The interpreter checks
the clock every 64 evaluated nodes, so the effective interval is never
shorter than that much work.

**Allocations.** Every allocation the runtime heap makes is counted, and its
bytes are attributed to the frame on top of the stack. This includes the
interpreter's own bookkeeping for calls (each method call allocates a scope),
which shows what a function costs the heap. Under the collecting heap these
are bytes requested, not bytes still live: freed memory is not subtracted.

**Objects by type.** Instances created while profiling, by class: instances
of Fola classes (`Class.new`, `dup`, `allocate`) and builtin objects, plus
every `Array` and `Hash` the runtime creates. Each type records how many were
created, their bytes, and which function created the most of them. The bytes
are the instances' own (shallow) size: the elements, instance variables and
strings they go on to hold are allocations of whichever function adds them,
and appear in the allocations table. Strings and numbers aren't counted
here. Their bytes appear under allocations.

## Notes

- Only the thread that called `Profile.start` is profiled. Calls on other
  threads aren't recorded.
- Profiling costs time: each profiled call reads the clock twice. Compare
  runs against each other, not against unprofiled runs. When no profile is
  running, the hooks cost one check of a flag.
- The profiler's tables live outside the runtime heap, so they never show
  up in their own allocation counts.
- The implementation is `src/vm/profiler.zig`. The `Profile` module is in
  `src/vm/eval.zig`.
