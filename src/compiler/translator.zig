//! Prism-to-Fola AST translator.
//!
//! Walks a Prism parse tree (produced by `prism.parse`) and builds an
//! equivalent Fola AST. The translator is intentionally minimal for the
//! first milestone; unsupported node types are translated into `NoOp`
//! with a diagnostic note rather than crashing.

const std = @import("std");
const prism = @import("prism.zig");
const ast = @import("ast.zig");

//------------------------------------------------------------------------------
// Errors & diagnostics
//------------------------------------------------------------------------------

/// The kinds of problems the translator can encounter while walking a
/// Prism parse tree.
pub const TranslationError = enum {
    /// A Prism node type has no Fola AST equivalent (yet).
    UnsupportedNode,
    /// The source failed to parse cleanly in Prism (syntax error upstream).
    SyntaxError,
    /// A node's internal structure did not match what the translator expected
    /// (e.g. a required child was missing).
    InvalidStructure,
};

/// A single translation diagnostic, with source position for reporting.
pub const Diagnostic = struct {
    kind: TranslationError,
    message: []const u8,
    line: u32,
    column: u32,
    offset: u32,
};

/// Translates a Prism parse tree into a Fola AST.
///
/// Holds the arena backing the resulting Fola AST nodes, the original
/// source (for slicing literal text and computing line/column info), and
/// an accumulated list of non-fatal diagnostics gathered during the walk.
pub const Translator = struct {
    allocator: std.mem.Allocator,
    arena: ast.AstArena,
    source: []const u8,
    errors: std.ArrayList(Diagnostic),

    /// Create a new translator backed by a Fola AST arena.
    ///
    /// `allocator` owns the diagnostics list (and its message strings);
    /// call `deinit()` to release them. AST nodes themselves live in
    /// `fola_ast`'s arena and are freed via `fola_ast.deinit()`.
    pub fn init(allocator: std.mem.Allocator, fola_ast: *ast.Ast, source: []const u8) Translator {
        return .{
            .allocator = allocator,
            .arena = fola_ast.toArena(),
            .source = source,
            .errors = .empty,
        };
    }

    /// Free the diagnostics list. Does not touch the Fola AST arena.
    pub fn deinit(self: *Translator) void {
        for (self.errors.items) |diag| self.allocator.free(diag.message);
        self.errors.deinit(self.allocator);
    }

    /// True if the translation recorded any diagnostics.
    pub fn hasErrors(self: *const Translator) bool {
        return self.errors.items.len > 0;
    }

    /// Record a diagnostic at the given Fola `Location`, resolving its
    /// byte offset into a 1-based line/column pair.
    fn reportError(self: *Translator, kind: TranslationError, loc: ast.Location, comptime fmt: []const u8, args: anytype) void {
        const message = std.fmt.allocPrint(self.allocator, fmt, args) catch return;
        const pos = lineColumnAt(self.source, loc.offset);
        self.errors.append(self.allocator, .{
            .kind = kind,
            .message = message,
            .line = pos.line,
            .column = pos.column,
            .offset = loc.offset,
        }) catch self.allocator.free(message);
    }
};

/// Resolve a byte offset into a 1-based (line, column) pair.
fn lineColumnAt(source: []const u8, offset: u32) struct { line: u32, column: u32 } {
    var line: u32 = 1;
    var column: u32 = 1;
    var i: u32 = 0;
    const end = @min(offset, source.len);
    while (i < end) : (i += 1) {
        if (source[i] == '\n') {
            line += 1;
            column = 1;
        } else {
            column += 1;
        }
    }
    return .{ .line = line, .column = column };
}

//------------------------------------------------------------------------------
// Public API
//------------------------------------------------------------------------------

/// Translate a Prism root node into a Fola AST.
/// Returns a `ProgramNode` wrapping the translated statements.
pub fn translate(ctx: *Translator, prism_root: *prism.pm_node_t) ast.Node {
    return translateNode(ctx, prism_root);
}

//------------------------------------------------------------------------------
// Node dispatch
//------------------------------------------------------------------------------

