//! Fola Abstract Syntax Tree (AST).
//!
//! The Fola AST is a simplified, typed representation of Ruby-like source code.
//! Nodes are allocated in an arena (often the same arena as the Prism parser)
//! so that the entire tree can be freed at once.
//!
//! # Type Hierarchy
//!
//! The root type is `Node`, a tagged union (`union(enum)`) where each variant
//! holds a pointer to a concrete node struct. All node structs embed a
//! `Location` for source mapping.
//!
//! ## Categories
//!
//! **Literals** — leaf nodes representing constant values:
//!   `IntegerLiteralNode`, `FloatLiteralNode`, `StringLiteralNode`,
//!   `SymbolLiteralNode`, `TrueNode`, `FalseNode`, `NilNode`,
//!   `ArrayLiteralNode`, `HashLiteralNode`
//!
//! **Expressions** — nodes that produce a value:
//!   `BinaryNode`, `UnaryNode`, `CallNode`, `BlockNode`,
//!   `AssignmentNode`, `IndexNode`, `RangeNode`, `SplatNode`,
//!   `LocalVariableReadNode`, `InstanceVariableReadNode`,
//!   `ClassVariableReadNode`, `ClassVariableWriteNode`,
//!   `GlobalVariableReadNode`, `ConstantReadNode`, `ConstantWriteNode`,
//!   `SelfNode`, `AndNode`, `OrNode`, `YieldNode`, `OpAssignNode`
//!
//! **Statements** — nodes representing control flow or declarations:
//!   `IfNode`, `WhileNode`, `ForNode`, `ReturnNode`,
//!   `DefNode`, `ClassDefNode`, `ModuleDefNode`,
//!   `CaseNode`, `WhenNode`, `UnlessNode`,
//!   `BeginNode`, `RescueNode`, `EnsureNode`,
//!   `BreakNode`, `NextNode`, `RedoNode`, `NoOpNode`
//!
//! **Assignment targets**:
//!   `LocalVariableWriteNode`, `InstanceVariableWriteNode`, `MultiWriteNode`
//!
//! ## Helper types
//!
//! - `BinOp` / `UnOp` — operator enums
//! - `ParameterNode` + `ParamKind` — method parameter metadata
//! - `ElsifBranch` — if/elsif chain member
//! - `HashPair` — key-value pair in hash literals

const std = @import("std");

//------------------------------------------------------------------------------
// Top-level AST container
//------------------------------------------------------------------------------

/// An arena-backed AST for a single compilation unit.
///
/// All nodes live in the arena so that calling `deinit()` frees the
/// entire tree at once — no individual node cleanup is needed.
///
/// Usage:
/// ```zig
/// var ast = Ast.init(gpa);
/// defer ast.deinit();
///
/// const node = makeNode(ast.toArena(), IntegerLiteralNode{ .loc = Location.none(), .value = 42 });
/// ast.root = node;
/// ```
pub const Ast = struct {
    arena: std.heap.ArenaAllocator,
    root: ?Node,

    pub fn init(backing: std.mem.Allocator) Ast {
        return .{
            .arena = std.heap.ArenaAllocator.init(backing),
            .root = null,
        };
    }

    /// Free the entire AST (all arena memory) without any per-node cleanup.
    pub fn deinit(self: *Ast) void {
        self.arena.deinit();
    }

    /// Return the arena allocator that backs this AST.
    /// All nodes must be allocated from this allocator.
    pub fn allocator(self: *Ast) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// Convenience: return an AstArena wrapping the AST's allocator.
    pub fn toArena(self: *Ast) AstArena {
        return AstArena.init(self.allocator());
    }
};

//------------------------------------------------------------------------------
// Arena allocator wrapper
//------------------------------------------------------------------------------

/// A thin allocator helper used by node constructors.
///
/// Obtain one from an existing `Ast` via `ast.toArena()`, or create one
/// directly against any `std.mem.Allocator` (e.g. for ad-hoc use).
///
/// ```zig
/// const aa = AstArena.init(some_allocator);
/// const node = aa.create(IntegerLiteralNode{ ... });
/// ```
pub const AstArena = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) AstArena {
        return .{ .allocator = allocator };
    }

    /// Allocate a new AST node in the arena.
    pub fn create(self: AstArena, comptime T: type) *T {
        return self.allocator.create(T) catch @panic("OOM allocating AST node");
    }

    /// Allocate a slice in the arena.
    pub fn alloc(self: AstArena, comptime T: type, n: usize) []T {
        return self.allocator.alloc(T, n) catch @panic("OOM allocating AST slice");
    }
};

//------------------------------------------------------------------------------
// Location tracking
//------------------------------------------------------------------------------

/// Source location for error reporting.
pub const Location = struct {
    /// Byte offset from the start of the source file.
    offset: u32,
    /// Byte length of the node.
    length: u32,
    /// Line number (1-based).
    line: u32,
    /// Column number (1-based).
    column: u32,

    pub fn none() Location {
        return .{ .offset = 0, .length = 0, .line = 0, .column = 0 };
    }
};

/// A source-level type expression. Names and argument slices are owned by the
/// AST arena or borrow from the source buffer, just like other AST fields.
/// Type checking resolves names and normalizes unions in a later pass.
pub const TypeExpr = union(enum) {
    named: NamedType,
    union_type: []const *TypeExpr,
};

pub const NamedType = struct {
    name: []const u8,
    arguments: []const *TypeExpr = &.{},
};

//------------------------------------------------------------------------------
// Operator types
//------------------------------------------------------------------------------

/// Binary operator kinds.
pub const BinOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    pow,
    eq,
    neq,
    lt,
    gt,
    leq,
    geq,
    and_,
    or_,
    bitwise_and,
    bitwise_or,
    bitwise_xor,
    lshift,
    rshift,
};

/// Unary operator kinds.
pub const UnOp = enum {
    neg,
    not,
    bitwise_not,
};

//------------------------------------------------------------------------------
// AST Nodes
//------------------------------------------------------------------------------

pub const Node = union(enum) {
    // --- Program structure ---
    program: *ProgramNode,
    statements: *StatementsNode,

    // --- Literals ---
    integer_literal: *IntegerLiteralNode,
    float_literal: *FloatLiteralNode,
    string_literal: *StringLiteralNode,
    symbol_literal: *SymbolLiteralNode,
    array_literal: *ArrayLiteralNode,
    hash_literal: *HashLiteralNode,
    true_literal: *TrueNode,
    false_literal: *FalseNode,
    nil_literal: *NilNode,

    // --- Variables ---
    local_variable_read: *LocalVariableReadNode,
    local_variable_write: *LocalVariableWriteNode,
    instance_variable_read: *InstanceVariableReadNode,
    instance_variable_write: *InstanceVariableWriteNode,
    class_variable_read: *ClassVariableReadNode,
    class_variable_write: *ClassVariableWriteNode,
    global_variable_read: *GlobalVariableReadNode,
    global_variable_write: *GlobalVariableWriteNode,
    constant_read: *ConstantReadNode,
    constant_write: *ConstantWriteNode,
    constant_path_write: *ConstantPathWriteNode,
    alias: *AliasNode,
    self: *SelfNode,

    // --- Expressions ---
    binary: *BinaryNode,
    unary: *UnaryNode,
    index: *IndexNode,
    range: *RangeNode,
    splat: *SplatNode,

    // --- Methods & Calls ---
    def: *DefNode,
    class_def: *ClassDefNode,
    module_def: *ModuleDefNode,
    call: *CallNode,
    block: *BlockNode,
    return_node: *ReturnNode,
    yield_node: *YieldNode,
    super_node: *SuperNode,

    // --- Control flow ---
    if_node: *IfNode,
    unless_node: *UnlessNode,
    while_node: *WhileNode,
    for_node: *ForNode,
    case_node: *CaseNode,
    when_node: *WhenNode,
    case_match_node: *CaseMatchNode,
    and_node: *AndNode,
    or_node: *OrNode,
    break_node: *BreakNode,
    next_node: *NextNode,
    redo_node: *RedoNode,

    // --- Rescue / Ensure ---
    begin: *BeginNode,
    rescue: *RescueNode,
    ensure: *EnsureNode,
    retry: *RetryNode,

    // --- Assignment ---
    assignment: *AssignmentNode,
    multi_write: *MultiWriteNode,
    op_assign: *OpAssignNode,

    // --- Other ---
    no_op: *NoOpNode,
};

