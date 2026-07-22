# Prism Binding Layer

`src/compiler/prism.zig` is the FFI boundary between Fola (Zig) and Prism
(C99). It provides the minimal surface needed to parse Ruby/Fola source into
a Prism AST, inspect diagnostics, and clean up — nothing more. Everything
above this layer (translator, type checker, bytecode, VM) is pure Zig.

---

## Design

### Why a hand-written binding layer

Zig can `@cImport` C headers directly, but Fola deliberately declares the
Prism API by hand instead:

- **A curated, documented surface.** Prism's public headers expose hundreds
  of functions; Fola needs about twenty. The binding file is the single,
  reviewable list of what we depend on.
- **Explicit ABI contracts.** Every `extern struct` mirrors a C struct layout
  from `vendor/prism/include/`, verified at build time by compiling against
  the pinned submodule. When upstream changes a layout, the mismatch is
  visible in one file.
- **Idiomatic Zig on top.** Raw `extern fn` declarations get thin Zig
  wrappers (slices instead of `char*`, `?` instead of null pointers, owned
  snapshots instead of borrowed C pointers).

### Three layers

```
+-------------------------------------------------------------+
| Layer 3: High-level wrappers                                |
|   parseChecked() -> ParseReport (root + owned diagnostics)  |
|   errors() / warnings() / success() / freeDiagnostics()     |
+-------------------------------------------------------------+
| Layer 2: Thin Zig helpers                                   |
|   version() nodeTypeName() nodeId() integerValue() slice()  |
|   nodeDestroy() (documented no-op under arena allocation)   |
+-------------------------------------------------------------+
| Layer 1: Raw extern declarations                            |
|   pm_parse() pm_parser_new() pm_arena_new() ...             |
|   extern structs mirroring vendor/prism/include layouts     |
+-------------------------------------------------------------+
| libprism.a — Prism C99 sources, compiled once by build.zig  |
+-------------------------------------------------------------+
```

Linking is handled by `build.zig`: Prism's C sources compile into a single
static library (`zig-out/lib/libprism.a`) with
`-std=c99 -DPRISM_EXPORT_SYMBOLS`, and every Zig module that imports
`prism.zig` links against it with `vendor/prism/include` on the include path.

---

## Ownership and lifetime rules

This is the part you must understand before touching the API. Four distinct
lifetimes exist:

| Resource | Created by | Released by | Notes |
|----------|-----------|-------------|-------|
| Prism arena (`pm_arena_t`) | `pm_arena_new()` | `pm_arena_free()` | Owns **every** AST node. No per-node free exists. |
| Parser (`pm_parser_t`) | `pm_parser_new()` | `pm_parser_free()` | Owns internal state **and the live diagnostics**. |
| AST nodes (`pm_node_t` tree) | `pm_parse()` | — (arena) | Valid until the arena is freed. `nodeDestroy()` is a no-op. |
| Diagnostic snapshots (`Diagnostic`) | `errors()` / `warnings()` / `parseChecked()` | `freeDiagnostics()` / `ParseReport.deinit()` | Owned copies, survive parser teardown. |

Two rules follow:

1. **Snapshot diagnostics before freeing the parser.** Live
   `pm_diagnostic_t` pointers dangle after `pm_parser_free()`. That is why
   `parseChecked()` copies id/message/location/level into allocator-owned
   `Diagnostic` structs (duplicated with `dupeZ`) inside its callback, then
   frees the parser via `defer`.
2. **The source buffer outlives everything.** `pm_location_t` values are
   byte offsets into the source, and node payloads (names, literal text)
   point into it. Free the source only after the arena is freed.

### Historical C API mapping

The vendored Prism (arena-based, post-`v1.9.0` `main`) renamed or removed
some classic APIs. The binding documents the correspondence:

| Historical C API | Status upstream | Binding equivalent |
|------------------|-----------------|--------------------|
| `pm_parser_init()` | internal entry point | bound (low-level); prefer `pm_parser_new()` |
| `pm_parser_parse()` | renamed | `pm_parse()` |
| `pm_node_destroy()` | removed (arena owns nodes) | `nodeDestroy()` — documented no-op |
| `pm_diagnostic_id_human()` | renamed, made internal | `pm_diagnostic_type()` |
| `pm_node_id()` | now a struct field | `nodeId()` reads `pm_node_t.node_id` |

---

## Type mapping strategy