fn translateNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    switch (node.type) {
        // Program & Statements
        prism.PM_PROGRAM_NODE => return translateProgramNode(ctx, node),
        prism.PM_STATEMENTS_NODE => return translateStatementsNode(ctx, node),

        // Literals
        prism.PM_INTEGER_NODE => return translateIntegerNode(ctx, node),
        prism.PM_FLOAT_NODE => return translateFloatNode(ctx, node),
        prism.PM_STRING_NODE => return translateStringNode(ctx, node),
        prism.PM_SYMBOL_NODE => return translateSymbolNode(ctx, node),
        prism.PM_ARRAY_NODE => return translateArrayNode(ctx, node),
        prism.PM_HASH_NODE => return translateHashNode(ctx, node),
        prism.PM_TRUE_NODE => return translateTrueNode(ctx, node),
        prism.PM_FALSE_NODE => return translateFalseNode(ctx, node),
        prism.PM_NIL_NODE => return translateNilNode(ctx, node),

        // Variables
        prism.PM_LOCAL_VARIABLE_READ_NODE => return translateLocalVariableRead(ctx, node),
        prism.PM_LOCAL_VARIABLE_WRITE_NODE => return translateLocalVariableWrite(ctx, node),
        prism.PM_INSTANCE_VARIABLE_READ_NODE => return translateInstanceVariableRead(ctx, node),
        prism.PM_INSTANCE_VARIABLE_WRITE_NODE => return translateInstanceVariableWrite(ctx, node),
        prism.PM_CLASS_VARIABLE_READ_NODE => return translateClassVariableRead(ctx, node),
        prism.PM_GLOBAL_VARIABLE_READ_NODE => return translateGlobalVariableRead(ctx, node),
        prism.PM_CONSTANT_READ_NODE => return translateConstantRead(ctx, node),
        prism.PM_SELF_NODE => return translateSelfNode(ctx, node),

        // Methods
        prism.PM_DEF_NODE => return translateMethodDef(ctx, node),
        prism.PM_CLASS_NODE => return translateClassDef(ctx, node),
        prism.PM_MODULE_NODE => return translateModuleDef(ctx, node),
        prism.PM_CALL_NODE => return translateCallNode(ctx, node),
        prism.PM_BLOCK_NODE => return translateBlockNode(ctx, node),
        prism.PM_RETURN_NODE => return translateReturnNode(ctx, node),
        prism.PM_YIELD_NODE => return translateYieldNode(ctx, node),

        // Control flow
        prism.PM_IF_NODE => return translateIfNode(ctx, node),
        prism.PM_UNLESS_NODE => return translateUnlessNode(ctx, node),
        prism.PM_WHILE_NODE => return translateWhileNode(ctx, node),
        prism.PM_FOR_NODE => return translateForNode(ctx, node),
        prism.PM_CASE_NODE => return translateCaseNode(ctx, node),
        prism.PM_WHEN_NODE => return translateWhenNode(ctx, node),
        prism.PM_AND_NODE => return translateAndNode(ctx, node),
        prism.PM_OR_NODE => return translateOrNode(ctx, node),

        // Begin / Rescue / Ensure
        prism.PM_BEGIN_NODE => return translateBeginNode(ctx, node),
        prism.PM_RESCUE_NODE => return translateRescueNode(ctx, node),
        prism.PM_ENSURE_NODE => return translateEnsureNode(ctx, node),

        // Fallback for anything we haven't handled yet.
        else => {
            // For unsupported nodes, record a diagnostic and emit a NoOp so
            // the rest of the tree can still be translated.
            ctx.reportError(
                .UnsupportedNode,
                locationFromPrism(node.location),
                "unsupported Ruby syntax: {s}",
                .{prism.nodeTypeName(node)},
            );
            return ast.makeNoOp(ctx.arena);
        },
    }
}

//------------------------------------------------------------------------------
// Individual translators
//------------------------------------------------------------------------------