//------------------------------------------------------------------------------
// Individual node structs
//------------------------------------------------------------------------------

/// Root node of a compilation unit. Holds all top-level statements.
pub const ProgramNode = struct {
    loc: Location,
    statements: []Node,
};

/// A sequence of statements (implicit begin/end block).
pub const StatementsNode = struct {
    loc: Location,
    statements: []Node,
};

/// An integer literal (e.g. `42`, `-1`).
pub const IntegerLiteralNode = struct {
    loc: Location,
    value: i64,
};

/// A floating-point literal (e.g. `3.14`, `-0.5`).
pub const FloatLiteralNode = struct {
    loc: Location,
    value: f64,
};

/// A string literal (e.g. `"hello"`). The value is a slice into the source buffer.
pub const StringLiteralNode = struct {
    loc: Location,
    value: []const u8,
};

/// A symbol literal (e.g. `:foo`). The value is a slice into the source buffer.
pub const SymbolLiteralNode = struct {
    loc: Location,
    value: []const u8,
};

/// An array literal (e.g. `[1, 2, 3]`).
pub const ArrayLiteralNode = struct {
    loc: Location,
    elements: []Node,
};

/// A hash literal (e.g. `{a: 1, b: 2}`).
pub const HashLiteralNode = struct {
    loc: Location,
    elements: []HashPair,
};

/// A key-value pair within a hash literal.
pub const HashPair = struct {
    key: Node,
    value: Node,
};

/// The `true` literal.
pub const TrueNode = struct {
    loc: Location,
};

/// The `false` literal.
pub const FalseNode = struct {
    loc: Location,
};

/// The `nil` literal.
pub const NilNode = struct {
    loc: Location,
};

/// A binary operation (e.g. `a + b`, `x && y`).
pub const BinaryNode = struct {
    loc: Location,
    op: BinOp,
    left: Node,
    right: Node,
};

/// A unary operation (e.g. `-x`, `!flag`).
pub const UnaryNode = struct {
    loc: Location,
    op: UnOp,
    operand: Node,
};

/// An index access (e.g. `arr[i]`).
pub const IndexNode = struct {
    loc: Location,
    object: Node,
    index: Node,
};

/// A range literal (e.g. `1..5`, `1...5`).
pub const RangeNode = struct {
    loc: Location,
    start: Node,
    end: Node,
    inclusive: bool,
};

/// A splat (`*value`) inside an array literal: `[*a, b]` spreads `a`'s
/// elements into the new array.
pub const SplatNode = struct {
    loc: Location,
    value: Node,
};

/// Read the value of a local variable by name.
pub const LocalVariableReadNode = struct {
    loc: Location,
    name: []const u8,
};

/// Write a value to a local variable by name.
pub const LocalVariableWriteNode = struct {
    loc: Location,
    name: []const u8,
    value: Node,
    /// Present on the declaration `name: Type = value`; absent on later writes.
    type_annotation: ?*TypeExpr = null,
};

/// Read an instance variable (e.g. `@name`).
pub const InstanceVariableReadNode = struct {
    loc: Location,
    name: []const u8,
};

/// Write to an instance variable (e.g. `@name = value`).
pub const InstanceVariableWriteNode = struct {
    loc: Location,
    name: []const u8,
    value: Node,
};

/// Read a class variable (e.g. `@@count`).
pub const ClassVariableReadNode = struct {
    loc: Location,
    name: []const u8,
};

/// Write to a class variable (e.g. `@@count = 0`).
pub const ClassVariableWriteNode = struct {
    loc: Location,
    name: []const u8,
    value: Node,
};

/// Read a global variable (e.g. `$stdout`).
pub const GlobalVariableReadNode = struct {
    loc: Location,
    name: []const u8,
};

/// Write to a global variable (e.g. `$SAFE = 1`).
pub const GlobalVariableWriteNode = struct {
    loc: Location,
    name: []const u8,
    value: Node,
};

/// Read a bare constant (e.g. `MAX`). A scoped one (`Math::PI`) is a
/// `CallNode` with `constant_path` set.
pub const ConstantReadNode = struct {
    loc: Location,
    name: []const u8,
};

/// Assign a constant in the current class/module body, or at the top level
/// (e.g. `MAX = 10`).
pub const ConstantWriteNode = struct {
    loc: Location,
    name: []const u8,
    value: Node,
};

/// Assign a constant in a named class or module (`Mod::NAME = value`), or at
/// the top level when `parent` is null (`::NAME = value`).
pub const ConstantPathWriteNode = struct {
    loc: Location,
    parent: ?Node,
    name: []const u8,
    value: Node,
};

/// `alias new_name old_name`: copy a method under another name.
pub const AliasNode = struct {
    loc: Location,
    new_name: []const u8,
    old_name: []const u8,
};

/// The `self` keyword.
pub const SelfNode = struct {
    loc: Location,
};

/// A method definition (`def name(params) body end`).
pub const DefNode = struct {
    loc: Location,
    name: []const u8,
    params: []ParameterNode,
    body: Node,
    kind: MethodKind = .instance,
    return_type: ?*TypeExpr = null,
    /// `def obj.name`: the receiver expression when it is not `self`.
    receiver: ?Node = null,
};

pub const MethodKind = enum { instance, singleton };

/// A single parameter in a method definition.
pub const ParameterNode = struct {
    loc: Location,
    name: []const u8,
    default_value: ?Node,
    kind: ParamKind,
    type_annotation: ?*TypeExpr = null,
};

/// The kind of a method parameter.
pub const ParamKind = enum {
    positional,
    keyword,
    rest,
    keyword_rest,
    block,
};

/// A class definition (`class Name < Superclass body end`).
pub const ClassDefNode = struct {
    loc: Location,
    name: []const u8,
    superclass: ?Node,
    body: Node,
};

/// A module definition (`module Name body end`).
pub const ModuleDefNode = struct {
    loc: Location,
    name: []const u8,
    body: Node,
};

/// A method call (e.g. `obj.method(args, &block)`).
pub const CallNode = struct {
    loc: Location,
    receiver: ?Node,
    method: []const u8,
    args: []Node,
    block: ?Node,
    /// `&expr` where `expr` is not a Symbol literal: evaluates to a Proc (or
    /// `nil`) that is passed on as the call's block unchanged.
    block_arg: ?Node = null,
    /// Set for a scoped constant `receiver::Name` (no arguments, no block),
    /// which reads `Name` from the class/module `receiver` rather than
    /// calling a method.
    constant_path: bool = false,
};

/// A block / closure (e.g. `{ |params| body }` or `do |params| body end`).
pub const BlockNode = struct {
    loc: Location,
    params: []ParameterNode,
    body: Node,
};

/// A return statement.
pub const ReturnNode = struct {
    loc: Location,
    value: ?Node,
};

/// A yield to the attached block.
pub const YieldNode = struct {
    loc: Location,
    args: []Node,
};

/// A `super` call. `forward_args` distinguishes bare `super` from
/// `super()`, which has no explicit arguments but does not forward any.
pub const SuperNode = struct {
    loc: Location,
    args: []Node,
    block: ?Node,
    forward_args: bool,
};

/// An elsif branch within an IfNode.
pub const ElsifBranch = struct {
    loc: Location,
    condition: Node,
    body: Node,
};

/// An if/elsif/else conditional.
pub const IfNode = struct {
    loc: Location,
    condition: Node,
    then_branch: Node,
    elsif_branches: []ElsifBranch,
    else_branch: ?Node,
};

/// An unless conditional (inverted if).
pub const UnlessNode = struct {
    loc: Location,
    condition: Node,
    then_branch: Node,
    else_branch: ?Node,
};

