# Fola Architecture Overview

Fola is a Ruby-like language implemented in Zig. It does not write its own
parser: it reuses [Prism](https://github.com/ruby/prism) — the Ruby parser
maintained by the Ruby core team, written in C99 — through Zig's C
interoperability, and builds its own compiler pipeline on top of Prism's AST.

This document describes the target pipeline, what is implemented today, and
how the pieces fit together.

---

## Compiler pipeline

```
            +-------------------+
            |  Fola source file |
            |    (*.fola)       |
            +---------+---------+
                      |
                      v
+--------------------------------------------+
| 1. Prism parser          (C, vendored)     |
|    vendor/prism -> libprism.a              |
|    Produces a Prism AST (pm_node_t tree)   |
|    in a caller-owned arena, plus           |
|    error/warning diagnostics.              |
+---------+----------------------------------+
          |  src/compiler/prism.zig  (FFI bindings)
          v
+--------------------------------------------+
| 2. Fola translator       (Zig)             |
|    src/compiler/translator.zig             |
|    Walks the Prism AST and builds the      |
|    Fola AST (tagged-union nodes).          |
+---------+----------------------------------+
          |
          v
+--------------------------------------------+
| 3. Fola AST              (Zig)             |
|    src/compiler/ast.zig                    |
|    Simplified, typed tree; arena-allocated;|
|    carries source locations for errors.    |
+---------+----------------------------------+
          |
          v
+--------------------------------------------+
| 4. Type checker          (planned, opt-in) |
|    Gradual typing: annotations where you   |
|    want them, inference where you don't.   |
+---------+----------------------------------+
          |
          v
+--------------------------------------------+
| 5. Bytecode compiler     (implemented)     |
|    Lowers the Fola AST to a stack-based    |
|    instruction set (43 opcodes) plus a     |
|    constant pool, into a `Chunk`.          |
+---------+----------------------------------+
          |
          v
+--------------------------------------------+
| 6. VM / runtime          (planned)         |
|    Executes bytecode: mark-and-sweep GC,   |
|    inline caches, FFI hooks, threading.    |
|    Only a bare operand-stack primitive     |
|    exists so far (no dispatch loop yet).   |
+--------------------------------------------+
```

Stage 5 in more detail: Prism source text is parsed and translated (stages
1-3) into a Fola `ast.Node` tree, which `Compiler.compileProgram` (stage 5,
`src/compiler/compiler.zig`) walks to emit bytes into a `Chunk` — a bytecode
buffer (`chunk.code: []u8`) plus a deduplicated `ConstantPool`
(`src/vm/constant_pool.zig`) of interned literals and method names. Each
opcode's mnemonic and operand layout is defined once in
`src/vm/instructions.zig` and consumed both by the compiler (to emit) and by
`src/compiler/disassembler.zig` (to print `Chunk`s back out as human-readable
text, e.g. `0000 push_const 0 ; 1`) — there is no separate optimizer pass.
Stage 6 (the VM that actually executes a `Chunk`) has not been built yet;
today the pipeline's output is verified by disassembling it back to text
(see `src/compiler/e2e_test.zig` for source-text-to-disassembly-text tests).

### Stage status

| Stage | Module | Status |
|-------|--------|--------|
| 1. Prism parser | `vendor/prism` (C) | **Implemented** — compiled once into `libprism.a` |
| 1a. FFI bindings | `src/compiler/prism.zig` | **Implemented** — parse, diagnostics, node introspection; see [prism-bindings.md](prism-bindings.md) |
| 2. Translator | `src/compiler/translator.zig` | **Partial** — literals, variables, and control-flow structure translate; a handful of clauses (e.g. `rescue`/`ensure` details, `for` loop variables) are still simplified and fall back to `NoOp`/empty results. See [translation-pipeline.md](translation-pipeline.md) |
| 3. Fola AST | `src/compiler/ast.zig` | **Implemented** — full node set, arena wrapper, pretty-printer |
| 4. Type checker | `src/compiler/type_checker.zig` | Planned |
| 5. Bytecode compiler | `src/vm/instructions.zig` (ISA), `src/compiler/compiler.zig` (AST → bytecode), `src/vm/constant_pool.zig`, `src/compiler/disassembler.zig` | **Implemented** — literals, binary/unary operators, local variables, method calls without blocks, and `if`/`unless`/`while` control flow; `def`/`class_def`/ivars/globals/blocks compile to `error.UnsupportedNode` for now |
| 6. VM / runtime | `src/vm/stack.zig` (operand-stack primitive only) | Planned — no execution loop/dispatch yet |

---

## Why these design decisions

| Decision | Rationale |
|----------|-----------|
| Ruby-like syntax | Familiar, expressive, optimized for developer happiness |
| Zig as host | Zero-cost abstractions, explicit memory control, first-class C FFI, cross-compilation |
| Prism for parsing | Battle-tested, tracks Ruby's evolving grammar, maintained by the Ruby core team — Fola inherits correct Ruby syntax handling for free |
| Arena allocation for the AST | Parse trees are freed wholesale (`pm_arena_free` / `ArenaAllocator.deinit`); no per-node lifetime tracking, no GC pressure during compilation |
| Bytecode VM | Balance between compilation speed and runtime performance; a stack-based instruction set keeps the compiler simple |
| Optional gradual typing | Type annotations where you want them, inference where you don't |

---

## Memory model

Two arenas, two lifetimes — no individual node is ever freed:

```
  pm_arena_t (Prism, C)                    std.heap.ArenaAllocator (Zig)
  +------------------------------+         +------------------------------+
  | Prism AST nodes              |         | Fola AST nodes               |
  | (pm_node_t tree)             |  walk   | (ast.Node tagged unions)     |
  | created by pm_parse()        | ------->| created by translator        |
  +------------------------------+         +------------------------------+
  freed at once by:                        freed at once by:
  pm_arena_free(arena)                     arena_impl.deinit()
```

- The **Prism arena** owns every node of the Prism parse tree. It is created
  with `pm_arena_new()` before parsing and released with `pm_arena_free()`
  afterwards. There is intentionally no per-node destroy (the historical
  `pm_node_destroy()` API is a documented no-op in the binding layer).
- **Parser-internal memory** (including live diagnostics) is released by
  `pm_parser_free()`. Because diagnostics die with the parser, the binding
  layer *snapshots* them into caller-owned `Diagnostic` structs before the
  parser is freed — those snapshots use a plain Zig allocator and are freed
  with `freeDiagnostics()` / `ParseReport.deinit()`.
- The **Fola arena** owns the translated AST. `ast.AstArena` is a thin
  wrapper over `std.mem.Allocator` (usually an `ArenaAllocator`) that panics
  on OOM, since a compiler that cannot allocate cannot proceed anyway.
- The **source buffer** must outlive both arenas: Prism locations are byte
  offsets into it, and the translator slices names/literals directly out of
  it without copying.

---

## AST detail

The Fola AST (`src/compiler/ast.zig`) is a **tagged union** of pointers to
concrete node structs, each carrying a `Location` for source mapping:

```
ast.zig
┌──────────────────────────────────────────────────────────────────┐
│ Node = union(enum) {                 Arena allocated             │
│   integer_literal: *IntegerLiteralNode  ←──────────────────────┐ │
│   binary:          *BinaryNode         ←──────────────────────┐│ │
│   call:            *CallNode           ←──────────────────────┐││ │
│   if_node:         *IfNode             ←──────────────────────┐│││ │
│   ... (35+ variants)                                          ││││ │
│ }                                                             ││││ │
└────────────────────────────────────────────────────────────────┘││││
         ▲              ▲              ▲              ▲           ││││
         │              │              │              │           ││││
   IntegerLiteralNode  BinaryNode    CallNode       IfNode       ││││
   ┌──────────────┐  ┌──────────┐  ┌──────────┐  ┌──────────┐   ││││
   │ loc: Location│  │loc       │  │loc       │  │loc       │   ││││
   │ value: i64   │  │op: BinOp │  │receiver  │  │condition │   ││││
   └──────────────┘  │left: Node│  │method    │  │then_branch│   ││││
                     │right     │  │args      │  │else_branch│   ││││
                     └──────────┘  │block     │  └──────────┘   ││││
                                   └──────────┘                 ││││
                                                                ││││
   Ast (arena container)                         ┌──────────────┘│││
   ┌──────────────────────────────┐               │ All nodes live││
   │ arena: ArenaAllocator        │◄──────────────┤ in this arena ││
   │ root: ?Node                  │               └───────────────┘│
   └──────────────────────────────┘                                │
          ▲                                   ┌────────────────────┘
          │                                   │ Deinit frees
   AstArena (wrapper)                         │ everything at once
   ┌──────────────────────┐                   └─────────────────────
   │ create(T) -> *T      │
   │ alloc(T, n) -> []T   │
   │ OOM: panic           │
   └──────────────────────┘
```

Key design points:
- **`makeNode(arena, ConcreteNode{...})`** allocates the struct in the arena
  and wraps it in the appropriate `Node` variant via a compile-time switch.
- **Factory helpers** (`makeInteger`, `makeBinary`, etc.) provide a shorter
  path: `makeInteger(arena, 42)` vs `makeNode(arena, IntegerLiteralNode{...})`.
- **`Node` variants use pointers** (`*ConcreteNode`) so the tagged union
  is always a single machine word regardless of which variant is active.
- **Immutable after construction** — the AST is built, walked, and discarded;
  no node is ever mutated once allocated.

See [ast-overview.md](ast-overview.md) for the full node type hierarchy,
field reference, and traversal examples.

---

## Module map

```
fola/
├── build.zig                     # Build graph: libprism.a, fola module, CLI, tests
├── src/
│   ├── main.zig                  # CLI entry point: `fola parse`, `fola run`, `--version`
│   ├── root.zig                  # Library root; re-exports prism / ast / translator
│   └── compiler/
│       ├── prism.zig             # C bindings for Prism (FFI layer)
│       ├── ast.zig               # Fola AST node definitions + pretty-printer
│       ├── translator.zig        # Prism AST -> Fola AST
│       ├── type_checker.zig      # (planned)
│       ├── compiler.zig          # AST -> bytecode (Chunk, Compiler)
│       ├── disassembler.zig      # Chunk -> human-readable text
│       └── e2e_test.zig          # source text -> disassembly text tests
│   ├── vm/                       # VM core: instruction set, constants,
│   │                             # operand stack, runtime Value (execution
│   │                             # loop, GC, frames still planned)
│   │   ├── instructions.zig      # OpCode enum + operand layout (the ISA)
│   │   ├── constant_pool.zig     # ConstantPool (interned literals/names)
│   │   ├── stack.zig             # operand-stack primitive (no VM loop yet)
│   │   ├── value.zig             # runtime Value tagged union
│   │   └── eval.zig              # separate tree-walking interpreter (pre-existing, unrelated to the bytecode path)
│   ├── stdlib/                   # (planned) Zig-implemented stdlib pieces
│   ├── tools/                    # (planned) REPL, debugger, profiler
│   └── util/                     # (planned) string interner, error reporter
├── stdlib/                       # (planned) Fola-source stdlib: folaspec, folaweb, foladb, folacli
├── docs/                         # This documentation
└── vendor/
    └── prism/                    # Prism parser (git submodule, pinned)
```

### Bytecode instruction set (43 opcodes)

Defined in `src/vm/instructions.zig` (`OpCode` enum, 1-byte opcode + `u8`/`u16`
operands per instruction; see `operands()` for the per-opcode layout and
`mnemonic()` for debug string names):

- **Stack**: `push_const`, `push_local`, `push_global`, `push_self`, `push_nil`, `push_true`, `push_false`, `pop`, `dup`, `swap`
- **Arithmetic**: `add`, `sub`, `mul`, `div`, `mod`, `pow`, `negate`
- **Comparison**: `eq`, `neq`, `lt`, `gt`, `leq`, `geq`
- **Logical**: `and_op`, `or_op`, `not_op`
- **Bitwise**: `bit_and`, `bit_or`, `bit_xor`, `lshift`, `rshift`
- **Control flow**: `jump`, `jump_if_false`, `jump_if_true`, `return_op`
- **Variables**: `set_local`, `set_global`, `get_ivar`, `set_ivar`
- **Calls**: `call`, `call_method`, `yield_op`, `return_block`

---

## Build graph

`build.zig` compiles Prism's C sources **exactly once** into a static library
that every Zig consumer links, instead of recompiling C per module:

```
vendor/prism/src/*.c
        |
        v
  libprism.a  (static, C99, -DPRISM_EXPORT_SYMBOLS)
        |
        +-------------------+-------------------+
        |                   |                   |
        v                   v                   v
  fola module         fola CLI            test binaries
  (src/root.zig)      (src/main.zig)      (one per module, see below)
        |             zig-out/bin/fola
        v
  libfola.a (static, for native embedding)
```

- `zig build` — builds all three artifacts into `zig-out/`
- `zig build run` — builds and runs the CLI (args after `--` are forwarded)
- `zig build test` — runs one test binary per module in parallel, including
  the library and CLI modules, `prism.zig`, `ast.zig`, `translator.zig`, the
  `vm/` modules (`value`, `env`, `eval`, `array`, `hash`, `string`,
  `instructions`, `constant_pool`, `stack`), `compiler.zig`,
  `disassembler.zig`, and `e2e_test.zig` (see `build.zig` for the full,
  authoritative list)

---

## Toolchain layers (target state)

```
+-------------------------------------------------------------+
|                    Fola Toolchain                           |
+-------------------------------------------------------------+
|  folac (compiler)  |  fola (interpreter/VM)  |  fola-test   |
+-------------------------------------------------------------+
|                    Standard Library                         |
|  Core | Collections | IO | Net | Crypto | JSON | Regex      |
+-------------------------------------------------------------+
|                    Runtime / VM                             |
|  GC | JIT | FFI | Threading | Error Handling                |
+-------------------------------------------------------------+
|                    Compiler Pipeline                        |
|  Prism Parser -> Fola AST -> Type Checker -> Bytecode -> VM |
+-------------------------------------------------------------+
```

See [`fola_plan.md`](../fola_plan.md) for the week-by-week roadmap to get
there.
