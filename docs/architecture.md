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
| 5. Bytecode compiler     (partial)         |
|    Lowers a subset of the Fola AST to a    |
|    stack-based instruction set (67         |
|    opcodes) plus a constant pool, into a   |
|    `Chunk`.                                |
+---------+----------------------------------+
          |
          v
+--------------------------------------------+
| 6. VM / runtime          (partial)         |
|    Executes a `Chunk`: switch dispatch,    |
|    call frames, inline caches, class       |
|    dispatch, blocks, exception handlers,   |
|    GC. Default engine for `fola run`.      |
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
Stage 6 (`src/vm/vm.zig`) executes a `Chunk` with a `switch`-dispatched
loop over an operand stack (`stack.zig`) and call frames (`frame.zig`). It
handles every opcode, including class-based method dispatch (superclass
chain, included modules, singleton methods, `method_missing`,
per-call-site inline caches), blocks and `yield`, and
`raise`/`rescue`/`ensure`/`retry` via a handler stack. The compiler emits
classes, modules, ivars and method calls (classes and methods are created at
run time by `define_class`/`define_module`/`define_method`), blocks (a
`.closure` constant passed to the call; the callee's frame records which
frame wrote the block, and the block reaches that frame's locals with
`push_upvalue`/`set_upvalue`), and `begin`/`rescue` (one catch-all handler
whose body tests each clause's classes with `match_exception`). A failure
the VM detects itself comes out of the failing instruction as a Zig error,
which `execute` raises as the Ruby exception `exceptions.zig` names for it,
with a specific message where the VM knew more (`VM.fail`). The compiler
records the source line of every instruction in the chunk's line table
(`Chunk.lines`, one entry per run of same-line code), and each call frame
records the call that started it, so a raised exception's backtrace,
`caller` and `caller_locations` list `file:line:in `method'` entries the
way the tree-walker does. Each scope
reserves its locals' stack slots when it starts, so unwinding to a handler
never discards a local. Compiler output is checked by disassembly
(`src/compiler/e2e_test.zig`) and by running it end to end on the VM
(`src/vm/vm_e2e_test.zig`). `fola run` runs a program on the VM by default and
falls back to the tree-walking evaluator (`src/vm/eval.zig`) for what the
compiler can't handle yet and for `--profile`; `--vm` and `--tree-walker`
pick an engine explicitly (see `src/main.zig`).

### Stage status

| Stage | Module | Status |
|-------|--------|--------|
| 1. Prism parser | `vendor/prism` (C) | **Implemented** — compiled once into `libprism.a` |
| 1a. FFI bindings | `src/compiler/prism.zig` | **Implemented** — parse, diagnostics, node introspection; see [prism-bindings.md](prism-bindings.md) |
| 2. Translator | `src/compiler/translator.zig` | **Partial** — literals, variables, and control-flow structure translate; a handful of clauses (e.g. `rescue`/`ensure` details, `for` loop variables) are still simplified and fall back to `NoOp`/empty results. See [translation-pipeline.md](translation-pipeline.md) |
| 3. Fola AST | `src/compiler/ast.zig` | **Implemented** — full node set, arena wrapper, pretty-printer |
| 4. Type checker | `src/compiler/type_checker.zig` | **Partial** — checker exists; no source syntax for annotations yet |
| 5. Bytecode compiler | `src/vm/instructions.zig` (ISA), `src/compiler/compiler.zig` (AST → bytecode), `src/vm/constant_pool.zig`, `src/compiler/disassembler.zig` | **Partial** — literals, binary/unary operators, `&&`/`\|\|`, array and hash literals, local variables, method calls, blocks with positional params (closing over enclosing locals), `yield`, `block_given?`, `if`/`unless`/`while`, `def` with every parameter kind (optionals, `*rest`, posts, keywords, `**kwrest`, `&block`; bound by `src/vm/args.zig`, shared with the tree-walker) and `return`, `class`/`module` (superclass, `include`, `def self.`), ivars, globals, `self`, constants (`MAX = 10`, `Foo::Bar`, nested in classes and modules), class variables, `Foo.new(...)` with `initialize`, `raise`, `begin`/`rescue`/`else`/`ensure`/`retry`, `case`/`when`, `case`/`in` pattern matching (and `x in pattern` / `x => pattern`), `super` (explicit, empty and implicit, in instance, class and module methods), `for`, `break`/`next`/`redo` in loops, `next` in blocks, multiple assignment, and `\|\|=`/`&&=`/`op=` on any target; `break` and `return` in a block (a `BREAK_CLASS`/`RETURN_CLASS` handler registered by the call or method, which `break_block`/`return_method` unwind to), string interpolation and `loop do` (the translator turns them into `+`/`to_s` and `while true`); `redo` and `when *list` compile to `error.UnsupportedNode` for now |
| 6. VM / runtime | `src/vm/vm.zig`, `stack.zig`, `frame.zig`, `inline_cache.zig`, `gc_heap.zig` (collector shared with the tree-walker), `intern.zig`, `builtins.zig` + `builtins/` (standard library shared with the tree-walker) | **Partial** — runs all opcodes; Integer, Float, Symbol, `nil`/`true`/`false` methods and `puts`/`print`/`p` come from the shared standard library, while the methods of Strings, Arrays, Hashes, Ranges and Objects, `Math`, `Time`, `File`, `JSON`, `ENV`, `ARGV` and `DATA` run through the tree-walker's implementations (`vm_bridge.zig`: the VM hands over the receiver, arguments and block, and the tree-walker calls back for the blocks and methods it meets); failures it detects itself (division by zero, a missing method, ...) raise the same Ruby exceptions as on the tree-walker (`exceptions.zig`), deep recursion raises `SystemStackError`, and exceptions carry backtraces built from the source line table; every value it creates is garbage collected (see [Garbage collection](#garbage-collection)); `fola run` runs it by default (falling back to the tree-walker for what the compiler can't handle), and `zig build test-parity` checks it against the tree-walker |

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

