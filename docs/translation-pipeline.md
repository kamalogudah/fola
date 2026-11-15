# Translation Pipeline

This document covers stage 2 of the [compiler pipeline](architecture.md):
`src/compiler/translator.zig`, which walks a Prism parse tree and builds a
Fola AST (`src/compiler/ast.zig`). For the shape of the two trees themselves,
see [ast-overview.md](ast-overview.md) (Fola) and
[prism-bindings.md](prism-bindings.md) (Prism). For arena lifetimes and why
the source buffer must outlive both trees, see
[memory-strategy.md](memory-strategy.md).

The translator's own test suite (the `test { ... }` blocks at the bottom of
`translator.zig`) is the executable spec for exactly which Ruby syntax is
supported today — this document explains the *shape* of the code; the tests
are the source of truth for behavior.

---

## Entry point and dispatch

```zig
pub fn translate(ctx: *Translator, prism_root: *prism.pm_node_t) ast.Node
```

`translate` is a thin wrapper around `translateNode`, which is the
translator's core: a single `switch (node.type)` that dispatches every Prism
node kind to a dedicated `translateXxxNode` function. The switch is grouped
by category, matching the order node kinds were added to the project:

- **Program & statements** — `PM_PROGRAM_NODE`, `PM_STATEMENTS_NODE`
- **Literals** — integers, floats, strings, symbols, arrays, hashes,
  `true`/`false`/`nil`
- **Variables** — local/instance/class/global variable reads (and local +
  instance variable *writes* — see [Known limitations](#known-limitations)
  for which writes are missing), constants, `self`
- **Methods** — `def`, `class`, `module`, calls, blocks, `return`, `yield`
- **Control flow** — `if`, `unless`, `while`, `until` (desugared to a negated `while`), `for`, `case`/`when`, `case`/`in` pattern matching (value, array, find and hash patterns, `Const(...)`, pins, captures, alternatives, `if`/`unless` guards) and the one-line `value in pattern` / `value => pattern`, `and`/`or`
- **Begin/rescue/ensure**
- **Fallback** — any node type not listed above

Any node type that falls through to the fallback arm is not a crash: the
translator records an `UnsupportedNode` diagnostic and returns a `NoOpNode`
in its place, so the rest of the tree still translates. This is what lets a
single unsupported statement (e.g. `alias`) show up as one diagnostic in an
otherwise-successful translation, rather than aborting the whole file.

## The `Translator` struct and diagnostics

```zig
pub const Translator = struct {
    allocator: std.mem.Allocator,  // owns the diagnostics list only
    arena: ast.AstArena,           // Fola AST nodes live here
    source: []const u8,            // must outlive `arena` — see memory-strategy.md
    errors: std.ArrayList(Diagnostic),
};
```

`Translator.init(allocator, fola_ast, source)` borrows the Fola AST's arena
(`fola_ast.toArena()`) for node allocation and uses `allocator` separately
for the diagnostics list. `deinit()` only frees the diagnostics — the AST
arena is owned and freed by the caller's `ast.Ast`.

Diagnostics (`Diagnostic`) carry a `TranslationError` kind, a message, and a
1-based line/column resolved from a byte offset via `lineColumnAt`:

| `TranslationError` | Raised when |
|---|---|
| `UnsupportedNode` | A Prism node type has no `translateXxxNode` handler (the switch's fallback arm) |
| `InvalidStructure` | A node's structure didn't match expectations — currently only integer literals that overflow `i64` |
| `SyntaxError` | Reserved for future use; not raised anywhere today. `translate()` is always called on the output of `prism.parse()`, which discards Prism's own parse diagnostics — a syntax error upstream currently produces whatever partial tree Prism recovered, translated as-is, rather than a `SyntaxError` diagnostic |

Diagnostics accumulate — one unsupported node does not stop translation of
the rest of the tree. `translator.hasErrors()` reports whether any were
recorded.

## Two ways a `translateXxxNode` function reads its input

Every per-node translator receives the generic `*prism.pm_node_t` base
pointer and needs to read that node's specific fields. There are two
patterns in the codebase:

1. **Cast to a typed struct** (preferred, used throughout): `prism.zig`
   declares an `extern struct` per Prism node type (e.g. `pm_if_node_t`,
   `pm_case_node_t`) whose field layout mirrors Prism's C struct. The
   translator does `@as(*prism.pm_xxx_node_t, @ptrCast(@alignCast(node)))`
   and then reads named fields — Zig's `extern struct` handles the C ABI
   padding/alignment automatically, so this is safe as long as the Zig
   struct's field list and order matches the C header
   (`vendor/prism/include/prism/ast.h`).
2. **Raw pointer arithmetic** (`getNodeList`, `@ptrFromInt(@intFromPtr(node) + offset)`):
   used only where no typed struct exists yet. This is significantly more
   fragile — every offset has to be hand-computed from the C struct layout,
   accounting for every interleaved `pm_location_t` field, and pointer-typed
   fields must be *dereferenced*, not reinterpreted in place. As of this
   writing it remains in exactly two spots, both for node kinds whose
   `elements`/`body` list sits immediately after the base node with no
   fields in between: `translateArrayNode` and `translateHashNode`'s
   outer list. Prefer adding a typed struct over adding new raw-offset code.

`getNodeList` in particular only works correctly when the target
`pm_node_list_t` is embedded directly after the base node at a known,
constant offset — always verify against the C header before reusing it for
a new node kind.

## Known limitations

These are current, intentional simplifications — not the full grammar Prism
supports. Each is pinned by at least one test in `translator.zig` so
behavior changes here are visible in the test suite, not silent regressions.

| Limitation | Where |
|---|---|
| `BeginNode.rescues` / `.else_branch` / `.ensure_branch` are always empty/null | `translateBeginNode` — only `body` is translated; `RescueNode`/`EnsureNode` are only reachable by translating them directly, not via a `BeginNode` |
| `RescueNode.exceptions` / `.variable` are always empty/null | `translateRescueNode` — the `rescue Foo => e` exception list and binding variable are not extracted |
| `ForNode.vars` is always empty | `translateForNode` — the loop index target (e.g. `x` in `for x in ...`) is not translated |
| `ReturnNode.value` only ever holds the *first* value | `translateReturnNode` — `return a, b` wraps multiple values in Prism's `ArgumentsNode`; only the first is kept |
| Hash shorthand `{x:}` (value defaults to a read of local `x`) translates its value as `nil` | `translateHashNode` |
| `**splat` entries in a hash literal are not recognized as `AssocSplatNode` | `translateHashNode` — assumes every hash element is a plain `AssocNode` |
| `\|\|=`/`&&=` on any variable, compound assignment to a constant (`X += 1`), and scoped constant writes (`M::X = 1`) are unsupported | no `PM_*_OR_WRITE_NODE` / `PM_*_AND_WRITE_NODE` / `PM_CONSTANT_OPERATOR_WRITE_NODE` / `PM_CONSTANT_PATH_WRITE_NODE` case in the dispatch switch |
| Parenthesized expressions (`(1 + 2)`) are unsupported | no `PM_PARENTHESES_NODE` case — falls through to `UnsupportedNode`/`NoOp` |
| `translateAssignmentNode` is unreachable | Prism has no single generic "assignment" node type — reads/writes are per-variable-kind node types instead, each already dispatched individually. This function (and its own raw-offset field access, which was never corrected) is dead code |

None of these raise a translation error by themselves (except where noted);
they silently produce a simplified or empty result. Treat this table as the
translator's roadmap for later weeks, not as a list of bugs to fix
incidentally while touching nearby code.
