# Fola AST Overview

Fola uses a custom Abstract Syntax Tree (AST) defined in `src/compiler/ast.zig`.
It is a simplified, typed representation of Ruby-like source code — distinct from
Prism's raw C parse tree.

---

## Architecture

```
  Prism C AST               Fola Zig AST
  (pm_node_t tree)          (ast.Node tagged union)
  +------------------+      +--------------------------+
  | pm_program_node  | ---> | ProgramNode              |
  | pm_integer_node  | ---> | IntegerLiteralNode       |
  | pm_call_node     | ---> | CallNode                 |
  | ...              |      | ...                      |
  +------------------+      +--------------------------+
  arena: pm_arena_t         arena: AstArena / ArenaAllocator
```

The translator (`src/compiler/translator.zig`) walks Prism's parse tree and
builds an equivalent Fola AST node-by-node. The Fola AST is:

- **Owned by an arena** — `Ast.deinit()` frees the entire tree at once.
- **Typed** — each node kind is a Zig struct; `Node` is a tagged union
  dispatching to the concrete type.
- **Immutable after construction** — once built, nodes are only read
  (by the translator, type checker, compiler, etc.).
- **Located** — every node carries a `Location` (byte offset, length,
  line, column) for error reporting.

---

## Node type hierarchy

```
Node (tagged union)
├── Program structure
│   ├── program               → *ProgramNode
│   └── statements            → *StatementsNode
│
├── Literals
│   ├── integer_literal       → *IntegerLiteralNode   (i64)
│   ├── float_literal         → *FloatLiteralNode     (f64)
│   ├── string_literal        → *StringLiteralNode    ([]const u8)
│   ├── symbol_literal        → *SymbolLiteralNode    ([]const u8)
│   ├── array_literal         → *ArrayLiteralNode     ([]Node)
│   ├── hash_literal          → *HashLiteralNode      ([]HashPair)
│   ├── true_literal          → *TrueNode
│   ├── false_literal         → *FalseNode
│   └── nil_literal           → *NilNode
│
├── Variable access
│   ├── local_variable_read   → *LocalVariableReadNode
│   ├── local_variable_write  → *LocalVariableWriteNode
│   ├── instance_variable_read   → *InstanceVariableReadNode
│   ├── instance_variable_write  → *InstanceVariableWriteNode
│   ├── class_variable_read   → *ClassVariableReadNode
│   ├── global_variable_read  → *GlobalVariableReadNode
│   ├── constant_read         → *ConstantReadNode
│   └── self                  → *SelfNode
│
├── Expressions
│   ├── binary                → *BinaryNode   (op + left/right)
│   ├── unary                 → *UnaryNode    (op + operand)
│   ├── index                 → *IndexNode    (object[index])
│   ├── range                 → *RangeNode    (start..end)
│   ├── and_node              → *AndNode
│   └── or_node               → *OrNode
│
├── Methods & declarations
│   ├── def                   → *DefNode
│   ├── class_def             → *ClassDefNode
│   ├── module_def            → *ModuleDefNode
│   ├── call                  → *CallNode
│   ├── block                 → *BlockNode
│   ├── return_node           → *ReturnNode
│   └── yield_node            → *YieldNode
│
├── Control flow
│   ├── if_node               → *IfNode
│   ├── unless_node           → *UnlessNode
│   ├── while_node            → *WhileNode
│   ├── for_node              → *ForNode
│   ├── case_node             → *CaseNode
│   └── when_node             → *WhenNode
│
├── Exception handling
│   ├── begin                 → *BeginNode
│   ├── rescue                → *RescueNode
│   └── ensure                → *EnsureNode
│
├── Assignment
│   └── assignment            → *AssignmentNode  (target = value)
│
└── Other
    └── no_op                 → *NoOpNode
```

### Helper types

| Type | Purpose |
|------|---------|
| `BinOp` | Enum of binary operators (`add`, `sub`, `mul`, `eq`, `lt`, ...) |
| `UnOp` | Enum of unary operators (`neg`, `not`, `bitwise_not`) |
| `Location` | Source location (offset, length, line, column) |
| `ParameterNode` | Method parameter with name, default value, and kind |
| `TypeExpr` | Named/generic type or union; optional metadata on local declarations, parameters, and method returns |
| `ParamKind` | Parameter category (`positional`, `keyword`, `rest`, ...) |
| `ElsifBranch` | An elsif clause in an `IfNode` (condition + body) |
| `HashPair` | Key-value pair in a `HashLiteralNode` |