### Garbage collection

Both engines allocate run-time values from the same collector,
`src/vm/gc_heap.zig`: a conservative mark-and-sweep heap behind an ordinary
`std.mem.Allocator`. It finds what is live by scanning the machine stack
(and spilled registers), any registered root ranges, and every heap block
reachable from those, for words that point into an allocated block; it then
frees every block it didn't reach. Interior pointers count, so a string
slice into the middle of another string keeps that string alive.

**The VM (issue #223).** The VM used to have its own precise collector,
`gc.zig`, which tracked only `Object`s: strings were interned forever, and
arrays and hashes were kept in lists until `deinit`. Two designs fixed
that:

1. Extend the precise collector to track and trace every heap value type:
   strings, arrays, hashes, ranges, closures, classes, method objects and
   big integers, with an exact root set. Every built-in that holds a value
   in a Zig local while it allocates would have to register it (the VM's
   `builtin_roots` did so for arrays), and strings are slices, so finding
   the allocation a substring belongs to needs an address map anyway.
2. Allocate the VM's values from the tree-walker's conservative heap.

We chose **option 2**. The built-ins are shared between the engines, and
code that works under the conservative heap on the tree-walker works on the
VM without per-type bookkeeping or root registration. It also removes a
class of bugs (a value held only by a Zig local and freed under it) that
the precise design invites.

How the VM uses it:

- `VM.init(backing, ...)` creates a `Heap` from `backing`, and `vm.allocator`
  is that heap. Every run-time allocation goes through it: objects,
  strings, arrays, hashes, ranges, classes and their method and ivar
  tables, big integers, and the VM's own operand stack, frames, handler
  stack, globals, constants and inline caches. `deinit` destroys the heap
  whole, so the VM keeps no ownership lists.
- **Roots** are the machine stack, which holds Zig locals and the
  arguments of running built-ins, plus the `VM` struct itself, which `run`
  registers as a root range. Its fields hold the operand stack, every
  frame (`self`, closure, function), the exception handler stack, the
  current and in-flight exceptions, constants, globals and inline caches.
  Everything those reach is traced: array elements, hash entries, object
  and class-level ivars, class method tables, method objects and so on.
- **Classes** stay in `vm.classes` for the VM's lifetime, because methods
  in the chunk's constant pool (memory the collector doesn't scan) point
  back at them through `owner`.
- **Runtime strings** are still deduplicated (`vm.internString`), but the
  table is weak: it lives in `backing`, outside the heap, so it doesn't
  keep strings alive, and the heap's after-sweep hook drops the strings
  each collection freed.
- The heap only collects where it can scan the stack (Linux and macOS with
  libc, `gc_heap.supported`), and not after anything it can't scan may
  hold heap pointers (threads, FFI, native extensions: `blockCollection`).
  Anywhere else it is a plain allocator that frees everything at `deinit`.
- A word that only looks like a pointer keeps garbage alive. That costs
  memory but never correctness. Freed blocks are zeroed when reused, so
  stale pointers in spare `ArrayList` capacity don't pile up.