/// A while loop. `until` arrives as a `while` with a negated condition.
pub const WhileNode = struct {
    loc: Location,
    condition: Node,
    body: Node,
    /// `begin ... end while cond`: the body runs once before the condition
    /// is first checked.
    do_while: bool = false,
};

/// A `for vars in iterable ... end` loop. The loop variables belong to the
/// enclosing scope; several (`for k, v in hash`) destructure each element.
/// The loop evaluates to `iterable`'s value (or a `break`'s).
pub const ForNode = struct {
    loc: Location,
    vars: []LocalVariableReadNode,
    iterable: Node,
    body: Node,
};

/// `break [value]`: leaves the innermost `while`/`until`/`for` loop, which
/// evaluates to `value` (or `nil`). In a block, it ends the call the block
/// was passed to instead.
pub const BreakNode = struct {
    loc: Location,
    value: ?Node,
};

/// `next [value]`: starts the innermost loop's next iteration, or, in a
/// block, ends this run of the block with `value` (or `nil`).
pub const NextNode = struct {
    loc: Location,
    value: ?Node,
};

/// `redo`: restarts the innermost loop's body without checking its
/// condition again.
pub const RedoNode = struct { loc: Location };

/// A `case`/`when` expression.
pub const CaseNode = struct {
    loc: Location,
    expression: ?Node,
    whens: []WhenNode,
    else_branch: ?Node,
};

/// A single when clause within a CaseNode. A condition may be a `splat`
/// (`when *list`), which matches if any element of `list` does.
pub const WhenNode = struct {
    loc: Location,
    conditions: []Node,
    body: Node,
};

/// Patterns are kept separate from expressions so bindings cannot be
/// evaluated as ordinary variable reads.
pub const Pattern = union(enum) {
    /// Matches when `expr === subject`: a literal (`1`, `"s"`, `nil`), a
    /// range (`1..5`), a constant (`Integer`, `Foo::Bar`), or a pinned
    /// expression (`^x`, `^@ivar`, `^(a + 1)`).
    value: Node,
    /// `name`: matches anything and binds it.
    binding: []const u8,
    /// `_`: matches anything.
    wildcard,
    /// `pattern => name`: matches `pattern`, then binds the subject.
    capture: struct { pattern: *Pattern, name: []const u8 },
    /// `[a, *rest, b]` / `Const[a, b]` / `Const(a, b)`: matches an Array,
    /// or an object whose `deconstruct` returns one. With a `constant`,
    /// the subject must also be `constant === subject`.
    array: struct { constant: ?Node = null, requireds: []Pattern, has_rest: bool, rest: ?[]const u8, posts: []Pattern },
    /// `{x:, y: 1, **rest}` / `Const(x:)`: matches a Hash, or an object
    /// whose `deconstruct_keys` returns one, that has every key.
    hash: struct { constant: ?Node = null, entries: []HashPatternEntry, rest: HashPatternRest = .none },
    /// `[*, x, *post]`: matches an Array with a run of elements matching
    /// `requireds` somewhere in it (the first such run).
    find: struct { constant: ?Node = null, requireds: []Pattern, left: ?[]const u8, right: ?[]const u8 },
    /// `left | right`.
    alternative: struct { left: *Pattern, right: *Pattern },
    unsupported,
};

pub const HashPatternEntry = struct { key: Node, pattern: Pattern };

/// What a hash pattern says about the keys it doesn't name.
pub const HashPatternRest = union(enum) {
    /// No `**`: other keys are allowed (but `{}` alone matches only an
    /// empty Hash).
    none,
    /// `**_`: other keys are allowed and ignored.
    any,
    /// `**name`: binds a Hash of the other keys.
    binding: []const u8,
    /// `**nil`: no other keys are allowed.
    forbidden,
};

/// One `in pattern [if|unless guard] then body` clause.
pub const InClause = struct {
    pattern: Pattern,
    guard: ?Node,
    /// The guard is `unless`: the clause runs when it's falsy.
    guard_unless: bool = false,
    body: Node,
};

/// `case subject in ... end` (pattern matching). One-line matches
/// translate to it too: `subject in pattern` is a single clause whose body
/// is `true`, with an `else` of `false`; `subject => pattern` a single
/// clause whose body is `nil`, with no `else`, so a mismatch raises
/// `NoMatchingPatternError`.
pub const CaseMatchNode = struct {
    loc: Location,
    expression: Node,
    clauses: []InClause,
    else_branch: ?Node,
};

/// A short-circuit `&&` / `and` expression.
pub const AndNode = struct {
    loc: Location,
    left: Node,
    right: Node,
};

/// A short-circuit `||` / `or` expression.
pub const OrNode = struct {
    loc: Location,
    left: Node,
    right: Node,
};

/// A begin/rescue/ensure exception-handling block.
pub const BeginNode = struct {
    loc: Location,
    body: Node,
    rescues: []RescueNode,
    else_branch: ?Node,
    ensure_branch: ?EnsureNode,
};

/// A single rescue clause within a BeginNode.
pub const RescueNode = struct {
    loc: Location,
    exceptions: []Node,
    variable: ?LocalVariableReadNode,
    body: Node,
};

/// An ensure clause within a BeginNode.
pub const EnsureNode = struct {
    loc: Location,
    body: Node,
};

pub const RetryNode = struct { loc: Location };

/// A generic assignment (target = value). Supports destructuring.
pub const AssignmentNode = struct {
    loc: Location,
    target: Node,
    value: Node,
};

/// Multiple assignment, `a, (b, c), *rest, d = value`. Each target is a
/// `local_variable_read`, `instance_variable_read`, `global_variable_read`,
/// `class_variable_read`, a `call` (`recv.name` or `recv[args]`, assigned
/// through `name=` / `[]=`), or a nested `multi_write` with no `value`.
/// `value` is converted to an Array (an Array as itself, anything else as
/// `[value]`), whose elements go to `lefts`, then `rights` from the end,
/// with whatever is between collected into `rest`. The expression's value
/// is `value`'s.
pub const MultiWriteNode = struct {
    loc: Location,
    lefts: []Node,
    /// Whether there's a splat target. Its target is `rest`, or none for a
    /// bare `*`.
    has_rest: bool,
    rest: ?Node,
    rights: []Node,
    /// The right-hand side; `null` for a nested target list.
    value: ?Node,
};

/// The operator of an `OpAssignNode`.
pub const OpAssignOp = union(enum) {
    /// `||=`: assigns only when the current value is falsy.
    or_,
    /// `&&=`: assigns only when the current value is truthy.
    and_,
    /// `+=`, `<<=`, ...: assigns `current op value`.
    binary: BinOp,
    /// An operator that isn't a `BinOp` (e.g. `&&` has none), called as a
    /// method on the current value.
    method: []const u8,
};

/// A compound assignment that can't be desugared into a plain write: any
/// `||=`/`&&=` (which may skip the write), and any `op=` on a `call`
/// target (`recv[i] += 1`, `obj.count += 1`), whose receiver and index
/// must be evaluated only once. `target` is a `local_variable_read`,
/// `instance_variable_read`, `global_variable_read`, or a `call` read
/// (`recv[args]` / `recv.name`) written back through `[]=` / `name=`. The
/// expression's value is the target's final value.
pub const OpAssignNode = struct {
    loc: Location,
    target: Node,
    op: OpAssignOp,
    value: Node,
};

/// A no-op placeholder for unsupported or empty nodes.
pub const NoOpNode = struct {
    loc: Location,
};

//------------------------------------------------------------------------------
// Node constructors
//------------------------------------------------------------------------------