---

## Node field reference

Every node struct embeds a `loc: Location` as its first field. Below are
the additional fields per type.

### Program structure

| Node | Fields | Description |
|------|--------|-------------|
| `ProgramNode` | `statements: []Node` | Root node of a compilation unit |
| `StatementsNode` | `statements: []Node` | A sequence of statements (implicit begin/end) |

### Literals

| Node | Fields | Description |
|------|--------|-------------|
| `IntegerLiteralNode` | `value: i64` | Integer constant |
| `FloatLiteralNode` | `value: f64` | Float constant |
| `StringLiteralNode` | `value: []const u8` | String constant (slice into source) |
| `SymbolLiteralNode` | `value: []const u8` | Symbol constant (slice into source) |
| `ArrayLiteralNode` | `elements: []Node` | Array literal `[1, 2, 3]` |
| `HashLiteralNode` | `elements: []HashPair` | Hash literal `{a: 1, b: 2}` |
| `TrueNode` | — | The `true` literal |
| `FalseNode` | — | The `false` literal |
| `NilNode` | — | The `nil` literal |

### Variable access

| Node | Fields | Description |
|------|--------|-------------|
| `LocalVariableReadNode` | `name: []const u8` | Read a local variable |
| `LocalVariableWriteNode` | `name, value: Node` | Write to a local variable |
| `InstanceVariableReadNode` | `name: []const u8` | Read `@name` |
| `InstanceVariableWriteNode` | `name, value: Node` | Write to `@name` |
| `ClassVariableReadNode` | `name: []const u8` | Read `@@name` |
| `ClassVariableWriteNode` | `name, value: Node` | Write to `@@name` (`@@n += 1` becomes `@@n = @@n + 1`) |
| `GlobalVariableReadNode` | `name: []const u8` | Read `$name` |
| `ConstantReadNode` | `name: []const u8` | Read a constant (`Foo`); `Foo::Bar` is a `CallNode` with `constant_path` set |
| `ConstantWriteNode` | `name, value: Node` | Define a constant (`MAX = 10`) |
| `SelfNode` | — | The `self` keyword |

### Expressions

| Node | Fields | Description |
|------|--------|-------------|
| `BinaryNode` | `op: BinOp, left, right: Node` | Binary operation (e.g. `a + b`) |
| `UnaryNode` | `op: UnOp, operand: Node` | Unary operation (e.g. `-x`) |
| `IndexNode` | `object, index: Node` | Index access (e.g. `arr[i]`) |
| `RangeNode` | `start, end: Node, inclusive: bool` | Range literal (e.g. `1..5`) |
| `AndNode` | `left, right: Node` | Short-circuit `&&` / `and` |
| `OrNode` | `left, right: Node` | Short-circuit `\|\|` / `or` |

### Methods & declarations

| Node | Fields | Description |
|------|--------|-------------|
| `DefNode` | `name, params: []ParameterNode, body: Node` | Method definition |
| `ClassDefNode` | `name, superclass: ?Node, body: Node` | Class definition |
| `ModuleDefNode` | `name, body: Node` | Module definition |
| `CallNode` | `receiver: ?Node, method, args: []Node, block: ?Node` | Method call |
| `BlockNode` | `params: []ParameterNode, body: Node` | Block / closure |
| `ReturnNode` | `value: ?Node` | Return statement |
| `YieldNode` | `args: []Node` | Yield to a block |

### Control flow

| Node | Fields | Description |
|------|--------|-------------|
| `IfNode` | `condition, then_branch: Node, elsif_branches: []ElsifBranch, else_branch: ?Node` | If/elsif/else |
| `UnlessNode` | `condition, then_branch: Node, else_branch: ?Node` | Unless |
| `WhileNode` | `condition, body: Node` | While loop. `until` has no dedicated node — the translator desugars it into a `WhileNode` whose `condition` is wrapped in a `UnaryNode{.op = .not}` |
| `ForNode` | `vars: []LocalVariableReadNode, iterable, body: Node` | For-in loop |
| `CaseNode` | `expression: ?Node, whens: []WhenNode, else_branch: ?Node` | Case/when |
| `WhenNode` | `conditions: []Node, body: Node` | A single when clause |