**Testing.** `FOLA_GC_STRESS=N` makes a VM collect every N allocations,
as it does for `fola run`. `zig build test-vm-gc-stress` runs every VM test
collecting on every allocation (CI runs it), so a value the collector can't
see would be freed while still in use and the test would fail. The two
tests that recurse 10,000 calls deep collect every 1,000 allocations
instead, because each collection scans a stack that deep. `zig build bench`
includes a memory benchmark: a loop that allocates on every iteration,
whose peak heap must stay flat as the iteration count grows.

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
│   ├── vm/                       # bytecode VM, tree-walking evaluator,
│   │                             # GC, and the standard library
│   │   ├── instructions.zig      # OpCode enum + operand layout (the ISA)
│   │   ├── constant_pool.zig     # ConstantPool (interned literals/names)
│   │   ├── vm.zig                # bytecode execution loop
│   │   ├── stack.zig             # operand stack
│   │   ├── frame.zig             # call frames
│   │   ├── inline_cache.zig      # per-call-site method caches
│   │   ├── value.zig             # runtime Value tagged union
│   │   └── eval.zig              # tree-walking interpreter used by `fola run`
│   ├── stdlib/                   # (planned) Zig-implemented stdlib pieces
│   ├── tools/                    # (planned) REPL, debugger, profiler
│   └── util/                     # (planned) string interner, error reporter
├── stdlib/                       # (planned) Fola-source stdlib: folaspec, folaweb, foladb, folacli
├── docs/                         # This documentation
└── vendor/
    └── prism/                    # Prism parser (git submodule, pinned)
```

### Bytecode instruction set (78 opcodes)

Defined in `src/vm/instructions.zig` (`OpCode` enum, 1-byte opcode + `u8`/`u16`/`u32`
operands per instruction; see `operands()` for the per-opcode layout and
`mnemonic()` for debug string names). Jump and handler targets and
constant-pool indices are `u32`; local slots and collection counts are `u16`;
`argc` and flags are `u8`:

- **Stack**: `push_const`, `push_local`, `push_global`, `push_self`, `push_nil`, `push_true`, `push_false`, `pop`, `dup`, `swap`
- **Arithmetic**: `add`, `sub`, `mul`, `div`, `mod`, `pow`, `negate`
- **Comparison**: `eq`, `neq`, `lt`, `gt`, `leq`, `geq`
- **Logical**: `and_op`, `or_op`, `not_op`
- **Bitwise**: `bit_and`, `bit_or`, `bit_xor`, `lshift`, `rshift`
- **Control flow**: `jump`, `jump_if_false`, `jump_if_true`, `return_op`
- **Variables**: `set_local`, `set_global`, `get_ivar`, `set_ivar`
- **Calls**: `call`, `call_method`, `yield_op`, `return_block`
- **Exceptions**: `raise`, `push_handler`, `pop_handler`, `retry_op`
- **Classes & modules**: `define_class`, `define_module`, `exec_class_body`, `define_method`, `push_constant`
- **Blocks & exceptions from source**: `call_method_block`, `push_upvalue`, `set_upvalue`, `block_given`, `match_exception`, `build_exception`
- **Method parameters**: `jump_if_arg_given`, `build_array`, `build_hash`
- **Collections**: `build_range`, `append_splat`
- **Constants & class variables**: `set_constant`, `push_scoped_constant`, `push_class_var`, `set_class_var`
- **Loops & assignment**: `bit_not`, `mark_stack`, `reset_stack`, `destructure`
- **Pattern matching**: `deconstruct`, `deconstruct_keys`, `match_length`, `match_key`, `hash_except`, `slice_array`
- **Super**: `invoke_super`

Constants defined in a class or module body live in that class
(`Class.constants`); top-level ones live with the engine. A bare constant
is found the same way on both engines (`Class.lookupConstant` in
`src/vm/value.zig`): the enclosing class bodies innermost out, then the
current class's ancestors, then the top level, then the core classes and
modules (`Integer`, `StandardError`, `Math`, ...).

A `case`/`in` clause's pattern compiles to tests that each jump to the
clause's failure label, which cuts the stack back (`reset_stack`) and
tries the next clause. Value patterns (`1`, `Integer`, `1..5`, `^x`) are
`===` calls, as in `case`/`when`; array and find patterns get their Array
from `deconstruct` (an object's own `deconstruct` method, if it has one)
and hash patterns their Hash from `deconstruct_keys`. Variables are
assigned as they match, so a clause that fails part-way, or whose guard
fails, may leave some assigned, as in Ruby; both engines do this.

Indexing (`x[i]`, `x[i] = v`) has no opcode of its own: it compiles to
`call_method` of `[]`/`[]=`, which the VM answers natively for Arrays,
Hashes and Strings and dispatches normally for objects that define them.

### Built-in methods shared by both engines

`src/vm/builtins.zig` and `src/vm/builtins/` hold built-in methods written
once for both the tree-walker and the VM. Each takes its receiver and
arguments as `Value`s and an *engine context* (`WalkerContext` in
`eval.zig`, `VMContext` in `vm.zig`) that runs blocks, owns new strings
and containers, and raises exceptions. The method tables are generic over
the context, so each engine compiles its own copy with its own error set.
The VM runs a block from Zig code (`5.times { ... }`) in a nested dispatch
loop (`VM.callBlock`); an exception whose handler is outside that loop
leaves it as `error.Unwind` and is raised again by the loop that can reach
the handler. Each `call_method` site caches the built-in it last called
for its kind of receiver. `builtins/format.zig` is the shared `to_s` and
`inspect` text behind `puts`, `print` and `p`.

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