fn translateProgramNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const program = @as(*prism.pm_program_node_t, @ptrCast(@alignCast(node)));
    if (program.statements == null) {
        return ast.makeNode(ctx.arena, ast.NilNode{ .loc = locationFromPrism(node.location) });
    }
    return translateStatementsNode(ctx, &program.statements.?.base);
}

fn translateStatementsNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const statements_node = @as(*prism.pm_statements_node_t, @ptrCast(@alignCast(node)));
    const body = statements_node.body;
    const statements = ctx.arena.alloc(ast.Node, body.size);
    var i: usize = 0;
    while (i < body.size) : (i += 1) {
        const child = body.nodes.?[i];
        statements[i] = translateNode(ctx, child);
    }

    if (statements.len == 1) {
        return statements[0];
    }

    return ast.makeNode(ctx.arena, ast.StatementsNode{
        .loc = locationFromPrism(node.location),
        .statements = statements,
    });
}

fn translateIntegerNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const int_node = @as(*prism.pm_integer_node_t, @ptrCast(@alignCast(node)));
    const integer = int_node.value;

    var value: i64 = 0;
    if (integer.length != 0) {
        ctx.reportError(.InvalidStructure, loc, "integer literal too large to represent", .{});
    } else {
        value = @as(i64, integer.value);
        if (integer.negative) value = -value;
    }

    return ast.makeNode(ctx.arena, ast.IntegerLiteralNode{
        .loc = loc,
        .value = value,
    });
}

fn translateFloatNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const float_node = @as(*prism.pm_float_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.FloatLiteralNode{
        .loc = loc,
        .value = float_node.value,
    });
}

fn translateStringNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const string_node = @as(*prism.pm_string_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.StringLiteralNode{
        .loc = loc,
        .value = prism.stringValue(string_node.unescaped),
    });
}

fn translateSymbolNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const symbol_node = @as(*prism.pm_symbol_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.SymbolLiteralNode{
        .loc = loc,
        .value = prism.stringValue(symbol_node.unescaped),
    });
}

fn translateArrayNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const body = getNodeList(node, @sizeOf(prism.pm_node_t));
    const elements = ctx.arena.alloc(ast.Node, body.size);
    var i: usize = 0;
    while (i < body.size) : (i += 1) {
        elements[i] = translateNode(ctx, body.nodes.?[i]);
    }
    return ast.makeNode(ctx.arena, ast.ArrayLiteralNode{
        .loc = locationFromPrism(node.location),
        .elements = elements,
    });
}

fn translateHashNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const body = getNodeList(node, @sizeOf(prism.pm_node_t));
    const elements = ctx.arena.alloc(ast.HashPair, body.size);
    var i: usize = 0;
    while (i < body.size) : (i += 1) {
        // Hash elements in Prism are typically AssocNode with key and value.
        // For now we treat them as pairs of nodes.
        const assoc = body.nodes.?[i];
        // AssocNode layout: base, key (*pm_node_t), value (*pm_node_t)
        const key_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(assoc) + @sizeOf(prism.pm_node_t)));
        const value_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(assoc) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));
        elements[i] = .{
            .key = translateNode(ctx, key_ptr),
            .value = translateNode(ctx, value_ptr),
        };
    }
    return ast.makeNode(ctx.arena, ast.HashLiteralNode{
        .loc = locationFromPrism(node.location),
        .elements = elements,
    });
}

fn translateTrueNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    return ast.makeNode(ctx.arena, ast.TrueNode{
        .loc = locationFromPrism(node.location),
    });
}

fn translateFalseNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    return ast.makeNode(ctx.arena, ast.FalseNode{
        .loc = locationFromPrism(node.location),
    });
}

fn translateNilNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    return ast.makeNode(ctx.arena, ast.NilNode{
        .loc = locationFromPrism(node.location),
    });
}

fn translateLocalVariableRead(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const name = ctx.source[loc.offset..][0..loc.length];
    return ast.makeNode(ctx.arena, ast.LocalVariableReadNode{
        .loc = loc,
        .name = name,
    });
}