/// Build a `Node` wrapper around an arena-allocated concrete node.
pub fn makeNode(arena: AstArena, n: anytype) Node {
    const T = @TypeOf(n);
    const ptr = arena.create(T);
    ptr.* = n;

    switch (T) {
        ProgramNode => return .{ .program = ptr },
        StatementsNode => return .{ .statements = ptr },
        IntegerLiteralNode => return .{ .integer_literal = ptr },
        FloatLiteralNode => return .{ .float_literal = ptr },
        StringLiteralNode => return .{ .string_literal = ptr },
        SymbolLiteralNode => return .{ .symbol_literal = ptr },
        ArrayLiteralNode => return .{ .array_literal = ptr },
        HashLiteralNode => return .{ .hash_literal = ptr },
        TrueNode => return .{ .true_literal = ptr },
        FalseNode => return .{ .false_literal = ptr },
        NilNode => return .{ .nil_literal = ptr },
        LocalVariableReadNode => return .{ .local_variable_read = ptr },
        LocalVariableWriteNode => return .{ .local_variable_write = ptr },
        InstanceVariableReadNode => return .{ .instance_variable_read = ptr },
        InstanceVariableWriteNode => return .{ .instance_variable_write = ptr },
        ClassVariableReadNode => return .{ .class_variable_read = ptr },
        ClassVariableWriteNode => return .{ .class_variable_write = ptr },
        GlobalVariableReadNode => return .{ .global_variable_read = ptr },
        GlobalVariableWriteNode => return .{ .global_variable_write = ptr },
        ConstantReadNode => return .{ .constant_read = ptr },
        ConstantWriteNode => return .{ .constant_write = ptr },
        ConstantPathWriteNode => return .{ .constant_path_write = ptr },
        AliasNode => return .{ .alias = ptr },
        SelfNode => return .{ .self = ptr },
        BinaryNode => return .{ .binary = ptr },
        UnaryNode => return .{ .unary = ptr },
        IndexNode => return .{ .index = ptr },
        RangeNode => return .{ .range = ptr },
        SplatNode => return .{ .splat = ptr },
        DefNode => return .{ .def = ptr },
        ClassDefNode => return .{ .class_def = ptr },
        ModuleDefNode => return .{ .module_def = ptr },
        CallNode => return .{ .call = ptr },
        BlockNode => return .{ .block = ptr },
        ReturnNode => return .{ .return_node = ptr },
        YieldNode => return .{ .yield_node = ptr },
        SuperNode => return .{ .super_node = ptr },
        IfNode => return .{ .if_node = ptr },
        UnlessNode => return .{ .unless_node = ptr },
        WhileNode => return .{ .while_node = ptr },
        ForNode => return .{ .for_node = ptr },
        CaseNode => return .{ .case_node = ptr },
        WhenNode => return .{ .when_node = ptr },
        CaseMatchNode => return .{ .case_match_node = ptr },
        AndNode => return .{ .and_node = ptr },
        OrNode => return .{ .or_node = ptr },
        BeginNode => return .{ .begin = ptr },
        RescueNode => return .{ .rescue = ptr },
        EnsureNode => return .{ .ensure = ptr },
        RetryNode => return .{ .retry = ptr },
        AssignmentNode => return .{ .assignment = ptr },
        BreakNode => return .{ .break_node = ptr },
        NextNode => return .{ .next_node = ptr },
        RedoNode => return .{ .redo_node = ptr },
        MultiWriteNode => return .{ .multi_write = ptr },
        OpAssignNode => return .{ .op_assign = ptr },
        NoOpNode => return .{ .no_op = ptr },
        else => @compileError("Unsupported AST node type: " ++ @typeName(T)),
    }
}

//------------------------------------------------------------------------------
// Named factory helpers
//------------------------------------------------------------------------------

/// Build a ProgramNode and wrap it as a Node.
pub fn makeProgram(arena: AstArena, statements: []Node) Node {
    return makeNode(arena, ProgramNode{ .loc = Location.none(), .statements = statements });
}

/// Build a StatementsNode and wrap it as a Node.
pub fn makeStatements(arena: AstArena, statements: []Node) Node {
    return makeNode(arena, StatementsNode{ .loc = Location.none(), .statements = statements });
}

/// Build an IntegerLiteralNode and wrap it as a Node.
pub fn makeInteger(arena: AstArena, value: i64) Node {
    return makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = value });
}

/// Build a FloatLiteralNode and wrap it as a Node.
pub fn makeFloat(arena: AstArena, value: f64) Node {
    return makeNode(arena, FloatLiteralNode{ .loc = Location.none(), .value = value });
}

/// Build a StringLiteralNode and wrap it as a Node.
pub fn makeString(arena: AstArena, value: []const u8) Node {
    return makeNode(arena, StringLiteralNode{ .loc = Location.none(), .value = value });
}

/// Build a SymbolLiteralNode and wrap it as a Node.
pub fn makeSymbol(arena: AstArena, value: []const u8) Node {
    return makeNode(arena, SymbolLiteralNode{ .loc = Location.none(), .value = value });
}

/// Build a TrueNode and wrap it as a Node.
pub fn makeTrue(arena: AstArena) Node {
    return makeNode(arena, TrueNode{ .loc = Location.none() });
}

/// Build a FalseNode and wrap it as a Node.
pub fn makeFalse(arena: AstArena) Node {
    return makeNode(arena, FalseNode{ .loc = Location.none() });
}

/// Build a NilNode and wrap it as a Node.
pub fn makeNil(arena: AstArena) Node {
    return makeNode(arena, NilNode{ .loc = Location.none() });
}

/// Build an ArrayLiteralNode and wrap it as a Node.
pub fn makeArray(arena: AstArena, elements: []Node) Node {
    return makeNode(arena, ArrayLiteralNode{ .loc = Location.none(), .elements = elements });
}

/// Build a HashLiteralNode and wrap it as a Node.
pub fn makeHash(arena: AstArena, elements: []HashPair) Node {
    return makeNode(arena, HashLiteralNode{ .loc = Location.none(), .elements = elements });
}

/// Build a BinaryNode and wrap it as a Node.
pub fn makeBinary(arena: AstArena, op: BinOp, left: Node, right: Node) Node {
    return makeNode(arena, BinaryNode{ .loc = Location.none(), .op = op, .left = left, .right = right });
}

/// Build an UnaryNode and wrap it as a Node.
pub fn makeUnary(arena: AstArena, op: UnOp, operand: Node) Node {
    return makeNode(arena, UnaryNode{ .loc = Location.none(), .op = op, .operand = operand });
}

/// Build an IndexNode and wrap it as a Node.
pub fn makeIndex(arena: AstArena, object: Node, index: Node) Node {
    return makeNode(arena, IndexNode{ .loc = Location.none(), .object = object, .index = index });
}

/// Build a SplatNode (`*value`) and wrap it as a Node.
pub fn makeSplat(arena: AstArena, val: Node) Node {
    return makeNode(arena, SplatNode{ .loc = Location.none(), .value = val });
}

/// Build a RangeNode and wrap it as a Node.
pub fn makeRange(arena: AstArena, start: Node, end: Node, inclusive: bool) Node {
    return makeNode(arena, RangeNode{ .loc = Location.none(), .start = start, .end = end, .inclusive = inclusive });
}

/// Build a LocalVariableReadNode and wrap it as a Node.
pub fn makeLocalVarRead(arena: AstArena, name: []const u8) Node {
    return makeNode(arena, LocalVariableReadNode{ .loc = Location.none(), .name = name });
}

/// Build a LocalVariableWriteNode and wrap it as a Node.
pub fn makeLocalVarWrite(arena: AstArena, name: []const u8, value: Node) Node {
    return makeNode(arena, LocalVariableWriteNode{ .loc = Location.none(), .name = name, .value = value });
}

/// Build an InstanceVariableReadNode and wrap it as a Node.
pub fn makeInstanceVarRead(arena: AstArena, name: []const u8) Node {
    return makeNode(arena, InstanceVariableReadNode{ .loc = Location.none(), .name = name });
}

/// Build an InstanceVariableWriteNode and wrap it as a Node.
pub fn makeInstanceVarWrite(arena: AstArena, name: []const u8, value: Node) Node {
    return makeNode(arena, InstanceVariableWriteNode{ .loc = Location.none(), .name = name, .value = value });
}

/// Build a ClassVariableReadNode and wrap it as a Node.
pub fn makeClassVarRead(arena: AstArena, name: []const u8) Node {
    return makeNode(arena, ClassVariableReadNode{ .loc = Location.none(), .name = name });
}

