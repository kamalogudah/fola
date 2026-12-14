# Memory Strategy: Arena vs Individual Allocation

Fola uses **arena allocation** (also called region-based allocation) for all
compiler-internal AST data. This document explains why, how it works in
practice, and the trade-offs compared to per-node allocation.

---

## Quick summary

| Property | Arena allocation | Individual allocation |
|----------|-----------------|---------------------|
| Allocation pattern | Bulk from arena | `malloc` per node |
| Free pattern | One `deinit` frees everything | Must free each node individually |
| Per-node overhead | None (bump-pointer or slab) | 8–16 bytes per allocation |
| Cache locality | High (nodes are contiguous) | Low (spread across heap) |
| Memory waste | Freed only when arena is reset | Freed immediately on `free` |
| Thread safety | Per-arena lock | Per-allocator lock |
| Complexity | Low | High (lifetime tracking, cycles) |

For a compiler pipeline where the entire AST is built, walked once or twice,
then discarded, arena allocation is the right trade-off.

---

## Two-arena architecture

```
Parse phase                              Translate phase
+-----------------------------+          +-----------------------------+
| Prism (C) arena             |          | Fola (Zig) arena            |
|                             |          |                             |
|  pm_arena_new()             |          |  Ast.init(gpa)              |
|  pm_parse(arena, source)    |  walk   |  translator.translate(...)   |
|  -> pm_node_t* tree         | ------> |  -> ast.Node tree            |
|                             |          |                             |
|  pm_arena_free(arena)       |          |  ast.deinit()               |
+-----------------------------+          +-----------------------------+
```

### Prism arena (`pm_arena_t`)

- Created via `pm_arena_new()` — a C `malloc`-backed arena.
- Owns the raw parse tree (`pm_node_t` hierarchy).
- Freed entirely by `pm_arena_free()` — no per-node destroy.
- Lives only as long as the translation step needs it.

### Fola arena (`std.heap.ArenaAllocator`)

- Created via `Ast.init(backing_allocator)`.
- Owns the translated Fola AST (`ast.Node` tagged unions).
- Freed entirely by `ast.deinit()` — no per-node free needed.
- Backed by `std.testing.allocator` in tests (leak detection) or any
  `std.mem.Allocator` in production.

### Source buffer

The source text must outlive **both** arenas because:
- Prism locations are byte offsets into the source.
- The Fola translator slices names and string literals directly from the
  source without copying (zero-copy).

Typical lifecycle:
```zig
const source = try cwd.readFileAlloc(io, path, gpa, .limited(10 MB));
defer gpa.free(source);

const prism_arena = pm_arena_new();
defer pm_arena_free(prism_arena);

var fola_ast = Ast.init(gpa);
defer fola_ast.deinit();

const prism_root = prism.parse(prism_arena, source);
var ctx = translator.Context.init(&fola_ast, source);
const translated = translator.translate(&ctx, prism_root);
// source and both arenas are alive; use translated AST
```

---

## Why arena allocation for compiler ASTs

### 1. Lifetime is known at construction time

Every AST is built during a single compilation pass and discarded before the
next source file is processed. There is no scenario where individual nodes
outlive the tree. Arena allocation matches this lifecycle exactly.

### 2. No per-node overhead

Zig's `ArenaAllocator` uses a linked list of fixed-size buffers (or
bump-allocates within each buffer). There is no per-allocation metadata
header beyond what the backing allocator imposes. Individual allocation
with `gpa.alloc()` would add 8–16 bytes of internal fragmentation per
node — significant for trees with 10 000+ nodes.

### 3. Cache locality

Nodes allocated in sequence from an arena land in contiguous memory.
Walking the AST (the most common operation) hits the cache. Individual
allocations from a general-purpose allocator scatter nodes across the
heap, increasing cache misses.

### 4. Simplicity

No destructors, no `deinit` per node, no reference counting, no GC for AST
memory. The code that builds the tree never worries about who frees what:
the arena owns it all.

### 5. Deterministic cleanup

Arena `deinit` runs in O(n) where n is the number of buffers, not the
number of nodes. Freeing 100 000 individual nodes would require 100 000
calls to `free`; freeing the arena requires a handful (one per buffer
page, typically < 100).

---

## OOM policy

The `AstArena.create()` and `AstArena.alloc()` helpers **panic on OOM**:

```zig
pub fn create(self: AstArena, comptime T: type) *T {
    return self.allocator.create(T) catch @panic("OOM allocating AST node");
}
```

Rationale: a compiler that cannot allocate memory for its AST cannot
proceed. There is no sensible recovery path — no input is "too large"
for a 10 000-node tree to be considered a resource-exhaustion attack.
The panic produces a clear stack trace pointing to the allocation site.

If graceful OOM handling were needed (e.g. an IDE plugin that must not
crash), callers would use `AstArena` with a fallible allocator and handle
the error at the callsite instead of going through the factory helpers.

---

## Trade-offs and when individual allocation wins

Arena allocation is not always the right answer:

| Scenario | Prefer |
|----------|--------|
| Compiler AST (build → walk → discard) | **Arena** |
| Long-lived data that lives across compilations | Individual |
| Data where individual nodes are freed at different times | Individual |
| Small trees (< 100 nodes) | Either; difference is negligible |
| Embedded / memory-constrained | Arena (less fragmentation) |
| Object graph with cycles | Arena (no cycle-detection GC needed) |
| Interactive editing (incremental re-parse) | Arena (reset per edit) |

---

## Empirical measurements

Collected by `profile_*` tests in `src/compiler/ast.zig` using
`ArenaAllocator.queryCapacity()`:

| Test | Nodes | Memory | Per-node avg |
|------|-------|--------|-------------|
| 10 000 homogeneous nodes | 10 000 | ~300 KB | ~30 B |
| 10 000 mixed nodes (slices, control flow) | ~10 000 | ~500 KB | ~50 B |

The variance arises because some node types (`CallNode`, `DefNode`) carry
slices (`[]Node`, `[]ParameterNode`) that allocate separate backing
storage in the same arena.

All tests pass with **zero leaks** verified by `std.testing.allocator`'s
internal leak detector, which tracks every allocation and asserts all
are freed at test completion.

---

## Runtime values: the collecting heap

Everything above is about the compiler, whose data has a known lifetime.
Runtime values don't: a string, array or object lives for as long as the
program can still reach it. `fola run` therefore evaluates on
`src/vm/gc_heap.zig`, a conservative mark-and-sweep heap behind an ordinary
`std.mem.Allocator`.

- The evaluator allocates and frees as with any allocator; values it never
  frees explicitly (the old string after `s = s + "x"`, an object nothing
  references any more) are reclaimed by collection.
- Collection marks every block that an aligned word on the native stack (or
  in a callee-saved register, or in a marked block) points into, interior
  pointers included, then frees the rest. A word that merely looks like a
  pointer keeps its block alive: that costs memory, never correctness.
- A collection runs once the heap reaches 8 MiB, or twice what the previous
  collection left, whichever is larger.
- The root scope's object registry lives outside the heap, so it doesn't keep
  objects alive; it drops what each collection frees.
- Collection is turned off for the rest of the run once a script starts a
  `Thread`, `Fiber` or actor, or loads an FFI library or native extension,
  because other thread stacks and C code may then hold pointers the collector
  can't scan. Such scripts keep running on the heap without collection.
- Global or threadlocal Zig state must not hold the only reference to heap
  memory (the collector scans neither), or must be registered with
  `Heap.addRoot`.

Environment variables (read by `fola run`):

| Variable | Effect |
|---|---|
| `FOLA_GC=0` | Tree walker only. Use the system allocator instead; nothing is reclaimed until exit |
| `FOLA_GC_STATS=1` | Tree walker only. Print collections, bytes freed, peak heap size and pause time on exit |
| `FOLA_GC_STRESS=N` | Collect every `N` allocations, to expose values the collector misses |

`FOLA_GC_STRESS` also makes the `evalPrinted` end-to-end tests in
`src/root.zig` run on a collecting heap:

```bash
FOLA_GC_STRESS=20 zig build test
```

The REPL and `fola spec` still use their own allocators.

---

## Related documentation

- [Architecture overview](architecture.md) — how the two arenas fit into
  the compiler pipeline.
- `src/compiler/ast.zig` — AST node definitions, `Ast` arena wrapper,
  and factory API.
- `src/compiler/prism.zig` — Prism C arena bindings and OOM-safe
  diagnostic snapshotting.