fn translateLocalVariableWrite(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const write_node = @as(*prism.pm_local_variable_write_node_t, @ptrCast(@alignCast(node)));
    const name = prism.slice(ctx.source, write_node.name_loc);
    return ast.makeNode(ctx.arena, ast.LocalVariableWriteNode{
        .loc = loc,
        .name = name,
        .value = translateNode(ctx, write_node.value),
    });
}

fn translateInstanceVariableRead(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const name = ctx.source[loc.offset..][0..loc.length];
    return ast.makeNode(ctx.arena, ast.InstanceVariableReadNode{
        .loc = loc,
        .name = name,
    });
}

fn translateInstanceVariableWrite(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const name = ctx.source[loc.offset..][0..loc.length];
    const value_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(prism.pm_node_t)));
    return ast.makeNode(ctx.arena, ast.InstanceVariableWriteNode{
        .loc = loc,
        .name = name,
        .value = translateNode(ctx, value_ptr),
    });
}

fn translateClassVariableRead(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const name = ctx.source[loc.offset..][0..loc.length];
    return ast.makeNode(ctx.arena, ast.ClassVariableReadNode{
        .loc = loc,
        .name = name,
    });
}

fn translateGlobalVariableRead(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const name = ctx.source[loc.offset..][0..loc.length];
    return ast.makeNode(ctx.arena, ast.GlobalVariableReadNode{
        .loc = loc,
        .name = name,
    });
}

fn translateConstantRead(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const name = ctx.source[loc.offset..][0..loc.length];
    return ast.makeNode(ctx.arena, ast.ConstantReadNode{
        .loc = loc,
        .name = name,
    });
}

fn translateSelfNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    return ast.makeNode(ctx.arena, ast.SelfNode{
        .loc = locationFromPrism(node.location),
    });
}

fn translateMethodDef(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    // DefNode layout: base, name (pm_string_t), params (*pm_node_t), body (*pm_node_t)
    const name_loc = loc; // placeholder
    const name = ctx.source[name_loc.offset..][0..name_loc.length];

    const params_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(prism.pm_node_t)));
    const body_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));

    var params: []ast.ParameterNode = &.{ };
    if (params_ptr.type != 0) {
        // TODO: extract parameters from ParametersNode
        params = ctx.arena.alloc(ast.ParameterNode, 0);
    }

    return ast.makeNode(ctx.arena, ast.DefNode{
        .loc = loc,
        .name = name,
        .params = params,
        .body = if (body_ptr.type != 0) translateNode(ctx, body_ptr) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
    });
}

fn translateClassDef(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const name = ctx.source[loc.offset..][0..loc.length];
    const body_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));
    return ast.makeNode(ctx.arena, ast.ClassDefNode{
        .loc = loc,
        .name = name,
        .superclass = null,
        .body = if (body_ptr.type != 0) translateNode(ctx, body_ptr) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
    });
}

fn translateModuleDef(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const name = ctx.source[loc.offset..][0..loc.length];
    const body_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));
    return ast.makeNode(ctx.arena, ast.ModuleDefNode{
        .loc = loc,
        .name = name,
        .body = if (body_ptr.type != 0) translateNode(ctx, body_ptr) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
    });
}

/// Translate a call-node method/operator name into a Fola binary operator,
/// or null if it does not name one.
fn binOpFromText(text: []const u8) ?ast.BinOp {
    const map = .{
        .{ "+", ast.BinOp.add },       .{ "-", ast.BinOp.sub },
        .{ "*", ast.BinOp.mul },       .{ "/", ast.BinOp.div },
        .{ "%", ast.BinOp.mod },       .{ "**", ast.BinOp.pow },
        .{ "==", ast.BinOp.eq },       .{ "!=", ast.BinOp.neq },
        .{ "<", ast.BinOp.lt },        .{ ">", ast.BinOp.gt },
        .{ "<=", ast.BinOp.leq },      .{ ">=", ast.BinOp.geq },
        .{ "&", ast.BinOp.bitwise_and }, .{ "|", ast.BinOp.bitwise_or },
        .{ "^", ast.BinOp.bitwise_xor }, .{ "<<", ast.BinOp.lshift },
        .{ ">>", ast.BinOp.rshift },
    };
    inline for (map) |entry| {
        if (std.mem.eql(u8, text, entry[0])) return entry[1];
    }
    return null;
}