/// Build a GlobalVariableReadNode and wrap it as a Node.
pub fn makeGlobalVarRead(arena: AstArena, name: []const u8) Node {
    return makeNode(arena, GlobalVariableReadNode{ .loc = Location.none(), .name = name });
}

/// Build a GlobalVariableWriteNode and wrap it as a Node.
pub fn makeGlobalVarWrite(arena: AstArena, name: []const u8, value: Node) Node {
    return makeNode(arena, GlobalVariableWriteNode{ .loc = Location.none(), .name = name, .value = value });
}

/// Build a ConstantReadNode and wrap it as a Node.
pub fn makeConstantRead(arena: AstArena, name: []const u8) Node {
    return makeNode(arena, ConstantReadNode{ .loc = Location.none(), .name = name });
}

/// Build a SelfNode and wrap it as a Node.
pub fn makeSelf(arena: AstArena) Node {
    return makeNode(arena, SelfNode{ .loc = Location.none() });
}

/// Build a DefNode and wrap it as a Node.
pub fn makeDef(arena: AstArena, name: []const u8, params: []ParameterNode, body: Node) Node {
    return makeNode(arena, DefNode{ .loc = Location.none(), .name = name, .params = params, .body = body });
}

pub fn makeSingletonDef(arena: AstArena, name: []const u8, params: []ParameterNode, body: Node) Node {
    return makeNode(arena, DefNode{ .loc = Location.none(), .name = name, .params = params, .body = body, .kind = .singleton });
}

/// Build a ClassDefNode and wrap it as a Node.
pub fn makeClassDef(arena: AstArena, name: []const u8, superclass: ?Node, body: Node) Node {
    return makeNode(arena, ClassDefNode{ .loc = Location.none(), .name = name, .superclass = superclass, .body = body });
}

/// Build a ModuleDefNode and wrap it as a Node.
pub fn makeModuleDef(arena: AstArena, name: []const u8, body: Node) Node {
    return makeNode(arena, ModuleDefNode{ .loc = Location.none(), .name = name, .body = body });
}

/// Build a CallNode and wrap it as a Node.
pub fn makeCall(arena: AstArena, receiver: ?Node, method: []const u8, args: []Node, block: ?Node) Node {
    return makeNode(arena, CallNode{ .loc = Location.none(), .receiver = receiver, .method = method, .args = args, .block = block });
}

/// Build a BlockNode and wrap it as a Node.
pub fn makeBlock(arena: AstArena, params: []ParameterNode, body: Node) Node {
    return makeNode(arena, BlockNode{ .loc = Location.none(), .params = params, .body = body });
}

/// Build a ReturnNode and wrap it as a Node.
pub fn makeReturn(arena: AstArena, value: ?Node) Node {
    return makeNode(arena, ReturnNode{ .loc = Location.none(), .value = value });
}

/// Build a YieldNode and wrap it as a Node.
pub fn makeYield(arena: AstArena, args: []Node) Node {
    return makeNode(arena, YieldNode{ .loc = Location.none(), .args = args });
}

pub fn makeSuper(arena: AstArena, args: []Node, block: ?Node, forward_args: bool) Node {
    return makeNode(arena, SuperNode{ .loc = Location.none(), .args = args, .block = block, .forward_args = forward_args });
}

/// Build an IfNode and wrap it as a Node.
pub fn makeIf(arena: AstArena, condition: Node, then_branch: Node, elsif_branches: []ElsifBranch, else_branch: ?Node) Node {
    return makeNode(arena, IfNode{ .loc = Location.none(), .condition = condition, .then_branch = then_branch, .elsif_branches = elsif_branches, .else_branch = else_branch });
}

/// Build an UnlessNode and wrap it as a Node.
pub fn makeUnless(arena: AstArena, condition: Node, then_branch: Node, else_branch: ?Node) Node {
    return makeNode(arena, UnlessNode{ .loc = Location.none(), .condition = condition, .then_branch = then_branch, .else_branch = else_branch });
}

/// Build a WhileNode and wrap it as a Node.
pub fn makeWhile(arena: AstArena, condition: Node, body: Node) Node {
    return makeNode(arena, WhileNode{ .loc = Location.none(), .condition = condition, .body = body });
}

/// Build a ForNode and wrap it as a Node.
pub fn makeFor(arena: AstArena, vars: []LocalVariableReadNode, iterable: Node, body: Node) Node {
    return makeNode(arena, ForNode{ .loc = Location.none(), .vars = vars, .iterable = iterable, .body = body });
}

/// Build a CaseNode and wrap it as a Node.
pub fn makeCase(arena: AstArena, expression: ?Node, whens: []WhenNode, else_branch: ?Node) Node {
    return makeNode(arena, CaseNode{ .loc = Location.none(), .expression = expression, .whens = whens, .else_branch = else_branch });
}

/// Build a WhenNode and wrap it as a Node.
pub fn makeWhen(arena: AstArena, conditions: []Node, body: Node) Node {
    return makeNode(arena, WhenNode{ .loc = Location.none(), .conditions = conditions, .body = body });
}

/// Build an AndNode and wrap it as a Node.
pub fn makeAnd(arena: AstArena, left: Node, right: Node) Node {
    return makeNode(arena, AndNode{ .loc = Location.none(), .left = left, .right = right });
}

/// Build an OrNode and wrap it as a Node.
pub fn makeOr(arena: AstArena, left: Node, right: Node) Node {
    return makeNode(arena, OrNode{ .loc = Location.none(), .left = left, .right = right });
}

/// Build a BeginNode and wrap it as a Node.
pub fn makeBegin(arena: AstArena, body: Node, rescues: []RescueNode, else_branch: ?Node, ensure_branch: ?EnsureNode) Node {
    return makeNode(arena, BeginNode{ .loc = Location.none(), .body = body, .rescues = rescues, .else_branch = else_branch, .ensure_branch = ensure_branch });
}

/// Build a RescueNode and wrap it as a Node.
pub fn makeRescue(arena: AstArena, exceptions: []Node, variable: ?LocalVariableReadNode, body: Node) Node {
    return makeNode(arena, RescueNode{ .loc = Location.none(), .exceptions = exceptions, .variable = variable, .body = body });
}

/// Build an EnsureNode and wrap it as a Node.
pub fn makeEnsure(arena: AstArena, body: Node) Node {
    return makeNode(arena, EnsureNode{ .loc = Location.none(), .body = body });
}

/// Build an AssignmentNode and wrap it as a Node.
pub fn makeAssignment(arena: AstArena, target: Node, value: Node) Node {
    return makeNode(arena, AssignmentNode{ .loc = Location.none(), .target = target, .value = value });
}

/// Build a NoOpNode and wrap it as a Node.
pub fn makeNoOp(arena: AstArena) Node {
    return makeNode(arena, NoOpNode{ .loc = Location.none() });
}

//------------------------------------------------------------------------------
// Pretty-print (for debugging)
//------------------------------------------------------------------------------

