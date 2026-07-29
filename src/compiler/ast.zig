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
//!   `AssignmentNode`, `IndexNode`, `RangeNode`,
//!   `LocalVariableReadNode`, `InstanceVariableReadNode`,
//!   `ClassVariableReadNode`, `GlobalVariableReadNode`,
//!   `ConstantReadNode`, `SelfNode`, `AndNode`, `OrNode`,
//!   `YieldNode`
//!
//! **Statements** — nodes representing control flow or declarations:
//!   `IfNode`, `WhileNode`, `ForNode`, `ReturnNode`,
//!   `DefNode`, `ClassDefNode`, `ModuleDefNode`,
//!   `CaseNode`, `WhenNode`, `UnlessNode`,
//!   `BeginNode`, `RescueNode`, `EnsureNode`,
//!   `NoOpNode`
//!
//! **Assignment targets**:
//!   `LocalVariableWriteNode`, `InstanceVariableWriteNode`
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
    global_variable_read: *GlobalVariableReadNode,
    constant_read: *ConstantReadNode,
    self: *SelfNode,

    // --- Expressions ---
    binary: *BinaryNode,
    unary: *UnaryNode,
    index: *IndexNode,
    range: *RangeNode,

    // --- Methods & Calls ---
    def: *DefNode,
    class_def: *ClassDefNode,
    module_def: *ModuleDefNode,
    call: *CallNode,
    block: *BlockNode,
    return_node: *ReturnNode,
    yield_node: *YieldNode,

    // --- Control flow ---
    if_node: *IfNode,
    unless_node: *UnlessNode,
    while_node: *WhileNode,
    for_node: *ForNode,
    case_node: *CaseNode,
    when_node: *WhenNode,
    and_node: *AndNode,
    or_node: *OrNode,

    // --- Rescue / Ensure ---
    begin: *BeginNode,
    rescue: *RescueNode,
    ensure: *EnsureNode,

    // --- Assignment ---
    assignment: *AssignmentNode,

    // --- Other ---
    no_op: *NoOpNode,
};

//------------------------------------------------------------------------------
// Individual node structs
//------------------------------------------------------------------------------

pub const ProgramNode = struct {
    loc: Location,
    statements: []Node,
};

pub const StatementsNode = struct {
    loc: Location,
    statements: []Node,
};

// Literals
pub const IntegerLiteralNode = struct {
    loc: Location,
    value: i64,
};

pub const FloatLiteralNode = struct {
    loc: Location,
    value: f64,
};

pub const StringLiteralNode = struct {
    loc: Location,
    value: []const u8,
};

pub const SymbolLiteralNode = struct {
    loc: Location,
    value: []const u8,
};

pub const ArrayLiteralNode = struct {
    loc: Location,
    elements: []Node,
};

pub const HashLiteralNode = struct {
    loc: Location,
    elements: []HashPair,
};

pub const HashPair = struct {
    key: Node,
    value: Node,
};

pub const TrueNode = struct {
    loc: Location,
};

pub const FalseNode = struct {
    loc: Location,
};

pub const NilNode = struct {
    loc: Location,
};

// Expressions
pub const BinaryNode = struct {
    loc: Location,
    op: BinOp,
    left: Node,
    right: Node,
};

pub const UnaryNode = struct {
    loc: Location,
    op: UnOp,
    operand: Node,
};

pub const IndexNode = struct {
    loc: Location,
    object: Node,
    index: Node,
};

pub const RangeNode = struct {
    loc: Location,
    start: Node,
    end: Node,
    inclusive: bool,
};

// Variables
pub const LocalVariableReadNode = struct {
    loc: Location,
    name: []const u8,
};

pub const LocalVariableWriteNode = struct {
    loc: Location,
    name: []const u8,
    value: Node,
};

pub const InstanceVariableReadNode = struct {
    loc: Location,
    name: []const u8,
};

pub const InstanceVariableWriteNode = struct {
    loc: Location,
    name: []const u8,
    value: Node,
};

pub const ClassVariableReadNode = struct {
    loc: Location,
    name: []const u8,
};

pub const GlobalVariableReadNode = struct {
    loc: Location,
    name: []const u8,
};

pub const ConstantReadNode = struct {
    loc: Location,
    name: []const u8,
};

pub const SelfNode = struct {
    loc: Location,
};

// Methods & Classes
pub const DefNode = struct {
    loc: Location,
    name: []const u8,
    params: []ParameterNode,
    body: Node,
};