/// Translate a call-node method/operator name into a Fola unary operator,
/// or null if it does not name one. Fola's `UnOp` has no "unary plus"
/// variant, so `+x` is not classified here and falls back to a plain call.
fn unOpFromText(text: []const u8) ?ast.UnOp {
    if (std.mem.eql(u8, text, "-")) return .neg;
    if (std.mem.eql(u8, text, "!")) return .not;
    if (std.mem.eql(u8, text, "~")) return .bitwise_not;
    return null;
}

fn translateCallNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const call = @as(*prism.pm_call_node_t, @ptrCast(@alignCast(node)));
    const message = prism.slice(ctx.source, call.message_loc);
    const implicit_operator = call.call_operator_loc.length == 0;
    const arg_count: usize = if (call.arguments) |a| a.arguments.size else 0;

    if (call.receiver) |receiver_ptr| {
        if (implicit_operator and arg_count == 1) {
            if (binOpFromText(message)) |op| {
                const right = call.arguments.?.arguments.nodes.?[0];
                return ast.makeNode(ctx.arena, ast.BinaryNode{
                    .loc = loc,
                    .op = op,
                    .left = translateNode(ctx, receiver_ptr),
                    .right = translateNode(ctx, right),
                });
            }
        }
        if (implicit_operator and arg_count == 0) {
            if (unOpFromText(message)) |op| {
                return ast.makeNode(ctx.arena, ast.UnaryNode{
                    .loc = loc,
                    .op = op,
                    .operand = translateNode(ctx, receiver_ptr),
                });
            }
        }
    }

    var args: []ast.Node = &.{};
    if (call.arguments) |arguments_node| {
        const body = arguments_node.arguments;
        args = ctx.arena.alloc(ast.Node, body.size);
        var i: usize = 0;
        while (i < body.size) : (i += 1) {
            args[i] = translateNode(ctx, body.nodes.?[i]);
        }
    }

    return ast.makeNode(ctx.arena, ast.CallNode{
        .loc = loc,
        .receiver = if (call.receiver) |r| translateNode(ctx, r) else null,
        .method = message,
        .args = args,
        .block = if (call.block) |b| translateNode(ctx, b) else null,
    });
}

fn translateBlockNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const body_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(prism.pm_node_t)));
    return ast.makeNode(ctx.arena, ast.BlockNode{
        .loc = loc,
        .params = &.{ },
        .body = if (body_ptr.type != 0) translateNode(ctx, body_ptr) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
    });
}

fn translateReturnNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const value_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t)));
    return ast.makeNode(ctx.arena, ast.ReturnNode{
        .loc = loc,
        .value = if (value_ptr.type != 0) translateNode(ctx, value_ptr) else null,
    });
}

fn translateYieldNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const args_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t)));
    var args: []ast.Node = &.{ };
    if (args_ptr.type != 0) {
        const body = getNodeList(args_ptr, @sizeOf(prism.pm_node_t));
        args = ctx.arena.alloc(ast.Node, body.size);
        var i: usize = 0;
        while (i < body.size) : (i += 1) {
            args[i] = translateNode(ctx, body.nodes.?[i]);
        }
    }
    return ast.makeNode(ctx.arena, ast.YieldNode{
        .loc = loc,
        .args = args,
    });
}

fn translateIfNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const cond_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t)));
    const then_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));
    const else_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));
    return ast.makeNode(ctx.arena, ast.IfNode{
        .loc = loc,
        .condition = translateNode(ctx, cond_ptr),
        .then_branch = if (then_ptr.type != 0) translateNode(ctx, then_ptr) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
        .elsif_branches = &.{},
        .else_branch = if (else_ptr.type != 0) translateNode(ctx, else_ptr) else null,
    });
}