/// Write a human-readable representation of a node tree to a writer.
pub fn print(node: Node, writer: anytype, indent: usize) !void {
    const spaces = "  ";
    for (0..indent) |_| try writer.writeAll(spaces);

    switch (node) {
        .program => |n| {
            try writer.print("Program\n", .{});
            for (n.statements) |stmt| try print(stmt, writer, indent + 1);
        },
        .statements => |n| {
            try writer.print("Statements\n", .{});
            for (n.statements) |stmt| try print(stmt, writer, indent + 1);
        },
        .integer_literal => |n| try writer.print("Integer({d})\n", .{n.value}),
        .float_literal => |n| try writer.print("Float({d})\n", .{n.value}),
        .string_literal => |n| try writer.print("String(\"{s}\")\n", .{n.value}),
        .symbol_literal => |n| try writer.print(":{s}\n", .{n.value}),
        .array_literal => |n| {
            try writer.print("Array\n", .{});
            for (n.elements) |el| try print(el, writer, indent + 1);
        },
        .hash_literal => |n| {
            try writer.print("Hash\n", .{});
            for (n.elements) |el| {
                for (0..indent + 1) |_| try writer.writeAll(spaces);
                try writer.print("=>\n", .{});
                try print(el.key, writer, indent + 2);
                try print(el.value, writer, indent + 2);
            }
        },
        .true_literal => try writer.print("true\n", .{}),
        .false_literal => try writer.print("false\n", .{}),
        .nil_literal => try writer.print("nil\n", .{}),
        .local_variable_read => |n| try writer.print("LocalVarRead({s})\n", .{n.name}),
        .local_variable_write => |n| {
            try writer.print("LocalVarWrite({s})\n", .{n.name});
            try print(n.value, writer, indent + 1);
        },
        .instance_variable_read => |n| try writer.print("IVarRead({s})\n", .{n.name}),
        .instance_variable_write => |n| {
            try writer.print("IVarWrite({s})\n", .{n.name});
            try print(n.value, writer, indent + 1);
        },
        .class_variable_read => |n| try writer.print("CVarRead({s})\n", .{n.name}),
        .class_variable_write => |n| {
            try writer.print("CVarWrite({s})\n", .{n.name});
            try print(n.value, writer, indent + 1);
        },
        .global_variable_read => |n| try writer.print("GVarRead({s})\n", .{n.name}),
        .global_variable_write => |n| {
            try writer.print("GVarWrite({s})\n", .{n.name});
            try print(n.value, writer, indent + 1);
        },
        .constant_read => |n| try writer.print("ConstRead({s})\n", .{n.name}),
        .constant_write => |n| {
            try writer.print("ConstWrite({s})\n", .{n.name});
            try print(n.value, writer, indent + 1);
        },
        .constant_path_write => |n| {
            try writer.print("ConstPathWrite({s})\n", .{n.name});
            if (n.parent) |p| try print(p, writer, indent + 1);
            try print(n.value, writer, indent + 1);
        },
        .alias => |n| try writer.print("Alias({s}, {s})\n", .{ n.new_name, n.old_name }),
        .self => try writer.print("self\n", .{}),
        .binary => |n| {
            try writer.print("Binary({s})\n", .{@tagName(n.op)});
            try print(n.left, writer, indent + 1);
            try print(n.right, writer, indent + 1);
        },
        .unary => |n| {
            try writer.print("Unary({s})\n", .{@tagName(n.op)});
            try print(n.operand, writer, indent + 1);
        },
        .index => |n| {
            try writer.print("Index\n", .{});
            try print(n.object, writer, indent + 1);
            try print(n.index, writer, indent + 1);
        },
        .range => |n| {
            const delim = if (n.inclusive) ".." else "...";
            try writer.print("Range({s})\n", .{delim});
            try print(n.start, writer, indent + 1);
            try print(n.end, writer, indent + 1);
        },
        .splat => |n| {
            try writer.print("Splat\n", .{});
            try print(n.value, writer, indent + 1);
        },
        .def => |n| {
            try writer.print("Def({s})\n", .{n.name});
            for (n.params) |p| {
                for (0..indent + 1) |_| try writer.writeAll(spaces);
                try writer.print("Param({s})\n", .{p.name});
            }
            try print(n.body, writer, indent + 1);
        },
        .class_def => |n| {
            try writer.print("ClassDef({s})\n", .{n.name});
            if (n.superclass) |sc| try print(sc, writer, indent + 1);
            try print(n.body, writer, indent + 1);
        },
        .module_def => |n| {
            try writer.print("ModuleDef({s})\n", .{n.name});
            try print(n.body, writer, indent + 1);
        },
        .call => |n| {
            try writer.print("Call({s})\n", .{n.method});
            if (n.receiver) |r| try print(r, writer, indent + 1);
            for (n.args) |a| try print(a, writer, indent + 1);
            if (n.block) |b| try print(b, writer, indent + 1);
        },
        .block => |n| {
            try writer.print("Block\n", .{});
            try print(n.body, writer, indent + 1);
        },
        .return_node => |n| {
            try writer.print("Return\n", .{});
            if (n.value) |v| try print(v, writer, indent + 1);
        },
        .yield_node => |n| {
            try writer.print("Yield\n", .{});
            for (n.args) |a| try print(a, writer, indent + 1);
        },
        .super_node => |n| {
            try writer.print("Super({s})\n", .{if (n.forward_args) "forward" else "explicit"});
            for (n.args) |a| try print(a, writer, indent + 1);
            if (n.block) |b| try print(b, writer, indent + 1);
        },
        .if_node => |n| {
            try writer.print("If\n", .{});
            try print(n.condition, writer, indent + 1);
            try print(n.then_branch, writer, indent + 1);
            for (n.elsif_branches) |eb| {
                try print(eb.condition, writer, indent + 1);
                try print(eb.body, writer, indent + 1);
            }
            if (n.else_branch) |e| try print(e, writer, indent + 1);
        },
        .unless_node => |n| {
            try writer.print("Unless\n", .{});
            try print(n.condition, writer, indent + 1);
            try print(n.then_branch, writer, indent + 1);
            if (n.else_branch) |e| try print(e, writer, indent + 1);
        },
        .while_node => |n| {
            try writer.print("While\n", .{});
            try print(n.condition, writer, indent + 1);
            try print(n.body, writer, indent + 1);
        },
        .for_node => |n| {
            try writer.print("For\n", .{});
            try print(n.iterable, writer, indent + 1);
            try print(n.body, writer, indent + 1);
        },
        .case_node => |n| {
            try writer.print("Case\n", .{});
            if (n.expression) |e| try print(e, writer, indent + 1);
            for (n.whens) |*w| try print(.{ .when_node = w }, writer, indent + 1);
            if (n.else_branch) |e| try print(e, writer, indent + 1);
        },
        .when_node => |n| {
            try writer.print("When\n", .{});
            for (n.conditions) |c| try print(c, writer, indent + 1);
            try print(n.body, writer, indent + 1);
        },
        .case_match_node => |n| {
            try writer.print("CaseMatch\n", .{});
            try print(n.expression, writer, indent + 1);
            for (n.clauses) |clause| try print(clause.body, writer, indent + 1);
            if (n.else_branch) |e| try print(e, writer, indent + 1);
        },
        .and_node => |n| {
            try writer.print("And\n", .{});
            try print(n.left, writer, indent + 1);
            try print(n.right, writer, indent + 1);
        },
        .or_node => |n| {
            try writer.print("Or\n", .{});
            try print(n.left, writer, indent + 1);
            try print(n.right, writer, indent + 1);
        },
        .begin => |n| {
            try writer.print("Begin\n", .{});
            try print(n.body, writer, indent + 1);
        },
        .rescue => |n| {
            try writer.print("Rescue\n", .{});
            try print(n.body, writer, indent + 1);
        },
        .ensure => |n| {
            try writer.print("Ensure\n", .{});
            try print(n.body, writer, indent + 1);
        },
        .retry => try writer.print("Retry\n", .{}),
        .assignment => |n| {
            try writer.print("Assign\n", .{});
            try print(n.target, writer, indent + 1);
            try print(n.value, writer, indent + 1);
        },
        .break_node => |n| {
            try writer.print("Break\n", .{});
            if (n.value) |v| try print(v, writer, indent + 1);
        },
        .next_node => |n| {
            try writer.print("Next\n", .{});
            if (n.value) |v| try print(v, writer, indent + 1);
        },
        .redo_node => try writer.print("Redo\n", .{}),
        .multi_write => |n| {
            try writer.print("MultiWrite\n", .{});
            for (n.lefts) |t| try print(t, writer, indent + 1);
            if (n.rest) |r| try print(r, writer, indent + 1);
            for (n.rights) |t| try print(t, writer, indent + 1);
            if (n.value) |v| try print(v, writer, indent + 1);
        },
        .op_assign => |n| {
            try writer.print("OpAssign\n", .{});
            try print(n.target, writer, indent + 1);
            try print(n.value, writer, indent + 1);
        },
        .no_op => try writer.print("NoOp\n", .{}),
    }
}