### Exception handling

| Node | Fields | Description |
|------|--------|-------------|
| `BeginNode` | `body: Node, rescues: []RescueNode, else_branch: ?Node, ensure_branch: ?EnsureNode` | Begin/rescue/ensure block |
| `RescueNode` | `exceptions: []Node, variable: ?LocalVariableReadNode, body: Node` | A rescue clause |
| `EnsureNode` | `body: Node` | An ensure clause |

### Other

| Node | Fields | Description |
|------|--------|-------------|
| `AssignmentNode` | `target, value: Node` | Generic assignment (supports destructuring) |
| `NoOpNode` | — | Placeholder for unsupported or empty nodes |

---

## Example: how `x = 1 + 2` decomposes

```
AssignmentNode
├── target: LocalVariableReadNode { name = "x" }
└── value: BinaryNode { op = .add }
    ├── left: IntegerLiteralNode { value = 1 }
    └── right: IntegerLiteralNode { value = 2 }
```

In Zig code this is built as:

```zig
var ast_obj = Ast.init(allocator);
defer ast_obj.deinit();
const arena = ast_obj.toArena();

const one   = makeInteger(arena, 1);
const two   = makeInteger(arena, 2);
const sum   = makeBinary(arena, .add, one, two);
const target = makeLocalVarRead(arena, "x");
const assign = makeAssignment(arena, target, sum);
ast_obj.root = assign;
```

---

## Creating nodes

There are two construction strategies:

### 1. Factory helpers (preferred)

```zig
const n = ast.makeInteger(arena, 42);
const m = ast.makeBinary(arena, .add, left, right);
```

Every node type has a `make*` helper in `ast.zig`. They use `Location.none()`
for the source location; the translator fills locations from Prism.

### 2. Raw `makeNode`

```zig
const n = ast.makeNode(arena, IntegerLiteralNode{
    .loc = some_location,
    .value = 42,
});
```

Use this when you need to set the `Location` explicitly (e.g. in the
translator) or when the factory helper doesn't exist yet.

---

## Memory model

Fola AST nodes live in a **Zig `ArenaAllocator`** wrapped by `Ast`.

```
Ast
├── arena: ArenaAllocator    ← all nodes allocated from here
└── root: ?Node              ← entry point to the tree
```

- `Ast.init(backing)` — creates a new arena.
- `ast.allocator()` — returns the arena allocator.
- `ast.toArena()` — returns an `AstArena` helper for node construction.
- `ast.deinit()` — calls `arena.deinit()`, freeing the entire tree.

There is **no per-node lifetime tracking** and **no individual free**.
The `AstArena.create()` and `AstArena.alloc()` helpers **panic on OOM**
because a compiler that cannot allocate memory cannot proceed.

See [memory-strategy.md](memory-strategy.md) for the full rationale and
comparison with individual allocation.

---

## Traversing the AST

The `print()` function in `ast.zig` demonstrates the canonical walk pattern:

```zig
pub fn print(node: Node, writer: anytype, indent: usize) !void {
    switch (node) {
        .integer_literal => |n| try writer.print("Integer({d})\n", .{n.value}),
        .binary => |n| {
            try writer.print("Binary({s})\n", .{@tagName(n.op)});
            try print(n.left, writer, indent + 1);
            try print(n.right, writer, indent + 1);
        },
        // ... match every variant
    }
}
```

The key pattern is:
1. Switch on `node` (the `Node` tagged union).
2. Destructure the variant pointer (e.g. `.binary => |n|`).
3. Access fields through the pointer (`n.op`, `n.left`, etc.).
4. Recurse into child nodes by calling `print()` or your visitor.

Zig's `switch` is exhaustive — if you add a new node variant, the compiler
will remind you to handle it everywhere.

---

## Module layout

```
src/compiler/ast.zig     — Node definitions, factory helpers, pretty-printer
docs/ast-overview.md     — This file
docs/architecture.md     — Pipeline overview including AST
docs/memory-strategy.md  — Arena allocation deep-dive
```

- `ast.zig` is re-exported through `src/root.zig` as `fola.ast`.
- Tests live at the bottom of `ast.zig` (Zig convention) and cover node
  construction, stress/leak detection, and memory profiling.