**Opaque types** for C-managed structs Fola never inspects by value —
Zig treats them as pointers-only, which prevents accidental layout drift:

```zig
pub const pm_arena_t = opaque {};
pub const pm_parser_t = opaque {};
pub const pm_options_t = opaque {};
pub const pm_diagnostic_t = opaque {};
```

**Extern structs** for node data Fola reads directly. Every Prism node
starts with the same header, so the binding models the base plus the
concrete nodes it needs:

```zig
pub const pm_node_t = extern struct {
    type: pm_node_type_t,      // u16 discriminant (enum pm_node_type in C)
    flags: pm_node_flags_t,    // u16 bitfield (newline, static_literal, ...)
    node_id: u32,              // deterministic, unique per node
    location: pm_location_t,   // byte range in the source
};
```

Reading a concrete node is a checked cast:

```zig
if (node.type == prism.PM_PROGRAM_NODE) {
    const program: *prism.pm_program_node_t = @ptrCast(@alignCast(node));
    // program.statements, program.locals ...
}
```

Node type constants (`PM_PROGRAM_NODE`, `PM_INTEGER_NODE`, `PM_CALL_NODE`,
…) are declared as `u16` values matching `enum pm_node_type` from the
generated `vendor/prism/include/prism/ast.h`. `pm_node_type()` converts one
back to its name string for debugging.

Concrete node structs currently modeled: `pm_program_node_t`,
`pm_statements_node_t`, `pm_integer_node_t` (with arbitrary-precision
`pm_integer_t`), `pm_arguments_node_t`, `pm_call_node_t`, plus the list
types `pm_node_list_t` / `pm_constant_id_list_t`. Note that binary operators
like `1 + 2` arrive as a `PM_CALL_NODE` (method `:+` on the receiver) — the
historical `PM_BINARY_NODE` no longer exists upstream.

---

## API surface

### Version

| Binding | Description |
|---------|-------------|
| `pm_version() [*:0]const u8` | Raw C version string |
| `version() [:0]const u8` | Zig slice wrapper (e.g. `"1.9.0"`) |

### Arena

| Binding | Description |
|---------|-------------|
| `pm_arena_new() *pm_arena_t` | Allocate an arena (aborts on OOM) |
| `pm_arena_free(arena) void` | Free the arena **and the entire AST** |

### Options

| Binding | Description |
|---------|-------------|
| `pm_options_new() *pm_options_t` | Default parse options (encoding, CLI flags) |
| `pm_options_free(options) void` | Free an options struct |

### Parser

| Binding | Description |
|---------|-------------|
| `pm_parser_new(arena, source, size, ?options) *pm_parser_t` | Allocate + initialize a parser; `source` must outlive the parse |
| `pm_parser_free(parser) void` | Free parser internals and live diagnostics (not the arena) |
| `pm_parser_init(arena, parser, source, size, ?options) void` | Low-level; needs `sizeof(pm_parser_t)` storage — prefer `pm_parser_new` |
| `pm_parser_cleanup(parser) void` | Free internals of a `pm_parser_init`'d parser |
| `pm_parse(parser) *pm_node_t` | Parse; always returns a program node, even on syntax errors — check `success()` |

### Node introspection

| Binding | Description |
|---------|-------------|
| `pm_node_type(type) [*:0]const u8` | Name of a node type constant (debug aid; not stable across Prism versions) |
| `nodeTypeName(node) [:0]const u8` | Zig wrapper, e.g. `"PM_PROGRAM_NODE"` |
| `nodeId(node) u32` | Deterministic per-node identifier |
| `nodeDestroy(node) void` | No-op under arena allocation (parity with removed C API) |
| `integerValue(node) ?u32` | Value of an integer node, `null` for big integers or non-integers |
| `slice(source, location) []const u8` | Source text covered by a location |

### Diagnostics

Raw C API:

| Binding | Description |
|---------|-------------|
| `pm_parser_errors_size(parser) usize` / `pm_parser_warnings_size(parser) usize` | Count recorded errors / warnings |
| `pm_parser_errors_each(parser, callback, data)` / `pm_parser_warnings_each(...)` | Iterate diagnostics via `pm_diagnostic_callback_t` |
| `pm_diagnostic_type(diag) [*:0]const u8` | Diagnostic ID name (e.g. `"def_endless_setter"`) |
| `pm_diagnostic_message(diag) [*:0]const u8` | Human-readable message |
| `pm_diagnostic_location(diag) pm_location_t` | Byte range of the offending source |
| `pm_diagnostic_error_level(diag) pm_error_level_t` | `.syntax` / `.argument` / `.load` |
| `pm_diagnostic_warning_level(diag) pm_warning_level_t` | `.default` / `.verbose` |