test "x = 1 + 2 built via helpers" {
    var ast_obj = Ast.init(std.testing.allocator);
    defer ast_obj.deinit();
    const arena = ast_obj.toArena();

    const one = makeInteger(arena, 1);
    const two = makeInteger(arena, 2);
    const sum = makeBinary(arena, .add, one, two);
    const target = makeLocalVarRead(arena, "x");
    const assign = makeAssignment(arena, target, sum);
    ast_obj.root = assign;

    try std.testing.expect(std.meta.activeTag(assign) == .assignment);
    try std.testing.expectEqual(@as(i64, 1), assign.assignment.value.binary.left.integer_literal.value);
    try std.testing.expectEqual(@as(i64, 2), assign.assignment.value.binary.right.integer_literal.value);
    try std.testing.expectEqual(BinOp.add, assign.assignment.value.binary.op);
    try std.testing.expectEqualStrings("x", assign.assignment.target.local_variable_read.name);
}

test "complex nested expression with helpers" {
    var ast_obj = Ast.init(std.testing.allocator);
    defer ast_obj.deinit();
    const arena = ast_obj.toArena();

    const x_read = makeLocalVarRead(arena, "x");
    const y_read = makeLocalVarRead(arena, "y");
    const z_read = makeLocalVarRead(arena, "z");
    const one = makeInteger(arena, 1);

    const sum = makeBinary(arena, .add, x_read, y_read);
    const diff = makeBinary(arena, .sub, z_read, one);
    const product = makeBinary(arena, .mul, sum, diff);

    const target = makeLocalVarRead(arena, "result");
    const assign = makeAssignment(arena, target, product);
    ast_obj.root = assign;

    try std.testing.expect(std.meta.activeTag(assign) == .assignment);
    try std.testing.expect(std.meta.activeTag(assign.assignment.value) == .binary);
    try std.testing.expectEqual(BinOp.mul, assign.assignment.value.binary.op);
    try std.testing.expect(std.meta.activeTag(assign.assignment.value.binary.left) == .binary);
    try std.testing.expectEqual(BinOp.add, assign.assignment.value.binary.left.binary.op);
    try std.testing.expect(std.meta.activeTag(assign.assignment.value.binary.right) == .binary);
    try std.testing.expectEqual(BinOp.sub, assign.assignment.value.binary.right.binary.op);
    try std.testing.expectEqualStrings("x", assign.assignment.value.binary.left.binary.left.local_variable_read.name);
    try std.testing.expectEqualStrings("y", assign.assignment.value.binary.left.binary.right.local_variable_read.name);
    try std.testing.expectEqualStrings("z", assign.assignment.value.binary.right.binary.left.local_variable_read.name);
    try std.testing.expectEqual(@as(i64, 1), assign.assignment.value.binary.right.binary.right.integer_literal.value);
}

test "factory helpers produce correct node types" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = AstArena.init(arena_impl.allocator());

    try std.testing.expect(std.meta.activeTag(makeInteger(arena, 42)) == .integer_literal);
    try std.testing.expect(std.meta.activeTag(makeFloat(arena, 3.14)) == .float_literal);
    try std.testing.expect(std.meta.activeTag(makeString(arena, "hi")) == .string_literal);
    try std.testing.expect(std.meta.activeTag(makeSymbol(arena, "foo")) == .symbol_literal);
    try std.testing.expect(std.meta.activeTag(makeTrue(arena)) == .true_literal);
    try std.testing.expect(std.meta.activeTag(makeFalse(arena)) == .false_literal);
    try std.testing.expect(std.meta.activeTag(makeNil(arena)) == .nil_literal);
    try std.testing.expect(std.meta.activeTag(makeLocalVarRead(arena, "x")) == .local_variable_read);
    try std.testing.expect(std.meta.activeTag(makeBinary(arena, .add, makeInteger(arena, 1), makeInteger(arena, 2))) == .binary);
    try std.testing.expect(std.meta.activeTag(makeUnary(arena, .neg, makeInteger(arena, 1))) == .unary);
    try std.testing.expect(std.meta.activeTag(makeNoOp(arena)) == .no_op);
    try std.testing.expect(std.meta.activeTag(makeSelf(arena)) == .self);
    try std.testing.expect(std.meta.activeTag(makeAssignment(arena, makeLocalVarRead(arena, "x"), makeInteger(arena, 1))) == .assignment);
}

//------------------------------------------------------------------------------
// Tests

test "AST node creation" {
    const gpa = std.testing.allocator;
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();

    const arena = AstArena.init(arena_impl.allocator());

    const forty_two = makeNode(arena, IntegerLiteralNode{
        .loc = Location.none(),
        .value = 42,
    });

    try std.testing.expect(std.meta.activeTag(forty_two) == .integer_literal);
    try std.testing.expectEqual(@as(i64, 42), forty_two.integer_literal.value);
}

test "AST expression nodes" {
    const gpa = std.testing.allocator;
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();

    const arena = AstArena.init(arena_impl.allocator());

    const one = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = 1 });
    const two = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = 2 });

    const binary = makeNode(arena, BinaryNode{
        .loc = Location.none(),
        .op = .add,
        .left = one,
        .right = two,
    });

    try std.testing.expect(std.meta.activeTag(binary) == .binary);
    try std.testing.expectEqual(BinOp.add, binary.binary.op);
}

test "AST renamed nodes" {
    const gpa = std.testing.allocator;
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();

    const arena = AstArena.init(arena_impl.allocator());

    const int_node = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = 1 });
    const args = arena.alloc(Node, 1);
    args[0] = int_node;

    const call = makeNode(arena, CallNode{
        .loc = Location.none(),
        .receiver = null,
        .method = "puts",
        .args = args,
        .block = null,
    });

    try std.testing.expect(std.meta.activeTag(call) == .call);
    try std.testing.expectEqualStrings("puts", call.call.method);
}

//------------------------------------------------------------------------------
// Stress & memory-leak tests
//------------------------------------------------------------------------------

test "Ast.init / deinit with empty AST" {
    var ast = Ast.init(std.testing.allocator);
    defer ast.deinit();

    try std.testing.expect(ast.root == null);
}

test "Ast.init / deinit with single node" {
    var ast = Ast.init(std.testing.allocator);
    defer ast.deinit();

    const node = makeNode(ast.toArena(), IntegerLiteralNode{ .loc = Location.none(), .value = 42 });
    ast.root = node;

    try std.testing.expect(ast.root != null);
    try std.testing.expectEqual(@as(i64, 42), ast.root.?.integer_literal.value);
}

test "Ast.init / deinit with 1000 nodes — no leak" {
    var ast = Ast.init(std.testing.allocator);
    defer ast.deinit();

    const arena = ast.toArena();

    // Build 1000 nested binary expressions: ((((1 + 2) + 3) + 4) + ...)
    var current = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = 1 });
    var i: usize = 2;
    while (i <= 1000) : (i += 1) {
        const right = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = @as(i64, @intCast(i)) });
        current = makeNode(arena, BinaryNode{
            .loc = Location.none(),
            .op = .add,
            .left = current,
            .right = right,
        });
    }

    ast.root = current;
    try std.testing.expect(ast.root != null);
    // deinit in defer frees all 1000+ nodes without per-node cleanup
}

test "Ast.init / deinit with 2000 nodes — no leak" {
    var ast = Ast.init(std.testing.allocator);
    defer ast.deinit();

    const arena = ast.toArena();

    var current = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = 0 });
    var i: usize = 1;
    while (i < 2000) : (i += 1) {
        const right = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = @as(i64, @intCast(i)) });
        current = makeNode(arena, BinaryNode{
            .loc = Location.none(),
            .op = .add,
            .left = current,
            .right = right,
        });
    }

    ast.root = current;
}

