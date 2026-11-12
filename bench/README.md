# Fola vs Ruby benchmarks

Small programs that run unchanged under both `fola run` and `ruby`, used to
compare Fola's tree-walking runtime against CRuby.

For the in-process VM-vs-tree-walker benchmarks, see `zig build bench`
(`src/vm/bench_e2e.zig`).

## Running

```bash
zig build -Doptimize=ReleaseFast   # Debug builds are roughly 10x slower
bench/run.sh                       # all benchmarks, best of 3
bench/run.sh -y -m                 # also Ruby --yjit and Fola peak memory
bench/run.sh -n 5 fib loop         # selected benchmarks, best of 5
bench/run.sh -f path/to/fola       # use another Fola binary
```

Before timing a benchmark, `run.sh` checks that Fola prints the same final line
as Ruby. If the outputs differ, it reports `MISMATCH` instead of a time and
exits with a nonzero status.

Ruby takes about 120 ms to start, compared with a few ms for Fola. With these
input sizes, startup is a large share of Ruby's time. To compare compute speed,
subtract the startup times printed in the first line, or scale up the constants
in the scripts.

## Benchmarks

| Script | Exercises |
|---|---|
| `fib.fola` | Recursive method calls, integer arithmetic (`fib(27)`) |
| `loop.fola` | Tight `while` loop, locals, arithmetic (3M iterations) |
| `sieve.fola` | Array indexing, nested loops (primes up to 300k) |
| `hash.fola` | Hash insert and lookup with integer keys (200k) |
| `strcat.fola` | String concatenation (20k appends) |
| `objects.fola` | `Class.new`, instance variables, method dispatch (300k) |
| `blocks.fola` | `map` / `select` / `reduce` chain over 200k elements |

Some scripts avoid features Fola does not support yet. Each script marks these
workarounds with a `NOTE:` comment:

- `Array.new(n, value)` and `Range#to_a`: arrays are built with `<<`.
- `String#<<` does not mutate the receiver: `strcat` uses `s = s + "ab"`.

## Results (2026-11-01)

ReleaseFast build, Ruby 4.0.0, Linux x86_64, best of 5. The machine was
under load (load average about 4), so treat differences under about 10% as
noise.

| bench | ruby ms | yjit ms | fola ms | fola/ruby | fola peak RSS |
|---|---|---|---|---|---|
| blocks | 190 | 173 | 217 | 1.1x | 19 MB |
| fib | 151 | 121 | 317 | 2.1x | 5 MB |
| hash | 195 | 195 | 341 | 1.7x | 25 MB |
| loop | 244 | 248 | 1178 | 4.8x | 4 MB |
| objects | 218 | 173 | 755 | 3.5x | 14 MB |
| sieve | 187 | 181 | 533 | 2.9x | 16 MB |
| strcat | 261 | 263 | 365 | 1.4x | 23 MB |

These include Ruby's startup time of about 110 ms. With larger inputs, where
startup no longer matters, the gap is wider:

| input | ruby | ruby+yjit | fola | fola peak RSS |
|---|---|---|---|---|
| `fib(32)` | 0.64 s | 0.18 s | 3.48 s (5.4x) | 5 MB |
| loop, 30M iterations | 1.60 s | 1.49 s | 12.06 s (7.5x) | 4 MB |
| objects, 3M | 1.24 s | 0.74 s | 7.71 s (6.2x) | 15 MB |

Before these changes, the same inputs took 4.68 s, 14.15 s and 31.38 s, and
the objects run peaked at 9 GB. The tree walker's per-node overhead (about
30 ns) is now the main cost.

### Before this round of changes

| bench | fola ms | fola peak RSS |
|---|---|---|
| blocks | 254 | 17 MB |
| fib | 435 | 4 MB |
| hash | 387 | 38 MB |
| loop | 1536 | 3 MB |
| objects | 2541 | 891 MB |
| sieve | 559 | 15 MB |
| strcat | 335 | 385 MB |

Memory used to grow with every object or string allocated (3M `Point.new`
calls peaked at 9 GB). `fola run` now reclaims unreachable values; see
"Runtime values: the collecting heap" in `docs/memory-strategy.md`. To
compare with the collector off, run:

```bash
FOLA_GC=0 bench/run.sh -f path/to/fola -m
```