fn translateUnlessNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const cond_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t)));
    const then_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));
    const else_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));
    return ast.makeNode(ctx.arena, ast.UnlessNode{
        .loc = loc,
        .condition = translateNode(ctx, cond_ptr),
        .then_branch = if (then_ptr.type != 0) translateNode(ctx, then_ptr) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
        .else_branch = if (else_ptr.type != 0) translateNode(ctx, else_ptr) else null,
    });
}

fn translateWhileNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const cond_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t)));
    const body_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));
    return ast.makeNode(ctx.arena, ast.WhileNode{
        .loc = loc,
        .condition = translateNode(ctx, cond_ptr),
        .body = if (body_ptr.type != 0) translateNode(ctx, body_ptr) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
    });
}

fn translateForNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    // Simplified: extract iterable and body.
    const iterable_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t)));
    const body_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));
    return ast.makeNode(ctx.arena, ast.ForNode{
        .loc = loc,
        .vars = &.{ },
        .iterable = if (iterable_ptr.type != 0) translateNode(ctx, iterable_ptr) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
        .body = if (body_ptr.type != 0) translateNode(ctx, body_ptr) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
    });
}

fn translateCaseNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const expr_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t)));
    const whens_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));
    const else_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));

    var whens: []ast.WhenNode = &.{ };
    if (whens_ptr.type != 0) {
        const body = getNodeList(whens_ptr, @sizeOf(prism.pm_node_t));
        whens = ctx.arena.alloc(ast.WhenNode, body.size);
        var i: usize = 0;
        while (i < body.size) : (i += 1) {
            const when_node = translateNode(ctx, body.nodes.?[i]);
            whens[i] = when_node.when_node.*;
        }
    }

    return ast.makeNode(ctx.arena, ast.CaseNode{
        .loc = loc,
        .expression = if (expr_ptr.type != 0) translateNode(ctx, expr_ptr) else null,
        .whens = whens,
        .else_branch = if (else_ptr.type != 0) translateNode(ctx, else_ptr) else null,
    });
}

fn translateWhenNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const conds_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t)));
    const body_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));

    var conditions: []ast.Node = &.{ };
    if (conds_ptr.type != 0) {
        const body = getNodeList(conds_ptr, @sizeOf(prism.pm_node_t));
        conditions = ctx.arena.alloc(ast.Node, body.size);
        var i: usize = 0;
        while (i < body.size) : (i += 1) {
            conditions[i] = translateNode(ctx, body.nodes.?[i]);
        }
    }

    return ast.makeNode(ctx.arena, ast.WhenNode{
        .loc = loc,
        .conditions = conditions,
        .body = if (body_ptr.type != 0) translateNode(ctx, body_ptr) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
    });
}

fn translateAndNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const left_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t)));
    const right_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));
    return ast.makeNode(ctx.arena, ast.AndNode{
        .loc = loc,
        .left = translateNode(ctx, left_ptr),
        .right = translateNode(ctx, right_ptr),
    });
}

fn translateOrNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const left_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t)));
    const right_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));
    return ast.makeNode(ctx.arena, ast.OrNode{
        .loc = loc,
        .left = translateNode(ctx, left_ptr),
        .right = translateNode(ctx, right_ptr),
    });
}

fn translateBeginNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const body_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t)));
    return ast.makeNode(ctx.arena, ast.BeginNode{
        .loc = loc,
        .body = if (body_ptr.type != 0) translateNode(ctx, body_ptr) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
        .rescues = &.{ },
        .else_branch = null,
        .ensure_branch = null,
    });
}

fn translateRescueNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const body_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t)));
    return ast.makeNode(ctx.arena, ast.RescueNode{
        .loc = loc,
        .exceptions = &.{ },
        .variable = null,
        .body = if (body_ptr.type != 0) translateNode(ctx, body_ptr) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
    });
}

fn translateEnsureNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const body_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t)));
    return ast.makeNode(ctx.arena, ast.EnsureNode{
        .loc = loc,
        .body = if (body_ptr.type != 0) translateNode(ctx, body_ptr) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
    });
}