pub const ParameterNode = struct {
    loc: Location,
    name: []const u8,
    default_value: ?Node,
    kind: ParamKind,
};

pub const ParamKind = enum {
    positional,
    keyword,
    rest,
    keyword_rest,
    block,
};

pub const ClassDefNode = struct {
    loc: Location,
    name: []const u8,
    superclass: ?Node,
    body: Node,
};

pub const ModuleDefNode = struct {
    loc: Location,
    name: []const u8,
    body: Node,
};

pub const CallNode = struct {
    loc: Location,
    receiver: ?Node,
    method: []const u8,
    args: []Node,
    block: ?Node,
};

pub const BlockNode = struct {
    loc: Location,
    params: []ParameterNode,
    body: Node,
};

pub const ReturnNode = struct {
    loc: Location,
    value: ?Node,
};

pub const YieldNode = struct {
    loc: Location,
    args: []Node,
};

// Control flow
pub const ElsifBranch = struct {
    loc: Location,
    condition: Node,
    body: Node,
};

pub const IfNode = struct {
    loc: Location,
    condition: Node,
    then_branch: Node,
    elsif_branches: []ElsifBranch,
    else_branch: ?Node,
};

pub const UnlessNode = struct {
    loc: Location,
    condition: Node,
    then_branch: Node,
    else_branch: ?Node,
};

pub const WhileNode = struct {
    loc: Location,
    condition: Node,
    body: Node,
};

pub const ForNode = struct {
    loc: Location,
    vars: []LocalVariableReadNode,
    iterable: Node,
    body: Node,
};

pub const CaseNode = struct {
    loc: Location,
    expression: ?Node,
    whens: []WhenNode,
    else_branch: ?Node,
};

pub const WhenNode = struct {
    loc: Location,
    conditions: []Node,
    body: Node,
};

pub const AndNode = struct {
    loc: Location,
    left: Node,
    right: Node,
};

pub const OrNode = struct {
    loc: Location,
    left: Node,
    right: Node,
};

// Rescue / Ensure
pub const BeginNode = struct {
    loc: Location,
    body: Node,
    rescues: []RescueNode,
    else_branch: ?Node,
    ensure_branch: ?EnsureNode,
};

pub const RescueNode = struct {
    loc: Location,
    exceptions: []Node,
    variable: ?LocalVariableReadNode,
    body: Node,
};

pub const EnsureNode = struct {
    loc: Location,
    body: Node,
};

// Assignment
pub const AssignmentNode = struct {
    loc: Location,
    target: Node,
    value: Node,
};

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
        GlobalVariableReadNode => return .{ .global_variable_read = ptr },
        ConstantReadNode => return .{ .constant_read = ptr },
        SelfNode => return .{ .self = ptr },
        BinaryNode => return .{ .binary = ptr },
        UnaryNode => return .{ .unary = ptr },
        IndexNode => return .{ .index = ptr },
        RangeNode => return .{ .range = ptr },
        DefNode => return .{ .def = ptr },
        ClassDefNode => return .{ .class_def = ptr },
        ModuleDefNode => return .{ .module_def = ptr },
        CallNode => return .{ .call = ptr },
        BlockNode => return .{ .block = ptr },
        ReturnNode => return .{ .return_node = ptr },
        YieldNode => return .{ .yield_node = ptr },
        IfNode => return .{ .if_node = ptr },
        UnlessNode => return .{ .unless_node = ptr },
        WhileNode => return .{ .while_node = ptr },
        ForNode => return .{ .for_node = ptr },
        CaseNode => return .{ .case_node = ptr },
        WhenNode => return .{ .when_node = ptr },
        AndNode => return .{ .and_node = ptr },
        OrNode => return .{ .or_node = ptr },
        BeginNode => return .{ .begin = ptr },
        RescueNode => return .{ .rescue = ptr },
        EnsureNode => return .{ .ensure = ptr },
        AssignmentNode => return .{ .assignment = ptr },
        NoOpNode => return .{ .no_op = ptr },
        else => @compileError("Unsupported AST node type: " ++ @typeName(T)),
    }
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
        .global_variable_read => |n| try writer.print("GVarRead({s})\n", .{n.name}),
        .constant_read => |n| try writer.print("ConstRead({s})\n", .{n.name}),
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
        .assignment => |n| {
            try writer.print("Assign\n", .{});
            try print(n.target, writer, indent + 1);
            try print(n.value, writer, indent + 1);
        },
        .no_op => try writer.print("NoOp\n", .{}),
    }
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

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