Zig wrappers:

| Binding | Description |
|---------|-------------|
| `errorCount(parser) usize` / `warningCount(parser) usize` | Count wrappers |
| `success(parser) bool` | True when no errors were recorded |
| `errors(allocator, parser) ![]Diagnostic` | Owned snapshot list |
| `warnings(allocator, parser) ![]Diagnostic` | Owned snapshot list |
| `freeDiagnostics(allocator, diags) void` | Free a snapshot list and its messages |

`Diagnostic` is a self-contained snapshot: `id` (static C storage), `message`
(owned), `location`, and `level` (a `union(enum)` of error/warning levels).

### Convenience entry points

| Binding | Description |
|---------|-------------|
| `parse(arena, source) *pm_node_t` | One-call parse; **discards diagnostics** — use for tests/tools that assume valid input |
| `parseChecked(arena, source, allocator) !ParseReport` | Parse + owned error/warning snapshots; `report.success()`, `report.deinit(allocator)` |

---

## Usage example

The canonical example is the first parse test itself
(`test "end-to-end: parse and walk '1 + 2'"` in `src/compiler/prism.zig`):

```zig
const prism = @import("compiler/prism.zig");

const arena = prism.pm_arena_new();
defer prism.pm_arena_free(arena);          // releases the whole AST at once

const source = "1 + 2";
var report = try prism.parseChecked(arena, source, allocator);
defer report.deinit(allocator);            // releases diagnostic snapshots

if (!report.success()) {
    for (report.errors) |err|
        std.debug.print("{s}: {s}\n", .{ err.id, err.message });
    return error.ParseFailed;
}

// Prism always returns a program root...
const root = report.root;                  // root.type == prism.PM_PROGRAM_NODE
const program: *prism.pm_program_node_t = @ptrCast(@alignCast(root));
const statements = program.statements.?;

// ...and `1 + 2` is a CallNode: receiver 1, message :+, argument 2.
const call_node = statements.body.nodes.?[0];   // call_node.type == PM_CALL_NODE
const call: *prism.pm_call_node_t = @ptrCast(@alignCast(call_node));
// prism.slice(source, call.message_loc) == "+"
// prism.integerValue(call.receiver.?) == 1
```

Run it (after `zig build`, which produces `zig-out/lib/libprism.a`):

```bash
zig test src/compiler/prism.zig \
  -I vendor/prism/include -L zig-out/lib -lprism -lc \
  --test-filter "end-to-end: parse and walk '1 + 2'"
```

---

## Extending the bindings

When the translator needs a new Prism API or node type:

1. **Check the pinned header** — `vendor/prism/include/prism.h` for
   functions, `vendor/prism/include/prism/ast.h` (generated) for node layouts
   and the `enum pm_node_type` value.
2. **Declare it in `src/compiler/prism.zig`** following the existing pattern:
   `extern struct` with C layout for data you read, `opaque {}` for data you
   only point at, `pub const PM_FOO_NODE: pm_node_type_t = <value>;` for new
   node kinds.
3. **Wrap it in Zig** if it returns C strings or borrowed pointers — slices
   and owned copies at this boundary, never above it.
4. **Add a test** in the file's `Tests` section. Tests link `libprism.a`
   exactly like the compiler does, so layout mistakes fail loudly here.
5. **Document ownership** in a doc comment: who frees it, and when pointers
   dangle.

Keep the layer minimal: if a function is only needed by the translator,
bind it — but resist re-exporting all of Prism.

---

## Testing

The binding file carries its own test suite (run via `zig build test`, or
standalone as shown above). It covers:

- version string sanity,
- parsing valid and invalid source (`parseChecked` success/error paths),
- diagnostic snapshot collection from a live parser,
- node ID uniqueness,
- `nodeDestroy` no-op semantics under arena allocation,
- the end-to-end `1 + 2` AST shape walk.

The `std.testing.allocator` in these tests also acts as a leak detector:
`parseChecked`/`deinit` must free every byte of the diagnostic snapshots.