fn translateAssignmentNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(node.location);
    const target_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t)));
    const value_ptr = @as(*prism.pm_node_t, @ptrFromInt(@intFromPtr(node) + @sizeOf(prism.pm_node_t) + @sizeOf(*prism.pm_node_t)));
    return ast.makeNode(ctx.arena, ast.AssignmentNode{
        .loc = loc,
        .target = translateNode(ctx, target_ptr),
        .value = translateNode(ctx, value_ptr),
    });
}

//------------------------------------------------------------------------------
// Helpers
//------------------------------------------------------------------------------

/// Convert a Prism `pm_location_t` into a Fola `Location`.
fn locationFromPrism(ploc: prism.pm_location_t) ast.Location {
    return .{
        .offset = ploc.start,
        .length = ploc.length,
        .line = 0,
        .column = 0,
    };
}

/// Read a `pm_node_list_t` that follows the base `pm_node_t` at a given offset.
fn getNodeList(node: *prism.pm_node_t, offset: usize) prism.pm_node_list_t {
    const ptr = @as(*prism.pm_node_list_t, @ptrFromInt(@intFromPtr(node) + offset));
    return ptr.*;
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

test "translate integer literal" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "42";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .integer_literal);
    try std.testing.expectEqual(@as(i64, 42), fola_ast.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate integer literal with underscores" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "1_000";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .integer_literal);
    try std.testing.expectEqual(@as(i64, 1000), fola_ast.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate float literal" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "3.14";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .float_literal);
    try std.testing.expectApproxEqAbs(@as(f64, 3.14), fola_ast.float_literal.value, 1e-9);
    try std.testing.expect(!translator.hasErrors());
}

test "translate float literal with underscores" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "1_000.5";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .float_literal);
    try std.testing.expectApproxEqAbs(@as(f64, 1000.5), fola_ast.float_literal.value, 1e-9);
    try std.testing.expect(!translator.hasErrors());
}

test "translate string literal" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "\"hello\"";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .string_literal);
    try std.testing.expectEqualStrings("hello", fola_ast.string_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate string literal with escape sequence" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "\"a\\nb\"";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .string_literal);
    try std.testing.expectEqualStrings("a\nb", fola_ast.string_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate single-quoted string literal" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "'hello'";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .string_literal);
    try std.testing.expectEqualStrings("hello", fola_ast.string_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate symbol literal" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = ":foo";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .symbol_literal);
    try std.testing.expectEqualStrings("foo", fola_ast.symbol_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate true literal" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "true";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .true_literal);
    try std.testing.expect(!translator.hasErrors());
}

test "translate false literal" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "false";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .false_literal);
    try std.testing.expect(!translator.hasErrors());
}

test "translate nil literal" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "nil";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .nil_literal);
    try std.testing.expect(!translator.hasErrors());
}

test "translate local variable read" {
    // `foo = 1; foo` exercises PM_LOCAL_VARIABLE_WRITE_NODE for the first
    // statement. Reach directly into the parsed tree for the second
    // statement (the bare `foo` read, a real PM_LOCAL_VARIABLE_READ_NODE
    // once Prism has seen the prior assignment) so this test isolates the
    // read-node translation itself.
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "foo = 1; foo";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);
    const program = @as(*prism.pm_program_node_t, @ptrCast(@alignCast(root)));
    const statements = program.statements orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), statements.body.size);

    const read_node = statements.body.nodes.?[1];
    try std.testing.expectEqual(prism.PM_LOCAL_VARIABLE_READ_NODE, read_node.type);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_node = translateNode(&translator, read_node);

    try std.testing.expect(std.meta.activeTag(fola_node) == .local_variable_read);
    try std.testing.expectEqualStrings("foo", fola_node.local_variable_read.name);
    try std.testing.expect(!translator.hasErrors());
}