test "Ast.init / deinit with mixed node types — no leak" {
    var ast = Ast.init(std.testing.allocator);
    defer ast.deinit();

    const arena = ast.toArena();

    const elements = arena.alloc(Node, 100);
    for (elements, 0..) |*el, i| {
        const idx: i64 = @intCast(i);
        el.* = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = idx });
    }

    const hash_pairs = arena.alloc(HashPair, 50);
    for (hash_pairs, 0..) |*hp, i| {
        const idx: i64 = @intCast(i);
        hp.* = .{
            .key = makeNode(arena, SymbolLiteralNode{ .loc = Location.none(), .value = &[_]u8{@intCast(97 + @rem(i, 26))} }),
            .value = makeNode(arena, FloatLiteralNode{ .loc = Location.none(), .value = @as(f64, @floatFromInt(idx)) }),
        };
    }

    ast.root = makeNode(arena, ProgramNode{
        .loc = Location.none(),
        .statements = elements,
    });
}

test "Ast multiple init/deinit cycles — no leak" {
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        var ast = Ast.init(std.testing.allocator);
        defer ast.deinit();

        const arena = ast.toArena();
        var current = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = 0 });
        var j: usize = 0;
        while (j < 100) : (j += 1) {
            current = makeNode(arena, BinaryNode{
                .loc = Location.none(),
                .op = .sub,
                .left = current,
                .right = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = @as(i64, @intCast(j)) }),
            });
        }
        ast.root = current;
        // deinit via defer each iteration
    }
}

//------------------------------------------------------------------------------
// Stress tests (10 000+ nodes)
//------------------------------------------------------------------------------

test "stress 10_000 nodes — no leak" {
    var ast = Ast.init(std.testing.allocator);
    defer ast.deinit();

    const arena = ast.toArena();

    var current = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = 1 });
    var i: usize = 2;
    while (i <= 10_000) : (i += 1) {
        const right = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = @as(i64, @intCast(i)) });
        current = makeNode(arena, BinaryNode{
            .loc = Location.none(),
            .op = .add,
            .left = current,
            .right = right,
        });
    }

    ast.root = current;
    try std.testing.expect(ast.root != null);
}

test "stress 50_000 nodes — no leak" {
    var ast = Ast.init(std.testing.allocator);
    defer ast.deinit();

    const arena = ast.toArena();

    var current = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = 0 });
    var i: usize = 1;
    while (i < 50_000) : (i += 1) {
        const right = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = @as(i64, @intCast(i)) });
        current = makeNode(arena, BinaryNode{
            .loc = Location.none(),
            .op = .add,
            .left = current,
            .right = right,
        });
    }

    ast.root = current;
}

test "stress 100_000 nodes — no leak" {
    var ast = Ast.init(std.testing.allocator);
    defer ast.deinit();

    const arena = ast.toArena();

    var current = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = 0 });
    var i: usize = 1;
    while (i < 100_000) : (i += 1) {
        const right = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = @as(i64, @intCast(i)) });
        current = makeNode(arena, BinaryNode{
            .loc = Location.none(),
            .op = .add,
            .left = current,
            .right = right,
        });
    }

    ast.root = current;
}

test "stress mixed 10_000 nodes — no leak" {
    var ast = Ast.init(std.testing.allocator);
    defer ast.deinit();

    const arena = ast.toArena();

    // Build 10_000 statements: integer literals in an array, hash pairs,
    // method calls, defs, and control flow nodes — exercises every alloc path.
    const elements = arena.alloc(Node, 8_000);
    for (elements, 0..) |*el, i| {
        const idx: i64 = @intCast(i);
        el.* = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = idx });
    }

    const hash_pairs = arena.alloc(HashPair, 1_000);
    for (hash_pairs, 0..) |*hp, i| {
        const idx: i64 = @intCast(i);
        hp.* = .{
            .key = makeNode(arena, SymbolLiteralNode{ .loc = Location.none(), .value = &[_]u8{@intCast(97 + @rem(i, 26))} }),
            .value = makeNode(arena, FloatLiteralNode{ .loc = Location.none(), .value = @as(f64, @floatFromInt(idx)) }),
        };
    }

    // Build a deep class definition with method calls inside
    const body_stmts = arena.alloc(Node, 1_000);
    for (body_stmts, 0..) |*stmt, i| {
        const idx: i64 = @intCast(i);
        const receiver = makeNode(arena, SelfNode{ .loc = Location.none() });
        const arg = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = idx });
        const args = arena.alloc(Node, 1);
        args[0] = arg;
        stmt.* = makeNode(arena, CallNode{
            .loc = Location.none(),
            .receiver = receiver,
            .method = "puts",
            .args = args,
            .block = null,
        });
    }

    const def_body = makeNode(arena, StatementsNode{ .loc = Location.none(), .statements = body_stmts });
    const params = arena.alloc(ParameterNode, 0);
    const def_node = makeNode(arena, DefNode{
        .loc = Location.none(),
        .name = "run",
        .params = params,
        .body = def_body,
    });

    const class_body_stmts = arena.alloc(Node, 1);
    class_body_stmts[0] = def_node;
    const class_body = makeNode(arena, StatementsNode{ .loc = Location.none(), .statements = class_body_stmts });
    _ = makeNode(arena, ClassDefNode{
        .loc = Location.none(),
        .name = "App",
        .superclass = null,
        .body = class_body,
    });

    ast.root = makeNode(arena, ProgramNode{
        .loc = Location.none(),
        .statements = elements,
    });

    try std.testing.expect(ast.root != null);
}

//------------------------------------------------------------------------------
// Memory profiling tests
//------------------------------------------------------------------------------

test "profile 10_000 node AST memory footprint" {
    var ast = Ast.init(std.testing.allocator);
    defer ast.deinit();

    const arena = ast.toArena();

    // Build ~10_000 nodes: 5_000 integer literals + 5_000 float literals
    {
        var idx: usize = 0;
        while (idx < 5_000) : (idx += 1) {
            _ = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = @as(i64, @intCast(idx)) });
        }
        while (idx < 10_000) : (idx += 1) {
            _ = makeNode(arena, FloatLiteralNode{ .loc = Location.none(), .value = @as(f64, @floatFromInt(@as(i64, @intCast(idx)))) });
        }
    }

    // queryCapacity returns total bytes allocated by the arena
    const total_bytes = ast.arena.queryCapacity();
    // Each node is ~16-48 bytes; 10_000 nodes should be well under 2 MB
    try std.testing.expect(total_bytes < 2 * 1024 * 1024);
    // deinit via defer frees everything; testing allocator verifies zero leaks
}

test "profile mixed 10_000 node AST with slices" {
    var ast = Ast.init(std.testing.allocator);
    defer ast.deinit();

    const arena = ast.toArena();

    // Allocate a diverse tree: array of 3_000 nodes, hash of 2_000 pairs,
    // def with 1_000 body statements, and control flow nesting
    const elements = arena.alloc(Node, 3_000);
    for (elements, 0..) |*el, i| {
        const idx: i64 = @intCast(i);
        el.* = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = idx });
    }

    const hash_pairs = arena.alloc(HashPair, 2_000);
    for (hash_pairs) |*hp| {
        hp.* = .{
            .key = makeNode(arena, StringLiteralNode{ .loc = Location.none(), .value = "key" }),
            .value = makeNode(arena, SymbolLiteralNode{ .loc = Location.none(), .value = "val" }),
        };
    }

    // Build a deep call tree
    var current = makeNode(arena, IntegerLiteralNode{ .loc = Location.none(), .value = 0 });
    var j: usize = 0;
    while (j < 4_000) : (j += 1) {
        const receiver = makeNode(arena, SelfNode{ .loc = Location.none() });
        const args = arena.alloc(Node, 1);
        args[0] = current;
        current = makeNode(arena, CallNode{
            .loc = Location.none(),
            .receiver = receiver,
            .method = "chain",
            .args = args,
            .block = null,
        });
    }

    ast.root = makeNode(arena, ProgramNode{
        .loc = Location.none(),
        .statements = elements,
    });

    const total_bytes = ast.arena.queryCapacity();
    try std.testing.expect(total_bytes < 3 * 1024 * 1024);
    try std.testing.expect(ast.root != null);
}
