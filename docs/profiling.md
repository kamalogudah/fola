# Profiling

`require 'profile'` loads `Profile`, the built-in CPU and memory profiler. It
needs no build flags or external tools, and works in every runtime: `fola run`,
the WASI module and the browser.

```ruby
require 'profile'

Profile.start
# ... code to profile ...
Profile.stop
Profile.print_report
```

```text
Fola profile: 138.52 ms, 135 samples (1.000 ms interval)

CPU (by self time)
    %self    self ms   total ms     calls  samples  function
    81.6%    113.027    113.027     21891      110  Object#fib
    10.7%     14.866     23.825      2000       16  block (demo.fola:21)
     6.5%      8.966      8.966      2001        9  Point#initialize
     1.1%      1.489     25.314         1        0  Object#build_points
     0.1%      0.163    138.519         1        0  <main>
     0.0%      0.009      0.015         1        0  Point.origin

Hotspots (by samples on top of the stack)
    81.5%      110  Object#fib (81.5% on stack)
    11.9%       16  block (demo.fola:21) (18.5% on stack)
     6.7%        9  Point#initialize (6.7% on stack)

Allocations: 29911 (29.4 MiB)
   %bytes        bytes    allocs  function
    81.1%     25043304     21891  Object#fib
     9.7%      2993496      4002  Point#initialize
     9.2%      2840056      4014  block (demo.fola:21)
     0.0%         1336         2  Point.origin
     0.0%         1168         2  Object#build_points

Objects allocated (by class)
       2001  Point
          1  Array
```

## API

| Method | Does |
| --- | --- |
| `Profile.start(interval: 0.001)` | Start profiling the calling thread, discarding the last results. `interval` is the sampling period in seconds (default 1 ms). Returns `false` if a profile is already running. |
| `Profile.stop` | Stop, keeping the results. Returns whether a profile was running. |
| `Profile.profile(interval:) { ... }` | Profile a block. Stops however the block ends, and returns the block's value. |
| `Profile.print_report(limit: 20)` | Print the report to stdout, `limit` rows per table. |
| `Profile.report(limit: 20)` | The same report, as a String. |
| `Profile.result` | The raw data as a Hash (below), or `nil` before the first `start`. |
| `Profile.running?` | Whether a profile is running. |
| `Profile.reset` | Stop and discard the results. |

A report taken while the profile is still running covers the time up to now.
It is marked `[still running]`.

### `Profile.result`

```ruby
{
  running: false,
  elapsed_ms: 138.5,
  interval_ms: 1.0,
  samples: 135,
  functions: [
    { name: "Object#fib", calls: 21891, self_ms: 113.0, total_ms: 113.0,
      self_samples: 110, total_samples: 110,
      allocations: 21891, allocated_bytes: 25043304 },
    # ...
  ],
  allocations: { count: 29911, bytes: 30834560 },
  objects: { "Point" => 2001, "Array" => 1 },
  stacks: { "<main>;Object#fib;Object#fib" => 12, ... }
}
```

`stacks` holds *collapsed stacks*: each sampled call stack, root first and
joined with `;`, with the number of samples that saw it. This is the input
format of flame graph tools such as `flamegraph.pl`.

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

**Objects.** Instances created while profiling, by class: instances of Fola
classes (`Class.new`, `dup`, `allocate`) and builtin objects, plus every
`Array` and `Hash` the runtime creates. Strings and numbers aren't counted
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