test "translate local variable write" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "foo = 1";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .local_variable_write);
    try std.testing.expectEqualStrings("foo", fola_ast.local_variable_write.name);
    try std.testing.expect(std.meta.activeTag(fola_ast.local_variable_write.value) == .integer_literal);
    try std.testing.expectEqual(@as(i64, 1), fola_ast.local_variable_write.value.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate binary expression" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "1 + 2";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .binary);
    try std.testing.expectEqual(ast.BinOp.add, fola_ast.binary.op);
    try std.testing.expectEqual(@as(i64, 1), fola_ast.binary.left.integer_literal.value);
    try std.testing.expectEqual(@as(i64, 2), fola_ast.binary.right.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate binary expression respects precedence" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    // `a`, `b`, `c` must be assigned first so Prism resolves the bare
    // identifiers below as PM_LOCAL_VARIABLE_READ_NODE rather than
    // implicit-self method calls.
    const source = "a = 0; b = 0; c = 0; a + b * c";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .statements);
    const stmts = fola_ast.statements.statements;
    const expr = stmts[stmts.len - 1];

    try std.testing.expect(std.meta.activeTag(expr) == .binary);
    try std.testing.expectEqual(ast.BinOp.add, expr.binary.op);
    try std.testing.expect(std.meta.activeTag(expr.binary.left) == .local_variable_read);
    try std.testing.expectEqualStrings("a", expr.binary.left.local_variable_read.name);
    try std.testing.expect(std.meta.activeTag(expr.binary.right) == .binary);
    try std.testing.expectEqual(ast.BinOp.mul, expr.binary.right.binary.op);
    try std.testing.expectEqualStrings("b", expr.binary.right.binary.left.local_variable_read.name);
    try std.testing.expectEqualStrings("c", expr.binary.right.binary.right.local_variable_read.name);
    try std.testing.expect(!translator.hasErrors());
}

test "translate unary negation" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "x = 0; -x";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .statements);
    const stmts = fola_ast.statements.statements;
    const expr = stmts[stmts.len - 1];

    try std.testing.expect(std.meta.activeTag(expr) == .unary);
    try std.testing.expectEqual(ast.UnOp.neg, expr.unary.op);
    try std.testing.expect(std.meta.activeTag(expr.unary.operand) == .local_variable_read);
    try std.testing.expectEqualStrings("x", expr.unary.operand.local_variable_read.name);
    try std.testing.expect(!translator.hasErrors());
}

test "translate unary not" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "!x";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .unary);
    try std.testing.expectEqual(ast.UnOp.not, fola_ast.unary.op);
    try std.testing.expect(!translator.hasErrors());
}

test "translate method call with receiver and argument" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "foo.bar(baz)";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .call);
    try std.testing.expectEqualStrings("bar", fola_ast.call.method);
    const receiver = fola_ast.call.receiver orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.meta.activeTag(receiver) == .call);
    try std.testing.expectEqualStrings("foo", receiver.call.method);
    try std.testing.expectEqual(@as(usize, 1), fola_ast.call.args.len);
    try std.testing.expect(std.meta.activeTag(fola_ast.call.args[0]) == .call);
    try std.testing.expectEqualStrings("baz", fola_ast.call.args[0].call.method);
    try std.testing.expect(!translator.hasErrors());
}

test "translate implicit-self call with multiple arguments" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "foo(1, 2)";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .call);
    try std.testing.expectEqualStrings("foo", fola_ast.call.method);
    try std.testing.expect(fola_ast.call.receiver == null);
    try std.testing.expectEqual(@as(usize, 2), fola_ast.call.args.len);
    try std.testing.expect(!translator.hasErrors());
}

test "Translator can be instantiated with a source string" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    var translator = Translator.init(gpa, &fola_ast_obj, "puts 'hi'");
    defer translator.deinit();

    try std.testing.expectEqualStrings("puts 'hi'", translator.source);
    try std.testing.expect(!translator.hasErrors());
}

test "unsupported node reports a diagnostic with line/column info" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    // `alias` has no translator support and lives on line 2.
    const source = "42\nalias foo bar";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    _ = translate(&translator, root);

    try std.testing.expect(translator.hasErrors());
    const diag = translator.errors.items[0];
    try std.testing.expectEqual(TranslationError.UnsupportedNode, diag.kind);
    try std.testing.expectEqual(@as(u32, 2), diag.line);
}
