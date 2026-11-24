//! Prism-to-Fola AST translator.
//!
//! Walks a Prism parse tree (produced by `prism.parse`) and builds an
//! equivalent Fola AST. The translator is intentionally minimal for the
//! first milestone; unsupported node types are translated into `NoOp`
//! with a diagnostic note rather than crashing.

const std = @import("std");
const prism = @import("prism.zig");
const ast = @import("ast");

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
    /// What `__FILE__` evaluates to; callers set it to the script path.
    file_path: []const u8 = "main.fola",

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
        prism.PM_RANGE_NODE => return translateRangeNode(ctx, node),
        prism.PM_PARENTHESES_NODE => {
            const parens = @as(*prism.pm_parentheses_node_t, @ptrCast(@alignCast(node)));
            return if (parens.body) |body| translateNode(ctx, body) else ast.makeNil(ctx.arena);
        },
        prism.PM_STRING_NODE => return translateStringNode(ctx, node),
        prism.PM_INTERPOLATED_STRING_NODE => return translateInterpolatedString(ctx, node),
        prism.PM_REGULAR_EXPRESSION_NODE => return translateRegexpNode(ctx, node),
        prism.PM_INTERPOLATED_REGULAR_EXPRESSION_NODE => return translateInterpolatedRegexp(ctx, node),
        prism.PM_MATCH_WRITE_NODE => {
            const match = @as(*prism.pm_match_write_node_t, @ptrCast(@alignCast(node)));
            return translateCallNode(ctx, match.call);
        },
        prism.PM_SYMBOL_NODE => return translateSymbolNode(ctx, node),
        prism.PM_ARRAY_NODE => return translateArrayNode(ctx, node),
        prism.PM_HASH_NODE => return translateHashNode(ctx, node),
        prism.PM_KEYWORD_HASH_NODE => return translateKeywordHashNode(ctx, node),
        prism.PM_TRUE_NODE => return translateTrueNode(ctx, node),
        prism.PM_FALSE_NODE => return translateFalseNode(ctx, node),
        prism.PM_NIL_NODE => return translateNilNode(ctx, node),

        // Variables
        prism.PM_LOCAL_VARIABLE_READ_NODE => return translateLocalVariableRead(ctx, node),
        prism.PM_LOCAL_VARIABLE_WRITE_NODE => return translateLocalVariableWrite(ctx, node),
        prism.PM_INSTANCE_VARIABLE_READ_NODE => return translateInstanceVariableRead(ctx, node),
        prism.PM_INSTANCE_VARIABLE_WRITE_NODE => return translateInstanceVariableWrite(ctx, node),
        prism.PM_LOCAL_VARIABLE_OPERATOR_WRITE_NODE => return translateLocalVariableOperatorWrite(ctx, node),
        prism.PM_INSTANCE_VARIABLE_OPERATOR_WRITE_NODE => return translateInstanceVariableOperatorWrite(ctx, node),
        prism.PM_CLASS_VARIABLE_READ_NODE => return translateClassVariableRead(ctx, node),
        prism.PM_CLASS_VARIABLE_WRITE_NODE => return translateClassVariableWrite(ctx, node),
        prism.PM_CLASS_VARIABLE_OPERATOR_WRITE_NODE => return translateClassVariableOperatorWrite(ctx, node),
        prism.PM_CONSTANT_WRITE_NODE => return translateConstantWrite(ctx, node),
        prism.PM_DEFINED_NODE => return translateDefined(ctx, node),
        prism.PM_GLOBAL_VARIABLE_READ_NODE => return translateGlobalVariableRead(ctx, node),
        prism.PM_GLOBAL_VARIABLE_WRITE_NODE => return translateGlobalVariableWrite(ctx, node),
        prism.PM_GLOBAL_VARIABLE_OPERATOR_WRITE_NODE => return translateGlobalVariableOperatorWrite(ctx, node),
        prism.PM_CONSTANT_READ_NODE => return translateConstantRead(ctx, node),
        prism.PM_CONSTANT_PATH_NODE => return translateConstantPath(ctx, node),
        prism.PM_CONSTANT_PATH_WRITE_NODE => {
            const write = @as(*prism.pm_constant_path_write_node_t, @ptrCast(@alignCast(node)));
            const name_loc = locationFromPrism(ctx.source, write.target.name_loc);
            return ast.makeNode(ctx.arena, ast.ConstantPathWriteNode{
                .loc = locationFromPrism(ctx.source, node.location),
                .parent = if (write.target.parent) |p| translateNode(ctx, p) else null,
                .name = ctx.source[name_loc.offset..][0..name_loc.length],
                .value = translateNode(ctx, write.value),
            });
        },
        prism.PM_CONSTANT_PATH_OR_WRITE_NODE, prism.PM_CONSTANT_PATH_AND_WRITE_NODE => {
            const write = @as(*prism.pm_constant_path_write_node_t, @ptrCast(@alignCast(node)));
            return makeLogicalOpAssign(ctx, node, translateConstantPath(ctx, &write.target.base), write.value);
        },
        prism.PM_CONSTANT_PATH_OPERATOR_WRITE_NODE => {
            const write = @as(*prism.pm_constant_path_write_node_t, @ptrCast(@alignCast(node)));
            return ast.makeNode(ctx.arena, ast.OpAssignNode{
                .loc = locationFromPrism(ctx.source, node.location),
                .target = translateConstantPath(ctx, &write.target.base),
                .op = opAssignOperator(ctx, write.operator_loc),
                .value = translateNode(ctx, write.value),
            });
        },
        prism.PM_SELF_NODE => return translateSelfNode(ctx, node),
        prism.PM_SOURCE_FILE_NODE => return ast.makeNode(ctx.arena, ast.StringLiteralNode{
            .loc = locationFromPrism(ctx.source, node.location),
            .value = ctx.arena.allocator.dupe(u8, ctx.file_path) catch ctx.file_path,
        }),
        prism.PM_SOURCE_LINE_NODE => {
            const loc = locationFromPrism(ctx.source, node.location);
            return ast.makeNode(ctx.arena, ast.IntegerLiteralNode{ .loc = loc, .value = loc.line });
        },

        // Methods
        prism.PM_DEF_NODE => return translateMethodDef(ctx, node),
        prism.PM_FORWARDING_SUPER_NODE => return translateForwardingSuperNode(ctx, node),
        prism.PM_SUPER_NODE => return translateSuperNode(ctx, node),
        prism.PM_CLASS_NODE => return translateClassDef(ctx, node),
        prism.PM_SINGLETON_CLASS_NODE => return translateSingletonClass(ctx, node),
        prism.PM_MODULE_NODE => return translateModuleDef(ctx, node),
        prism.PM_CALL_NODE => return translateCallNode(ctx, node),
        prism.PM_BLOCK_NODE => return translateBlockNode(ctx, node),
        prism.PM_RETURN_NODE => return translateReturnNode(ctx, node),
        prism.PM_YIELD_NODE => return translateYieldNode(ctx, node),
        prism.PM_LAMBDA_NODE => return translateLambdaNode(ctx, node),

        // Control flow
        prism.PM_IF_NODE => return translateIfNode(ctx, node),
        prism.PM_UNLESS_NODE => return translateUnlessNode(ctx, node),
        prism.PM_WHILE_NODE => return translateWhileNode(ctx, node),
        prism.PM_UNTIL_NODE => return translateUntilNode(ctx, node),
        prism.PM_FOR_NODE => return translateForNode(ctx, node),
        prism.PM_CASE_NODE => return translateCaseNode(ctx, node),
        prism.PM_CASE_MATCH_NODE => return translateCaseMatchNode(ctx, node),
        prism.PM_MATCH_PREDICATE_NODE, prism.PM_MATCH_REQUIRED_NODE => return translateOneLineMatch(ctx, node),
        prism.PM_WHEN_NODE => return translateWhenNode(ctx, node),
        prism.PM_AND_NODE => return translateAndNode(ctx, node),
        prism.PM_OR_NODE => return translateOrNode(ctx, node),
        prism.PM_BREAK_NODE => {
            const jump = @as(*prism.pm_break_node_t, @ptrCast(@alignCast(node)));
            return ast.makeNode(ctx.arena, ast.BreakNode{ .loc = locationFromPrism(ctx.source, node.location), .value = translateJumpValue(ctx, jump.arguments) });
        },
        prism.PM_NEXT_NODE => {
            const jump = @as(*prism.pm_next_node_t, @ptrCast(@alignCast(node)));
            return ast.makeNode(ctx.arena, ast.NextNode{ .loc = locationFromPrism(ctx.source, node.location), .value = translateJumpValue(ctx, jump.arguments) });
        },
        prism.PM_REDO_NODE => return ast.makeNode(ctx.arena, ast.RedoNode{ .loc = locationFromPrism(ctx.source, node.location) }),

        // Multiple and compound assignment
        prism.PM_MULTI_WRITE_NODE => return translateMultiWrite(ctx, node),
        prism.PM_LOCAL_VARIABLE_OR_WRITE_NODE, prism.PM_LOCAL_VARIABLE_AND_WRITE_NODE => {
            const write = @as(*prism.pm_local_variable_or_write_node_t, @ptrCast(@alignCast(node)));
            const target = ast.makeNode(ctx.arena, ast.LocalVariableReadNode{ .loc = locationFromPrism(ctx.source, write.name_loc), .name = prism.slice(ctx.source, write.name_loc) });
            return makeLogicalOpAssign(ctx, node, target, write.value);
        },
        prism.PM_INSTANCE_VARIABLE_OR_WRITE_NODE, prism.PM_INSTANCE_VARIABLE_AND_WRITE_NODE => {
            const write = @as(*prism.pm_variable_or_write_node_t, @ptrCast(@alignCast(node)));
            const target = ast.makeNode(ctx.arena, ast.InstanceVariableReadNode{ .loc = locationFromPrism(ctx.source, write.name_loc), .name = prism.slice(ctx.source, write.name_loc) });
            return makeLogicalOpAssign(ctx, node, target, write.value);
        },
        prism.PM_GLOBAL_VARIABLE_OR_WRITE_NODE, prism.PM_GLOBAL_VARIABLE_AND_WRITE_NODE => {
            const write = @as(*prism.pm_variable_or_write_node_t, @ptrCast(@alignCast(node)));
            const target = ast.makeNode(ctx.arena, ast.GlobalVariableReadNode{ .loc = locationFromPrism(ctx.source, write.name_loc), .name = prism.slice(ctx.source, write.name_loc) });
            return makeLogicalOpAssign(ctx, node, target, write.value);
        },
        prism.PM_INDEX_OPERATOR_WRITE_NODE, prism.PM_INDEX_OR_WRITE_NODE, prism.PM_INDEX_AND_WRITE_NODE => return translateIndexOpAssign(ctx, node),
        prism.PM_CALL_OPERATOR_WRITE_NODE, prism.PM_CALL_OR_WRITE_NODE, prism.PM_CALL_AND_WRITE_NODE => return translateCallOpAssign(ctx, node),

        // Begin / Rescue / Ensure
        prism.PM_BEGIN_NODE => return translateBeginNode(ctx, node),
        prism.PM_RESCUE_NODE => return translateRescueNode(ctx, node),
        prism.PM_RESCUE_MODIFIER_NODE => {
            // `a rescue b` is `begin; a; rescue; b; end` (StandardError).
            const modifier = @as(*prism.pm_rescue_modifier_node_t, @ptrCast(@alignCast(node)));
            const loc = locationFromPrism(ctx.source, node.location);
            const rescues = ctx.arena.alloc(ast.RescueNode, 1);
            rescues[0] = .{
                .loc = loc,
                .exceptions = &.{},
                .variable = null,
                .body = translateNode(ctx, modifier.rescue_expression),
            };
            return ast.makeNode(ctx.arena, ast.BeginNode{
                .loc = loc,
                .body = translateNode(ctx, modifier.expression),
                .rescues = rescues,
                .else_branch = null,
                .ensure_branch = null,
            });
        },
        prism.PM_ALIAS_METHOD_NODE => {
            const alias = @as(*prism.pm_alias_method_node_t, @ptrCast(@alignCast(node)));
            const loc = locationFromPrism(ctx.source, node.location);
            if (alias.new_name.type != prism.PM_SYMBOL_NODE or alias.old_name.type != prism.PM_SYMBOL_NODE) {
                ctx.reportError(.UnsupportedNode, loc, "unsupported Ruby syntax: alias with an interpolated name", .{});
                return ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc });
            }
            return ast.makeNode(ctx.arena, ast.AliasNode{
                .loc = loc,
                .new_name = aliasName(ctx, alias.new_name),
                .old_name = aliasName(ctx, alias.old_name),
            });
        },
        prism.PM_ENSURE_NODE => return translateEnsureNode(ctx, node),
        prism.PM_RETRY_NODE => return ast.makeNode(ctx.arena, ast.RetryNode{ .loc = locationFromPrism(ctx.source, node.location) }),

        // Fallback for anything we haven't handled yet.
        else => {
            // For unsupported nodes, record a diagnostic and emit a NoOp so
            // the rest of the tree can still be translated.
            ctx.reportError(
                .UnsupportedNode,
                locationFromPrism(ctx.source, node.location),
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
    const statements: []ast.Node = if (program.statements) |s|
        translateStatementsList(ctx, &s.base)
    else
        &.{};
    return ast.makeNode(ctx.arena, ast.ProgramNode{
        .loc = locationFromPrism(ctx.source, node.location),
        .statements = statements,
    });
}

/// Translate a `pm_statements_node_t`'s children into a raw `[]ast.Node`,
/// without collapsing a single statement into a bare node.
fn translateStatementsList(ctx: *Translator, node: *prism.pm_node_t) []ast.Node {
    const statements_node = @as(*prism.pm_statements_node_t, @ptrCast(@alignCast(node)));
    const body = statements_node.body;
    const statements = ctx.arena.alloc(ast.Node, body.size);
    var i: usize = 0;
    while (i < body.size) : (i += 1) {
        const child = body.nodes.?[i];
        statements[i] = translateNode(ctx, child);
    }
    return statements;
}

fn translateStatementsNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const statements = translateStatementsList(ctx, node);

    if (statements.len == 1) {
        return statements[0];
    }

    return ast.makeNode(ctx.arena, ast.StatementsNode{
        .loc = locationFromPrism(ctx.source, node.location),
        .statements = statements,
    });
}

/// Translate an optional `pm_statements_node_t` (e.g. an `if`/`while` body
/// that may be empty), falling back to a `NilNode` at `loc` when absent.
fn translateOptionalStatements(ctx: *Translator, stmts: ?*prism.pm_statements_node_t, loc: ast.Location) ast.Node {
    if (stmts) |s| return translateStatementsNode(ctx, &s.base);
    return ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc });
}

fn translateIntegerNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const int_node = @as(*prism.pm_integer_node_t, @ptrCast(@alignCast(node)));
    const integer = int_node.value;

    // Prism keeps a literal above 32 bits as little-endian 32-bit words.
    var value: i64 = 0;
    var magnitude: u128 = integer.value;
    var fits = integer.length <= 4;
    if (integer.length != 0 and fits) {
        magnitude = 0;
        for (0..integer.length) |i| magnitude |= @as(u128, integer.values.?[i]) << @intCast(32 * i);
    }
    if (fits) {
        const limit: u128 = if (integer.negative) @as(u128, 1) << 63 else std.math.maxInt(i64);
        fits = magnitude <= limit;
    }
    if (!fits) {
        ctx.reportError(.InvalidStructure, loc, "integer literal too large to represent", .{});
    } else {
        value = if (integer.negative) @intCast(-@as(i128, @intCast(magnitude))) else @intCast(magnitude);
    }

    return ast.makeNode(ctx.arena, ast.IntegerLiteralNode{
        .loc = loc,
        .value = value,
    });
}

fn translateFloatNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const float_node = @as(*prism.pm_float_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.FloatLiteralNode{
        .loc = loc,
        .value = float_node.value,
    });
}

fn translateRangeNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const range = @as(*prism.pm_range_node_t, @ptrCast(@alignCast(node)));
    const loc = locationFromPrism(ctx.source, node.location);
    return ast.makeNode(ctx.arena, ast.RangeNode{
        .loc = loc,
        .start = if (range.left) |l| translateNode(ctx, l) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
        // An endless range ends at +Infinity, as `Range.new(1, Float::INFINITY)`.
        .end = if (range.right) |r| translateNode(ctx, r) else ast.makeNode(ctx.arena, ast.FloatLiteralNode{ .loc = loc, .value = std.math.inf(f64) }),
        .inclusive = range.operator_loc.length == 2,
    });
}

fn translateStringNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const string_node = @as(*prism.pm_string_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.StringLiteralNode{
        .loc = loc,
        .value = prism.stringValue(string_node.unescaped),
    });
}

/// `"a#{x}b"` (and `"a#@x"`): the parts joined with `+`, each interpolated
/// value through its `to_s`, as Ruby builds the string: `"a" + (x).to_s + "b"`.
fn translateInterpolatedString(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const interpolated = @as(*prism.pm_interpolated_string_node_t, @ptrCast(@alignCast(node)));
    var result: ?ast.Node = null;
    var i: usize = 0;
    while (i < interpolated.parts.size) : (i += 1) {
        const part = interpolated.parts.nodes.?[i];
        const piece: ast.Node = switch (part.type) {
            prism.PM_STRING_NODE => translateStringNode(ctx, part),
            // Adjacent literals: `"a" "b#{c}"`.
            prism.PM_INTERPOLATED_STRING_NODE => translateInterpolatedString(ctx, part),
            prism.PM_EMBEDDED_STATEMENTS_NODE => blk: {
                const embedded = @as(*prism.pm_embedded_statements_node_t, @ptrCast(@alignCast(part)));
                const inner = translateOptionalStatements(ctx, embedded.statements, locationFromPrism(ctx.source, part.location));
                break :blk interpolatedToS(ctx, inner, locationFromPrism(ctx.source, part.location));
            },
            prism.PM_EMBEDDED_VARIABLE_NODE => blk: {
                const embedded = @as(*prism.pm_embedded_variable_node_t, @ptrCast(@alignCast(part)));
                break :blk interpolatedToS(ctx, translateNode(ctx, embedded.variable), locationFromPrism(ctx.source, part.location));
            },
            else => {
                ctx.reportError(.UnsupportedNode, locationFromPrism(ctx.source, part.location), "unsupported Ruby syntax: {s} in a string", .{prism.nodeTypeName(part)});
                return ast.makeNil(ctx.arena);
            },
        };
        result = if (result) |left| ast.makeNode(ctx.arena, ast.BinaryNode{ .loc = loc, .op = .add, .left = left, .right = piece }) else piece;
    }
    return result orelse ast.makeNode(ctx.arena, ast.StringLiteralNode{ .loc = loc, .value = "" });
}

/// `value.to_s`, or `value` itself for a String literal.
fn interpolatedToS(ctx: *Translator, value: ast.Node, loc: ast.Location) ast.Node {
    if (value == .string_literal) return value;
    return ast.makeNode(ctx.arena, ast.CallNode{ .loc = loc, .receiver = value, .method = "to_s", .args = &.{}, .block = null });
}

fn translateRegexpNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const regex = @as(*prism.pm_regular_expression_node_t, @ptrCast(@alignCast(node)));
    const args = ctx.arena.alloc(ast.Node, 1);
    args[0] = ast.makeString(ctx.arena, prism.stringValue(regex.unescaped));
    return ast.makeNode(ctx.arena, ast.CallNode{
        .loc = locationFromPrism(ctx.source, node.location),
        .receiver = ast.makeConstantRead(ctx.arena, "Regexp"),
        .method = "new",
        .args = args,
        .block = null,
    });
}

/// `/a#{x}b/`: `Regexp.new("a" + (x).to_s + "b")`. Prism's interpolated
/// regexp node has the same layout as the interpolated string node.
fn translateInterpolatedRegexp(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const args = ctx.arena.alloc(ast.Node, 1);
    args[0] = translateInterpolatedString(ctx, node);
    return ast.makeNode(ctx.arena, ast.CallNode{
        .loc = locationFromPrism(ctx.source, node.location),
        .receiver = ast.makeConstantRead(ctx.arena, "Regexp"),
        .method = "new",
        .args = args,
        .block = null,
    });
}

fn translateSymbolNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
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
        elements[i] = translateArrayElement(ctx, body.nodes.?[i]);
    }
    return ast.makeNode(ctx.arena, ast.ArrayLiteralNode{
        .loc = locationFromPrism(ctx.source, node.location),
        .elements = elements,
    });
}

/// An array literal element: `*value` becomes a `SplatNode`; anything else
/// translates as usual. An anonymous `*` (only valid when forwarding a
/// method's rest parameter) is unsupported.
fn translateArrayElement(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    if (node.type != prism.PM_SPLAT_NODE) return translateNode(ctx, node);
    const loc = locationFromPrism(ctx.source, node.location);
    const splat = @as(*prism.pm_splat_node_t, @ptrCast(@alignCast(node)));
    const expression = splat.expression orelse {
        ctx.reportError(.UnsupportedNode, loc, "unsupported Ruby syntax: anonymous splat", .{});
        return ast.makeNode(ctx.arena, ast.NoOpNode{ .loc = loc });
    };
    return ast.makeNode(ctx.arena, ast.SplatNode{ .loc = loc, .value = translateNode(ctx, expression) });
}

fn translateHashNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    // pm_hash_node_t layout: base, opening_loc (pm_location_t), elements.
    return translateHashElements(ctx, node, getNodeList(node, @sizeOf(prism.pm_node_t) + @sizeOf(prism.pm_location_t)));
}

/// Bare keyword arguments (`f(a, use_ssl: true)`) become a trailing Hash
/// argument, the way Ruby passes them to a method without keyword
/// parameters.
fn translateKeywordHashNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    // pm_keyword_hash_node_t layout: base, elements.
    return translateHashElements(ctx, node, getNodeList(node, @sizeOf(prism.pm_node_t)));
}

fn translateHashElements(ctx: *Translator, node: *prism.pm_node_t, body: prism.pm_node_list_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    var has_splat = false;
    var i: usize = 0;
    while (i < body.size) : (i += 1) {
        if (body.nodes.?[i].type == prism.PM_ASSOC_SPLAT_NODE) has_splat = true;
    }
    if (!has_splat) return translateHashPairs(ctx, loc, if (body.size == 0) &.{} else body.nodes.?[0..body.size]);

    // `{a: 1, **opts, b: 2}` merges each `**opts` into the pairs before it:
    // `{a: 1}.merge(opts).merge({b: 2})`.
    var result: ?ast.Node = null;
    var run_start: usize = 0;
    i = 0;
    while (i <= body.size) : (i += 1) {
        const at_splat = i < body.size and body.nodes.?[i].type == prism.PM_ASSOC_SPLAT_NODE;
        if (i < body.size and !at_splat) continue;
        if (i > run_start) {
            const run = translateHashPairs(ctx, loc, body.nodes.?[run_start..i]);
            result = if (result) |r| mergeCall(ctx, loc, r, run) else run;
        }
        if (at_splat) {
            const splat = @as(*prism.pm_assoc_splat_node_t, @ptrCast(@alignCast(body.nodes.?[i])));
            const value_node = splat.value orelse {
                ctx.reportError(.UnsupportedNode, loc, "unsupported Ruby syntax: anonymous keyword splat", .{});
                return ast.makeNode(ctx.arena, ast.NoOpNode{ .loc = loc });
            };
            const base = result orelse translateHashPairs(ctx, loc, &.{});
            result = mergeCall(ctx, loc, base, translateNode(ctx, value_node));
        }
        run_start = i + 1;
    }
    return result.?;
}

/// `base.merge(other)`.
fn mergeCall(ctx: *Translator, loc: ast.Location, base: ast.Node, other: ast.Node) ast.Node {
    const args = ctx.arena.alloc(ast.Node, 1);
    args[0] = other;
    return ast.makeNode(ctx.arena, ast.CallNode{ .loc = loc, .receiver = base, .method = "merge", .args = args, .block = null });
}

fn translateHashPairs(ctx: *Translator, loc: ast.Location, nodes: []const *prism.pm_node_t) ast.Node {
    const elements = ctx.arena.alloc(ast.HashPair, nodes.len);
    for (nodes, 0..) |assoc_node, i| {
        const assoc = @as(*prism.pm_assoc_node_t, @ptrCast(@alignCast(assoc_node)));
        const value_loc = locationFromPrism(ctx.source, assoc_node.location);
        elements[i] = .{
            .key = translateNode(ctx, assoc.key),
            // `value` is only omitted for the `{x:}` shorthand (value defaults
            // to a read of local `x`), which is not yet translated distinctly.
            .value = if (assoc.value) |v| translateNode(ctx, v) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = value_loc }),
        };
    }
    return ast.makeNode(ctx.arena, ast.HashLiteralNode{ .loc = loc, .elements = elements });
}

fn translateTrueNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    return ast.makeNode(ctx.arena, ast.TrueNode{
        .loc = locationFromPrism(ctx.source, node.location),
    });
}

fn translateFalseNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    return ast.makeNode(ctx.arena, ast.FalseNode{
        .loc = locationFromPrism(ctx.source, node.location),
    });
}

fn translateNilNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    return ast.makeNode(ctx.arena, ast.NilNode{
        .loc = locationFromPrism(ctx.source, node.location),
    });
}

fn translateLocalVariableRead(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const name = ctx.source[loc.offset..][0..loc.length];
    return ast.makeNode(ctx.arena, ast.LocalVariableReadNode{
        .loc = loc,
        .name = name,
    });
}

fn translateLocalVariableWrite(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const write_node = @as(*prism.pm_local_variable_write_node_t, @ptrCast(@alignCast(node)));
    const name = prism.slice(ctx.source, write_node.name_loc);
    return ast.makeNode(ctx.arena, ast.LocalVariableWriteNode{
        .loc = loc,
        .name = name,
        .value = translateNode(ctx, write_node.value),
    });
}

/// `x += v` (and `-=`, `*=`, ...) desugars to `x = x + v`, so the read and
/// the write stay two separate steps, as in Ruby.
fn translateLocalVariableOperatorWrite(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const write_node = @as(*prism.pm_local_variable_operator_write_node_t, @ptrCast(@alignCast(node)));
    const name = prism.slice(ctx.source, write_node.name_loc);
    const read = ast.makeNode(ctx.arena, ast.LocalVariableReadNode{ .loc = locationFromPrism(ctx.source, write_node.name_loc), .name = name });
    return ast.makeNode(ctx.arena, ast.LocalVariableWriteNode{
        .loc = loc,
        .name = name,
        .value = translateCompoundValue(ctx, loc, read, write_node.binary_operator_loc, write_node.value),
    });
}

/// `@x += v` desugars to `@x = @x + v`.
fn translateInstanceVariableOperatorWrite(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const write_node = @as(*prism.pm_instance_variable_operator_write_node_t, @ptrCast(@alignCast(node)));
    const name = prism.slice(ctx.source, write_node.name_loc);
    const read = ast.makeNode(ctx.arena, ast.InstanceVariableReadNode{ .loc = locationFromPrism(ctx.source, write_node.name_loc), .name = name });
    return ast.makeNode(ctx.arena, ast.InstanceVariableWriteNode{
        .loc = loc,
        .name = name,
        .value = translateCompoundValue(ctx, loc, read, write_node.binary_operator_loc, write_node.value),
    });
}

/// The right-hand side of a compound assignment: `current op value`, where
/// `operator_loc` spans the operator with its `=` (e.g. `+=`).
fn translateCompoundValue(ctx: *Translator, loc: ast.Location, current: ast.Node, operator_loc: prism.pm_location_t, value_node: *prism.pm_node_t) ast.Node {
    const operator_text = prism.slice(ctx.source, operator_loc);
    const operator = operator_text[0 .. operator_text.len - 1];
    const value = translateNode(ctx, value_node);
    if (binOpFromText(operator)) |op| {
        return ast.makeNode(ctx.arena, ast.BinaryNode{ .loc = loc, .op = op, .left = current, .right = value });
    }
    const args = ctx.arena.alloc(ast.Node, 1);
    args[0] = value;
    return ast.makeNode(ctx.arena, ast.CallNode{ .loc = loc, .receiver = current, .method = operator, .args = args, .block = null });
}

fn translateInstanceVariableRead(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const name = ctx.source[loc.offset..][0..loc.length];
    return ast.makeNode(ctx.arena, ast.InstanceVariableReadNode{
        .loc = loc,
        .name = name,
    });
}

fn translateInstanceVariableWrite(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const write_node = @as(*prism.pm_instance_variable_write_node_t, @ptrCast(@alignCast(node)));
    const name = prism.slice(ctx.source, write_node.name_loc);
    return ast.makeNode(ctx.arena, ast.InstanceVariableWriteNode{
        .loc = loc,
        .name = name,
        .value = translateNode(ctx, write_node.value),
    });
}

fn translateClassVariableRead(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const name = ctx.source[loc.offset..][0..loc.length];
    return ast.makeNode(ctx.arena, ast.ClassVariableReadNode{
        .loc = loc,
        .name = name,
    });
}

fn translateClassVariableWrite(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const write_node = @as(*prism.pm_class_variable_write_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.ClassVariableWriteNode{
        .loc = locationFromPrism(ctx.source, node.location),
        .name = prism.slice(ctx.source, write_node.name_loc),
        .value = translateNode(ctx, write_node.value),
    });
}

fn translateClassVariableOperatorWrite(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const write_node = @as(*prism.pm_class_variable_operator_write_node_t, @ptrCast(@alignCast(node)));
    const name = prism.slice(ctx.source, write_node.name_loc);
    const read = ast.makeNode(ctx.arena, ast.ClassVariableReadNode{ .loc = locationFromPrism(ctx.source, write_node.name_loc), .name = name });
    return ast.makeNode(ctx.arena, ast.ClassVariableWriteNode{
        .loc = loc,
        .name = name,
        .value = translateCompoundValue(ctx, loc, read, write_node.binary_operator_loc, write_node.value),
    });
}

fn translateGlobalVariableRead(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const name = ctx.source[loc.offset..][0..loc.length];
    return ast.makeNode(ctx.arena, ast.GlobalVariableReadNode{
        .loc = loc,
        .name = name,
    });
}

fn translateGlobalVariableWrite(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const write_node = @as(*prism.pm_global_variable_write_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.GlobalVariableWriteNode{
        .loc = loc,
        .name = prism.slice(ctx.source, write_node.name_loc),
        .value = translateNode(ctx, write_node.value),
    });
}

fn translateGlobalVariableOperatorWrite(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const write_node = @as(*prism.pm_global_variable_operator_write_node_t, @ptrCast(@alignCast(node)));
    const name = prism.slice(ctx.source, write_node.name_loc);
    const read = ast.makeNode(ctx.arena, ast.GlobalVariableReadNode{ .loc = locationFromPrism(ctx.source, write_node.name_loc), .name = name });
    return ast.makeNode(ctx.arena, ast.GlobalVariableWriteNode{
        .loc = loc,
        .name = name,
        .value = translateCompoundValue(ctx, loc, read, write_node.binary_operator_loc, write_node.value),
    });
}

fn translateConstantRead(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const name = ctx.source[loc.offset..][0..loc.length];
    return ast.makeNode(ctx.arena, ast.ConstantReadNode{
        .loc = loc,
        .name = name,
    });
}

/// `defined?(expr)` is a call of `defined?` whose single argument the
/// evaluator inspects without running it.
fn translateDefined(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const defined = @as(*prism.pm_defined_node_t, @ptrCast(@alignCast(node)));
    const args = ctx.arena.alloc(ast.Node, 1);
    args[0] = translateNode(ctx, defined.value);
    return ast.makeNode(ctx.arena, ast.CallNode{ .loc = locationFromPrism(ctx.source, node.location), .receiver = null, .method = "defined?", .args = args, .block = null });
}

fn translateConstantWrite(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const write_node = @as(*prism.pm_constant_write_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.ConstantWriteNode{
        .loc = locationFromPrism(ctx.source, node.location),
        .name = prism.slice(ctx.source, write_node.name_loc),
        .value = translateNode(ctx, write_node.value),
    });
}

/// `Parent::Name` becomes a call of `Name` on `Parent` marked
/// `constant_path` (`::Name` on `Object`), so code that resolves built-in
/// namespaces by method (`Float::INFINITY`, `Fola::Web::Request`) keeps
/// working while user-defined constants resolve as constants.
fn translateConstantPath(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const path = @as(*prism.pm_constant_path_node_t, @ptrCast(@alignCast(node)));
    const name_loc = locationFromPrism(ctx.source, path.name_loc);
    const name = ctx.source[name_loc.offset..][0..name_loc.length];
    const receiver = if (path.parent) |parent| translateNode(ctx, parent) else ast.makeNode(ctx.arena, ast.ConstantReadNode{ .loc = name_loc, .name = "Object" });
    return ast.makeNode(ctx.arena, ast.CallNode{ .loc = locationFromPrism(ctx.source, node.location), .receiver = receiver, .method = name, .args = &.{}, .block = null, .constant_path = true });
}

fn translateSelfNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    return ast.makeNode(ctx.arena, ast.SelfNode{
        .loc = locationFromPrism(ctx.source, node.location),
    });
}

fn translateMethodDef(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const def = @as(*prism.pm_def_node_t, @ptrCast(@alignCast(node)));
    const name = prism.slice(ctx.source, def.name_loc);

    var kind: ast.MethodKind = .instance;
    var recv: ?ast.Node = null;
    if (def.receiver) |receiver| {
        kind = .singleton;
        if (receiver.type != prism.PM_SELF_NODE) recv = translateNode(ctx, receiver);
    }

    return ast.makeNode(ctx.arena, ast.DefNode{
        .loc = loc,
        .name = name,
        .params = translateParameters(ctx, def.parameters),
        .body = if (def.body) |b| translateNode(ctx, b) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
        .kind = kind,
        .receiver = recv,
    });
}

fn translateForwardingSuperNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const n = @as(*prism.pm_forwarding_super_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.SuperNode{
        .loc = locationFromPrism(ctx.source, node.location),
        .args = &.{},
        .block = if (n.block) |b| translateNode(ctx, &b.base) else null,
        .forward_args = true,
    });
}

fn translateSuperNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const n = @as(*prism.pm_super_node_t, @ptrCast(@alignCast(node)));
    var args: []ast.Node = &.{};
    if (n.arguments) |arguments| {
        args = ctx.arena.alloc(ast.Node, arguments.arguments.size);
        for (0..arguments.arguments.size) |i| args[i] = translateNode(ctx, arguments.arguments.nodes.?[i]);
    }
    return ast.makeNode(ctx.arena, ast.SuperNode{
        .loc = locationFromPrism(ctx.source, node.location),
        .args = args,
        .block = if (n.block) |b| translateNode(ctx, b) else null,
        .forward_args = false,
    });
}

//------------------------------------------------------------------------------
// Parameter translation
//------------------------------------------------------------------------------

fn paramFromRequired(ctx: *Translator, node: *prism.pm_node_t) ast.ParameterNode {
    _ = @as(*prism.pm_required_parameter_node_t, @ptrCast(@alignCast(node)));
    const loc = locationFromPrism(ctx.source, node.location);
    return .{ .loc = loc, .name = ctx.source[loc.offset..][0..loc.length], .default_value = null, .kind = .positional };
}

fn paramFromOptional(ctx: *Translator, node: *prism.pm_node_t) ast.ParameterNode {
    const n = @as(*prism.pm_optional_parameter_node_t, @ptrCast(@alignCast(node)));
    const loc = locationFromPrism(ctx.source, node.location);
    return .{
        .loc = loc,
        .name = prism.slice(ctx.source, n.name_loc),
        .default_value = translateNode(ctx, n.value),
        .kind = .positional,
    };
}

fn paramFromRest(ctx: *Translator, node: *prism.pm_node_t) ast.ParameterNode {
    const n = @as(*prism.pm_rest_parameter_node_t, @ptrCast(@alignCast(node)));
    const loc = locationFromPrism(ctx.source, node.location);
    const name: []const u8 = if (n.name_loc.length != 0) prism.slice(ctx.source, n.name_loc) else "";
    return .{ .loc = loc, .name = name, .default_value = null, .kind = .rest };
}

fn paramFromKeywordRest(ctx: *Translator, node: *prism.pm_node_t) ast.ParameterNode {
    const n = @as(*prism.pm_keyword_rest_parameter_node_t, @ptrCast(@alignCast(node)));
    const loc = locationFromPrism(ctx.source, node.location);
    const name: []const u8 = if (n.name_loc.length != 0) prism.slice(ctx.source, n.name_loc) else "";
    return .{ .loc = loc, .name = name, .default_value = null, .kind = .keyword_rest };
}

fn paramFromBlock(ctx: *Translator, node: *prism.pm_node_t) ast.ParameterNode {
    const n = @as(*prism.pm_block_parameter_node_t, @ptrCast(@alignCast(node)));
    const loc = locationFromPrism(ctx.source, node.location);
    const name: []const u8 = if (n.name_loc.length != 0) prism.slice(ctx.source, n.name_loc) else "";
    return .{ .loc = loc, .name = name, .default_value = null, .kind = .block };
}

/// Keyword parameter `name_loc` spans include the trailing `:` (there is no
/// separate operator location on these node types), so strip it.
fn keywordParamName(ctx: *Translator, name_loc: prism.pm_location_t) []const u8 {
    const raw = prism.slice(ctx.source, name_loc);
    return if (std.mem.endsWith(u8, raw, ":")) raw[0 .. raw.len - 1] else raw;
}

/// A keyword parameter is either required or optional; both live in the
/// same `keywords` list on `ParametersNode`, distinguished by node type.
fn paramFromKeyword(ctx: *Translator, node: *prism.pm_node_t) ?ast.ParameterNode {
    const loc = locationFromPrism(ctx.source, node.location);
    switch (node.type) {
        prism.PM_REQUIRED_KEYWORD_PARAMETER_NODE => {
            const n = @as(*prism.pm_required_keyword_parameter_node_t, @ptrCast(@alignCast(node)));
            return .{ .loc = loc, .name = keywordParamName(ctx, n.name_loc), .default_value = null, .kind = .keyword };
        },
        prism.PM_OPTIONAL_KEYWORD_PARAMETER_NODE => {
            const n = @as(*prism.pm_optional_keyword_parameter_node_t, @ptrCast(@alignCast(node)));
            return .{ .loc = loc, .name = keywordParamName(ctx, n.name_loc), .default_value = translateNode(ctx, n.value), .kind = .keyword };
        },
        else => return null,
    }
}

/// Translate a Prism `ParametersNode` into a flat `[]ast.ParameterNode`, in
/// declaration order: requireds, optionals, rest, posts, keywords,
/// keyword_rest, block.
fn translateParameters(ctx: *Translator, params_ptr: ?*prism.pm_parameters_node_t) []ast.ParameterNode {
    const p = params_ptr orelse return &.{};

    const upper_bound = p.requireds.size + p.optionals.size + p.posts.size + p.keywords.size +
        (if (p.rest != null) @as(usize, 1) else 0) +
        (if (p.keyword_rest != null) @as(usize, 1) else 0) +
        (if (p.block != null) @as(usize, 1) else 0);

    const out = ctx.arena.alloc(ast.ParameterNode, upper_bound);
    var idx: usize = 0;

    var i: usize = 0;
    while (i < p.requireds.size) : (i += 1) {
        out[idx] = paramFromRequired(ctx, p.requireds.nodes.?[i]);
        idx += 1;
    }
    i = 0;
    while (i < p.optionals.size) : (i += 1) {
        out[idx] = paramFromOptional(ctx, p.optionals.nodes.?[i]);
        idx += 1;
    }
    if (p.rest) |rest_ptr| {
        if (rest_ptr.type == prism.PM_REST_PARAMETER_NODE) {
            out[idx] = paramFromRest(ctx, rest_ptr);
            idx += 1;
        }
    }
    i = 0;
    while (i < p.posts.size) : (i += 1) {
        out[idx] = paramFromRequired(ctx, p.posts.nodes.?[i]);
        idx += 1;
    }
    i = 0;
    while (i < p.keywords.size) : (i += 1) {
        if (paramFromKeyword(ctx, p.keywords.nodes.?[i])) |param| {
            out[idx] = param;
            idx += 1;
        }
    }
    if (p.keyword_rest) |kwrest_ptr| {
        if (kwrest_ptr.type == prism.PM_KEYWORD_REST_PARAMETER_NODE) {
            out[idx] = paramFromKeywordRest(ctx, kwrest_ptr);
            idx += 1;
        }
    }
    if (p.block) |block_ptr| {
        if (block_ptr.type == prism.PM_BLOCK_PARAMETER_NODE) {
            out[idx] = paramFromBlock(ctx, block_ptr);
            idx += 1;
        }
    }

    return out[0..idx];
}

fn translateClassDef(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const class = @as(*prism.pm_class_node_t, @ptrCast(@alignCast(node)));
    // `constant_path` is the class's own name expression (e.g. `Foo` or
    // `Foo::Bar`); its location covers just the name, not the whole
    // `class ... end` block.
    const name = ctx.source[class.constant_path.location.start..][0..class.constant_path.location.length];
    return ast.makeNode(ctx.arena, ast.ClassDefNode{
        .loc = loc,
        .name = name,
        .superclass = if (class.superclass) |s| translateNode(ctx, s) else null,
        .body = if (class.body) |b| translateNode(ctx, b) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
    });
}

/// `class << expr ... end` is desugared: every `def` directly in the body
/// becomes `def expr.name` (`def self.name` for `class << self`), `attr_*`
/// macros become singleton getter/setter defs, and bare `private`/`public`/
/// `protected` are dropped.
fn translateSingletonClass(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const sc = @as(*prism.pm_singleton_class_node_t, @ptrCast(@alignCast(node)));
    const is_self = sc.expression.type == prism.PM_SELF_NODE;
    const recv: ?ast.Node = if (is_self) null else translateNode(ctx, sc.expression);
    const body = if (sc.body) |b| translateNode(ctx, b) else return ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc });
    var out: std.ArrayList(ast.Node) = .empty;
    switch (body) {
        .statements => |st| for (st.statements) |stmt| retargetSingleton(ctx, stmt, recv, &out),
        else => retargetSingleton(ctx, body, recv, &out),
    }
    return ast.makeNode(ctx.arena, ast.StatementsNode{ .loc = loc, .statements = out.toOwnedSlice(ctx.arena.allocator) catch @panic("OOM") });
}

fn retargetSingleton(ctx: *Translator, stmt: ast.Node, recv: ?ast.Node, out: *std.ArrayList(ast.Node)) void {
    const a = ctx.arena.allocator;
    switch (stmt) {
        .def => |d| {
            d.kind = .singleton;
            d.receiver = recv;
            out.append(a, stmt) catch @panic("OOM");
        },
        .call => |c| {
            if (c.receiver == null) {
                const m = c.method;
                if (c.args.len == 0 and (std.mem.eql(u8, m, "private") or std.mem.eql(u8, m, "public") or std.mem.eql(u8, m, "protected"))) return;
                const reader = std.mem.eql(u8, m, "attr_reader") or std.mem.eql(u8, m, "attr_accessor");
                const writer = std.mem.eql(u8, m, "attr_writer") or std.mem.eql(u8, m, "attr_accessor");
                if (reader or writer) {
                    for (c.args) |arg| {
                        const name = switch (arg) {
                            .symbol_literal => |sy| sy.value,
                            else => continue,
                        };
                        const ivar = std.fmt.allocPrint(a, "@{s}", .{name}) catch @panic("OOM");
                        if (reader) out.append(a, ast.makeNode(ctx.arena, ast.DefNode{
                            .loc = c.loc,
                            .name = name,
                            .params = &.{},
                            .body = ast.makeNode(ctx.arena, ast.InstanceVariableReadNode{ .loc = c.loc, .name = ivar }),
                            .kind = .singleton,
                            .receiver = recv,
                        })) catch @panic("OOM");
                        if (writer) {
                            const params = ctx.arena.alloc(ast.ParameterNode, 1);
                            params[0] = .{ .loc = c.loc, .name = "value", .default_value = null, .kind = .positional };
                            out.append(a, ast.makeNode(ctx.arena, ast.DefNode{
                                .loc = c.loc,
                                .name = std.fmt.allocPrint(a, "{s}=", .{name}) catch @panic("OOM"),
                                .params = params,
                                .body = ast.makeNode(ctx.arena, ast.InstanceVariableWriteNode{
                                    .loc = c.loc,
                                    .name = ivar,
                                    .value = ast.makeNode(ctx.arena, ast.LocalVariableReadNode{ .loc = c.loc, .name = "value" }),
                                }),
                                .kind = .singleton,
                                .receiver = recv,
                            })) catch @panic("OOM");
                        }
                    }
                    return;
                }
            }
            out.append(a, stmt) catch @panic("OOM");
        },
        else => out.append(a, stmt) catch @panic("OOM"),
    }
}

fn translateModuleDef(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const module = @as(*prism.pm_module_node_t, @ptrCast(@alignCast(node)));
    const name = ctx.source[module.constant_path.location.start..][0..module.constant_path.location.length];
    return ast.makeNode(ctx.arena, ast.ModuleDefNode{
        .loc = loc,
        .name = name,
        .body = if (module.body) |b| translateNode(ctx, b) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
    });
}

/// Translate a call-node method/operator name into a Fola binary operator,
/// or null if it does not name one.
fn binOpFromText(text: []const u8) ?ast.BinOp {
    const map = .{
        .{ "+", ast.BinOp.add },         .{ "-", ast.BinOp.sub },
        .{ "*", ast.BinOp.mul },         .{ "/", ast.BinOp.div },
        .{ "%", ast.BinOp.mod },         .{ "**", ast.BinOp.pow },
        .{ "==", ast.BinOp.eq },         .{ "!=", ast.BinOp.neq },
        .{ "<", ast.BinOp.lt },          .{ ">", ast.BinOp.gt },
        .{ "<=", ast.BinOp.leq },        .{ ">=", ast.BinOp.geq },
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
    const loc = locationFromPrism(ctx.source, node.location);
    const call = @as(*prism.pm_call_node_t, @ptrCast(@alignCast(node)));
    var message = prism.slice(ctx.source, call.message_loc);

    // Index reads/writes (`recv[i]`, `recv[i] = value`) arrive with a
    // `message_loc` spanning the bracketed index (e.g. `[i]`); normalize to
    // the `[]` / `[]=` method names and let the arguments carry the index.
    if (message.len > 0 and message[0] == '[') {
        message = if (call.equal_loc.length > 0) "[]=" else "[]";
    } else if (call.equal_loc.length > 0) {
        // Attribute writes (`recv.attr = value`, `self.attr = value`) are
        // CallNodes whose `message_loc` covers just the read name while
        // `equal_loc` marks the `=`. Append it so the call resolves to the
        // `attr=` setter method.
        const buf = ctx.arena.alloc(u8, message.len + 1);
        @memcpy(buf[0..message.len], message);
        buf[message.len] = '=';
        message = buf;
    }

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
            args[i] = translateArrayElement(ctx, body.nodes.?[i]);
        }
    }

    // `loop do ... end` (no receiver, no arguments, a literal block without
    // parameters) is `while true ... end`: `break value` ends it with the
    // value, and `next` starts the next round.
    if (call.receiver == null and args.len == 0 and std.mem.eql(u8, message, "loop")) if (call.block) |block_ptr| {
        if (block_ptr.type == prism.PM_BLOCK_NODE) {
            const block = @as(*prism.pm_block_node_t, @ptrCast(@alignCast(block_ptr)));
            if (block.parameters == null) {
                const body = if (block.body) |b| translateNode(ctx, b) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc });
                return ast.makeWhile(ctx.arena, ast.makeTrue(ctx.arena), body);
            }
        }
    };

    var block_arg: ?ast.Node = null;
    if (call.block) |b| if (b.type == prism.PM_BLOCK_ARGUMENT_NODE) {
        const block_argument = @as(*prism.pm_block_argument_node_t, @ptrCast(@alignCast(b)));
        if (block_argument.expression) |expression| if (expression.type != prism.PM_SYMBOL_NODE) {
            block_arg = translateNode(ctx, expression);
        };
    };

    return ast.makeNode(ctx.arena, ast.CallNode{
        .loc = loc,
        .receiver = if (call.receiver) |r| translateNode(ctx, r) else null,
        .method = message,
        .args = args,
        .block = if (block_arg != null) null else if (call.block) |b| translateCallBlock(ctx, b) else null,
        .block_arg = block_arg,
    });
}

/// The parameter a `&:name` block binds its argument to; not a valid Ruby
/// identifier, so it can't shadow or be shadowed by a user variable.
const symbol_block_param = "&receiver";

/// A call's block: a literal block, or `&:name`, which becomes the block
/// `{ |receiver| receiver.name }`.
fn translateCallBlock(ctx: *Translator, node: *prism.pm_node_t) ?ast.Node {
    if (node.type != prism.PM_BLOCK_ARGUMENT_NODE) return translateNode(ctx, node);
    const loc = locationFromPrism(ctx.source, node.location);
    const block_arg = @as(*prism.pm_block_argument_node_t, @ptrCast(@alignCast(node)));
    const expression = block_arg.expression orelse {
        ctx.reportError(.UnsupportedNode, loc, "unsupported Ruby syntax: anonymous block argument", .{});
        return null;
    };
    if (expression.type != prism.PM_SYMBOL_NODE) {
        ctx.reportError(.UnsupportedNode, loc, "unsupported Ruby syntax: block argument other than a Symbol", .{});
        return null;
    }
    const symbol_node = @as(*prism.pm_symbol_node_t, @ptrCast(@alignCast(expression)));
    const params = ctx.arena.alloc(ast.ParameterNode, 1);
    params[0] = .{ .loc = loc, .name = symbol_block_param, .default_value = null, .kind = .positional };
    const body = ast.makeNode(ctx.arena, ast.CallNode{
        .loc = loc,
        .receiver = ast.makeNode(ctx.arena, ast.LocalVariableReadNode{ .loc = loc, .name = symbol_block_param }),
        .method = prism.stringValue(symbol_node.unescaped),
        .args = &.{},
        .block = null,
    });
    return ast.makeNode(ctx.arena, ast.BlockNode{ .loc = loc, .params = params, .body = body });
}

/// `->(params) { body }` is `lambda { |params| body }`.
fn translateLambdaNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const lambda = @as(*prism.pm_lambda_node_t, @ptrCast(@alignCast(node)));
    var params: []ast.ParameterNode = &.{};
    if (lambda.parameters) |params_ptr| {
        if (params_ptr.type == prism.PM_BLOCK_PARAMETERS_NODE) {
            const bp = @as(*prism.pm_block_parameters_node_t, @ptrCast(@alignCast(params_ptr)));
            params = translateParameters(ctx, bp.parameters);
        }
    }
    const block = ast.makeNode(ctx.arena, ast.BlockNode{
        .loc = loc,
        .params = params,
        .body = if (lambda.body) |b| translateNode(ctx, b) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
    });
    return ast.makeNode(ctx.arena, ast.CallNode{ .loc = loc, .receiver = null, .method = "lambda", .args = &.{}, .block = block });
}

fn translateBlockNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const block = @as(*prism.pm_block_node_t, @ptrCast(@alignCast(node)));

    var params: []ast.ParameterNode = &.{};
    if (block.parameters) |params_ptr| {
        if (params_ptr.type == prism.PM_BLOCK_PARAMETERS_NODE) {
            const bp = @as(*prism.pm_block_parameters_node_t, @ptrCast(@alignCast(params_ptr)));
            params = translateParameters(ctx, bp.parameters);
        }
        // Numbered (`_1`) and `it`-implicit block parameters have no
        // declared parameter list to translate; `params` stays empty.
    }

    return ast.makeNode(ctx.arena, ast.BlockNode{
        .loc = loc,
        .params = params,
        .body = if (block.body) |b| translateNode(ctx, b) else ast.makeNode(ctx.arena, ast.NilNode{ .loc = loc }),
    });
}

fn translateReturnNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const return_node = @as(*prism.pm_return_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.ReturnNode{
        .loc = loc,
        .value = translateJumpValue(ctx, return_node.arguments),
    });
}

/// The value of a `return`, `break` or `next`: none, the one argument, or
/// an Array of several (`return a, b` returns `[a, b]`).
fn translateJumpValue(ctx: *Translator, arguments: ?*prism.pm_arguments_node_t) ?ast.Node {
    const list = (arguments orelse return null).arguments;
    if (list.size == 0) return null;
    if (list.size == 1 and list.nodes.?[0].type != prism.PM_SPLAT_NODE) return translateNode(ctx, list.nodes.?[0]);
    const elements = ctx.arena.alloc(ast.Node, list.size);
    for (elements, 0..) |*element, i| element.* = translateArrayElement(ctx, list.nodes.?[i]);
    return ast.makeNode(ctx.arena, ast.ArrayLiteralNode{ .loc = locationFromPrism(ctx.source, arguments.?.base.location), .elements = elements });
}

/// `for x in ...` binds one local; `for a, b in ...` several, which
/// destructure each element. Other targets are rejected.
fn translateForVars(ctx: *Translator, index: *prism.pm_node_t) []ast.LocalVariableReadNode {
    if (index.type == prism.PM_LOCAL_VARIABLE_TARGET_NODE) {
        const vars = ctx.arena.alloc(ast.LocalVariableReadNode, 1);
        vars[0] = .{ .loc = locationFromPrism(ctx.source, index.location), .name = prism.slice(ctx.source, index.location) };
        return vars;
    }
    if (index.type == prism.PM_MULTI_TARGET_NODE) {
        const multi = @as(*prism.pm_multi_target_node_t, @ptrCast(@alignCast(index)));
        const lefts = multi.lefts;
        const simple = multi.rest == null and multi.rights.size == 0 and for (0..lefts.size) |i| {
            if (lefts.nodes.?[i].type != prism.PM_LOCAL_VARIABLE_TARGET_NODE) break false;
        } else true;
        if (simple) {
            const vars = ctx.arena.alloc(ast.LocalVariableReadNode, lefts.size);
            for (vars, 0..) |*v, i| {
                const target = lefts.nodes.?[i];
                v.* = .{ .loc = locationFromPrism(ctx.source, target.location), .name = prism.slice(ctx.source, target.location) };
            }
            return vars;
        }
    }
    ctx.reportError(.UnsupportedNode, locationFromPrism(ctx.source, index.location), "unsupported Ruby syntax: `for` variable other than local variables", .{});
    return &.{};
}

/// `a, b = value` (and nested target lists, whose `value` is null).
fn translateMultiWrite(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const write = @as(*prism.pm_multi_write_node_t, @ptrCast(@alignCast(node)));
    return translateTargetList(ctx, node, write.lefts, write.rest, write.rights, translateNode(ctx, write.value));
}

fn translateTargetList(ctx: *Translator, node: *prism.pm_node_t, lefts: prism.pm_node_list_t, rest: ?*prism.pm_node_t, rights: prism.pm_node_list_t, value: ?ast.Node) ast.Node {
    const left_targets = ctx.arena.alloc(ast.Node, lefts.size);
    for (left_targets, 0..) |*t, i| t.* = translateTarget(ctx, lefts.nodes.?[i]);
    const right_targets = ctx.arena.alloc(ast.Node, rights.size);
    for (right_targets, 0..) |*t, i| t.* = translateTarget(ctx, rights.nodes.?[i]);
    var rest_target: ?ast.Node = null;
    if (rest) |r| {
        // `a, = list` (an implicit rest) and a bare `*` discard the rest.
        if (r.type == prism.PM_SPLAT_NODE) {
            const splat = @as(*prism.pm_splat_node_t, @ptrCast(@alignCast(r)));
            if (splat.expression) |e| rest_target = translateTarget(ctx, e);
        }
    }
    return ast.makeNode(ctx.arena, ast.MultiWriteNode{
        .loc = locationFromPrism(ctx.source, node.location),
        .lefts = left_targets,
        .has_rest = rest != null,
        .rest = rest_target,
        .rights = right_targets,
        .value = value,
    });
}

/// One target of a multiple assignment (see `ast.MultiWriteNode`).
fn translateTarget(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const name = prism.slice(ctx.source, node.location);
    switch (node.type) {
        prism.PM_LOCAL_VARIABLE_TARGET_NODE => return ast.makeNode(ctx.arena, ast.LocalVariableReadNode{ .loc = loc, .name = name }),
        prism.PM_INSTANCE_VARIABLE_TARGET_NODE => return ast.makeNode(ctx.arena, ast.InstanceVariableReadNode{ .loc = loc, .name = name }),
        prism.PM_GLOBAL_VARIABLE_TARGET_NODE => return ast.makeNode(ctx.arena, ast.GlobalVariableReadNode{ .loc = loc, .name = name }),
        prism.PM_CLASS_VARIABLE_TARGET_NODE => return ast.makeNode(ctx.arena, ast.ClassVariableReadNode{ .loc = loc, .name = name }),
        prism.PM_INDEX_TARGET_NODE => {
            const target = @as(*prism.pm_index_target_node_t, @ptrCast(@alignCast(node)));
            if (target.block == null) return makeCallTarget(ctx, loc, target.receiver, "[]", target.arguments);
        },
        prism.PM_CALL_TARGET_NODE => {
            const target = @as(*prism.pm_call_target_node_t, @ptrCast(@alignCast(node)));
            if (!isSafeNavigation(ctx, target.call_operator_loc)) {
                return makeCallTarget(ctx, loc, target.receiver, prism.slice(ctx.source, target.message_loc), null);
            }
        },
        prism.PM_MULTI_TARGET_NODE => {
            const multi = @as(*prism.pm_multi_target_node_t, @ptrCast(@alignCast(node)));
            return translateTargetList(ctx, node, multi.lefts, multi.rest, multi.rights, null);
        },
        else => {},
    }
    ctx.reportError(.UnsupportedNode, loc, "unsupported Ruby syntax: assignment target {s}", .{prism.nodeTypeName(node)});
    return ast.makeNoOp(ctx.arena);
}

fn isSafeNavigation(ctx: *Translator, call_operator_loc: prism.pm_location_t) bool {
    return std.mem.eql(u8, prism.slice(ctx.source, call_operator_loc), "&.");
}

/// A `recv.name` / `recv[args]` read, as the target of a multiple or
/// compound assignment.
fn makeCallTarget(ctx: *Translator, loc: ast.Location, receiver: *prism.pm_node_t, method: []const u8, arguments: ?*prism.pm_arguments_node_t) ast.Node {
    var args: []ast.Node = &.{};
    if (arguments) |a| {
        args = ctx.arena.alloc(ast.Node, a.arguments.size);
        for (args, 0..) |*arg, i| arg.* = translateNode(ctx, a.arguments.nodes.?[i]);
    }
    return ast.makeNode(ctx.arena, ast.CallNode{ .loc = loc, .receiver = translateNode(ctx, receiver), .method = method, .args = args, .block = null });
}

/// `target ||= value` or `target &&= value`, by `node`'s type.
fn makeLogicalOpAssign(ctx: *Translator, node: *prism.pm_node_t, target: ast.Node, value: *prism.pm_node_t) ast.Node {
    const is_or = switch (node.type) {
        prism.PM_LOCAL_VARIABLE_OR_WRITE_NODE, prism.PM_INSTANCE_VARIABLE_OR_WRITE_NODE, prism.PM_GLOBAL_VARIABLE_OR_WRITE_NODE, prism.PM_INDEX_OR_WRITE_NODE, prism.PM_CALL_OR_WRITE_NODE, prism.PM_CONSTANT_PATH_OR_WRITE_NODE => true,
        else => false,
    };
    return ast.makeNode(ctx.arena, ast.OpAssignNode{
        .loc = locationFromPrism(ctx.source, node.location),
        .target = target,
        .op = if (is_or) .or_ else .and_,
        .value = translateNode(ctx, value),
    });
}

/// The operator of `op=` (`operator_loc` spans `op=`).
fn opAssignOperator(ctx: *Translator, operator_loc: prism.pm_location_t) ast.OpAssignOp {
    const text = prism.slice(ctx.source, operator_loc);
    const operator = text[0 .. text.len - 1];
    return if (binOpFromText(operator)) |op| .{ .binary = op } else .{ .method = operator };
}

/// `recv[args] op= value`, `||=` and `&&=`.
fn translateIndexOpAssign(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    // The three node kinds share their layout up to `block`.
    const write = @as(*prism.pm_index_or_write_node_t, @ptrCast(@alignCast(node)));
    const receiver = write.receiver orelse {
        ctx.reportError(.UnsupportedNode, loc, "unsupported Ruby syntax: index assignment without a receiver", .{});
        return ast.makeNoOp(ctx.arena);
    };
    if (write.block != null or isSafeNavigation(ctx, write.call_operator_loc)) {
        ctx.reportError(.UnsupportedNode, loc, "unsupported Ruby syntax: {s}", .{prism.nodeTypeName(node)});
        return ast.makeNoOp(ctx.arena);
    }
    const target = makeCallTarget(ctx, loc, receiver, "[]", write.arguments);
    if (node.type != prism.PM_INDEX_OPERATOR_WRITE_NODE) return makeLogicalOpAssign(ctx, node, target, write.value);
    const op_write = @as(*prism.pm_index_operator_write_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.OpAssignNode{
        .loc = loc,
        .target = target,
        .op = opAssignOperator(ctx, op_write.binary_operator_loc),
        .value = translateNode(ctx, op_write.value),
    });
}

/// `recv.name op= value`, `||=` and `&&=`.
fn translateCallOpAssign(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    // The three node kinds share their layout up to `write_name`.
    const write = @as(*prism.pm_call_or_write_node_t, @ptrCast(@alignCast(node)));
    const receiver = write.receiver orelse {
        ctx.reportError(.UnsupportedNode, loc, "unsupported Ruby syntax: attribute assignment without a receiver", .{});
        return ast.makeNoOp(ctx.arena);
    };
    if (isSafeNavigation(ctx, write.call_operator_loc)) {
        ctx.reportError(.UnsupportedNode, loc, "unsupported Ruby syntax: {s} with `&.`", .{prism.nodeTypeName(node)});
        return ast.makeNoOp(ctx.arena);
    }
    const target = makeCallTarget(ctx, loc, receiver, prism.slice(ctx.source, write.message_loc), null);
    if (node.type != prism.PM_CALL_OPERATOR_WRITE_NODE) return makeLogicalOpAssign(ctx, node, target, write.value);
    const op_write = @as(*prism.pm_call_operator_write_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.OpAssignNode{
        .loc = loc,
        .target = target,
        .op = opAssignOperator(ctx, op_write.binary_operator_loc),
        .value = translateNode(ctx, op_write.value),
    });
}

fn translateYieldNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const yield_node = @as(*prism.pm_yield_node_t, @ptrCast(@alignCast(node)));
    var args: []ast.Node = &.{};
    if (yield_node.arguments) |arguments_node| {
        const body = arguments_node.arguments;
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
    const loc = locationFromPrism(ctx.source, node.location);
    const if_node = @as(*prism.pm_if_node_t, @ptrCast(@alignCast(node)));

    const condition = translateNode(ctx, if_node.predicate);
    const then_branch = translateOptionalStatements(ctx, if_node.statements, loc);

    var elsif_list: std.ArrayList(ast.ElsifBranch) = .empty;
    defer elsif_list.deinit(ctx.allocator);

    var else_branch: ?ast.Node = null;
    var subsequent = if_node.subsequent;
    while (subsequent) |subs| {
        if (subs.type == prism.PM_IF_NODE) {
            const elsif_node = @as(*prism.pm_if_node_t, @ptrCast(@alignCast(subs)));
            const elsif_loc = locationFromPrism(ctx.source, subs.location);
            elsif_list.append(ctx.allocator, .{
                .loc = elsif_loc,
                .condition = translateNode(ctx, elsif_node.predicate),
                .body = translateOptionalStatements(ctx, elsif_node.statements, elsif_loc),
            }) catch @panic("OOM allocating elsif branch");
            subsequent = elsif_node.subsequent;
        } else if (subs.type == prism.PM_ELSE_NODE) {
            const else_node = @as(*prism.pm_else_node_t, @ptrCast(@alignCast(subs)));
            else_branch = translateOptionalStatements(ctx, else_node.statements, locationFromPrism(ctx.source, subs.location));
            subsequent = null;
        } else {
            subsequent = null;
        }
    }

    const elsif_branches = ctx.arena.alloc(ast.ElsifBranch, elsif_list.items.len);
    @memcpy(elsif_branches, elsif_list.items);

    return ast.makeNode(ctx.arena, ast.IfNode{
        .loc = loc,
        .condition = condition,
        .then_branch = then_branch,
        .elsif_branches = elsif_branches,
        .else_branch = else_branch,
    });
}

fn translateUnlessNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const unless_node = @as(*prism.pm_unless_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.UnlessNode{
        .loc = loc,
        .condition = translateNode(ctx, unless_node.predicate),
        .then_branch = translateOptionalStatements(ctx, unless_node.statements, loc),
        .else_branch = if (unless_node.else_clause) |e| translateOptionalStatements(ctx, e.statements, locationFromPrism(ctx.source, e.base.location)) else null,
    });
}

fn translateWhileNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const while_node = @as(*prism.pm_while_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.WhileNode{
        .loc = loc,
        .condition = translateNode(ctx, while_node.predicate),
        .body = translateOptionalStatements(ctx, while_node.statements, loc),
        .do_while = node.flags & prism.PM_LOOP_FLAGS_BEGIN_MODIFIER != 0,
    });
}

fn translateUntilNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const until_node = @as(*prism.pm_until_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.WhileNode{
        .loc = loc,
        .condition = ast.makeUnary(ctx.arena, .not, translateNode(ctx, until_node.predicate)),
        .body = translateOptionalStatements(ctx, until_node.statements, loc),
        .do_while = node.flags & prism.PM_LOOP_FLAGS_BEGIN_MODIFIER != 0,
    });
}

fn translateForNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const for_node = @as(*prism.pm_for_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.ForNode{
        .loc = loc,
        .vars = translateForVars(ctx, for_node.index),
        .iterable = translateNode(ctx, for_node.collection),
        .body = translateOptionalStatements(ctx, for_node.statements, loc),
    });
}

fn translateCaseNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const case_node = @as(*prism.pm_case_node_t, @ptrCast(@alignCast(node)));

    const body = case_node.conditions;
    const whens = ctx.arena.alloc(ast.WhenNode, body.size);
    var i: usize = 0;
    while (i < body.size) : (i += 1) {
        const when_node = translateNode(ctx, body.nodes.?[i]);
        whens[i] = when_node.when_node.*;
    }

    return ast.makeNode(ctx.arena, ast.CaseNode{
        .loc = loc,
        .expression = if (case_node.predicate) |p| translateNode(ctx, p) else null,
        .whens = whens,
        .else_branch = if (case_node.else_clause) |e| translateOptionalStatements(ctx, e.statements, locationFromPrism(ctx.source, e.base.location)) else null,
    });
}

fn translateCaseMatchNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const match = @as(*prism.pm_case_match_node_t, @ptrCast(@alignCast(node)));
    const clauses = ctx.arena.alloc(ast.InClause, match.conditions.size);
    for (clauses, 0..) |*clause, i| {
        const in_node = @as(*prism.pm_in_node_t, @ptrCast(@alignCast(match.conditions.nodes.?[i])));
        var pattern = in_node.pattern;
        var guard: ?ast.Node = null;
        var guard_unless = false;
        // `in pattern if guard` / `in pattern unless guard` reach us as a
        // modifier `if`/`unless` whose body is the pattern.
        if (pattern.type == prism.PM_IF_NODE) {
            const guarded = @as(*prism.pm_if_node_t, @ptrCast(@alignCast(pattern)));
            if (guarded.statements) |statements| {
                if (statements.body.size == 1) {
                    pattern = statements.body.nodes.?[0];
                    guard = translateNode(ctx, guarded.predicate);
                }
            }
        } else if (pattern.type == prism.PM_UNLESS_NODE) {
            const guarded = @as(*prism.pm_unless_node_t, @ptrCast(@alignCast(pattern)));
            if (guarded.statements) |statements| {
                if (statements.body.size == 1) {
                    pattern = statements.body.nodes.?[0];
                    guard = translateNode(ctx, guarded.predicate);
                    guard_unless = true;
                }
            }
        }
        clause.* = .{
            .pattern = translatePattern(ctx, pattern),
            .guard = guard,
            .guard_unless = guard_unless,
            .body = translateOptionalStatements(ctx, in_node.statements, locationFromPrism(ctx.source, in_node.base.location)),
        };
    }
    return ast.makeNode(ctx.arena, ast.CaseMatchNode{
        .loc = locationFromPrism(ctx.source, node.location),
        .expression = if (match.predicate) |p| translateNode(ctx, p) else ast.makeNil(ctx.arena),
        .clauses = clauses,
        .else_branch = if (match.else_clause) |e| translateOptionalStatements(ctx, e.statements, locationFromPrism(ctx.source, e.base.location)) else null,
    });
}

/// `value in pattern` (true or false) and `value => pattern` (nil, or
/// `NoMatchingPatternError`), as one-clause `case`/`in`s (see
/// `ast.CaseMatchNode`).
fn translateOneLineMatch(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const match = @as(*prism.pm_match_node_t, @ptrCast(@alignCast(node)));
    const predicate = node.type == prism.PM_MATCH_PREDICATE_NODE;
    const clauses = ctx.arena.alloc(ast.InClause, 1);
    clauses[0] = .{
        .pattern = translatePattern(ctx, match.pattern),
        .guard = null,
        .body = if (predicate) ast.makeTrue(ctx.arena) else ast.makeNil(ctx.arena),
    };
    return ast.makeNode(ctx.arena, ast.CaseMatchNode{
        .loc = locationFromPrism(ctx.source, node.location),
        .expression = translateNode(ctx, match.value),
        .clauses = clauses,
        .else_branch = if (predicate) ast.makeFalse(ctx.arena) else null,
    });
}

fn translatePattern(ctx: *Translator, node: *prism.pm_node_t) ast.Pattern {
    switch (node.type) {
        prism.PM_IMPLICIT_NODE => return translatePattern(ctx, @as(*prism.pm_implicit_node_t, @ptrCast(@alignCast(node))).value),
        prism.PM_LOCAL_VARIABLE_TARGET_NODE => {
            const name = prism.slice(ctx.source, node.location);
            return if (std.mem.eql(u8, name, "_")) .wildcard else .{ .binding = name };
        },
        prism.PM_ARRAY_PATTERN_NODE => {
            const array_pattern = @as(*prism.pm_array_pattern_node_t, @ptrCast(@alignCast(node)));
            const elements = ctx.arena.alloc(ast.Pattern, array_pattern.requireds.size);
            for (elements, 0..) |*element, i| element.* = translatePattern(ctx, array_pattern.requireds.nodes.?[i]);
            const posts = ctx.arena.alloc(ast.Pattern, array_pattern.posts.size);
            for (posts, 0..) |*element, i| element.* = translatePattern(ctx, array_pattern.posts.nodes.?[i]);
            return .{ .array = .{
                .constant = if (array_pattern.constant) |c| translateNode(ctx, c) else null,
                .requireds = elements,
                .has_rest = array_pattern.rest != null,
                .rest = if (array_pattern.rest) |rest| patternRestName(ctx, rest) else null,
                .posts = posts,
            } };
        },
        prism.PM_HASH_PATTERN_NODE => {
            const hash_pattern = @as(*prism.pm_hash_pattern_node_t, @ptrCast(@alignCast(node)));
            const entries = ctx.arena.alloc(ast.HashPatternEntry, hash_pattern.elements.size);
            for (entries, 0..) |*entry, i| {
                const item = hash_pattern.elements.nodes.?[i];
                if (item.type != prism.PM_ASSOC_NODE) return .unsupported;
                const assoc = @as(*prism.pm_assoc_node_t, @ptrCast(@alignCast(item)));
                entry.* = .{ .key = translateNode(ctx, assoc.key), .pattern = if (assoc.value) |v| translatePattern(ctx, v) else .unsupported };
            }
            var rest: ast.HashPatternRest = .none;
            if (hash_pattern.rest) |r| switch (r.type) {
                prism.PM_NO_KEYWORDS_PARAMETER_NODE => rest = .forbidden,
                prism.PM_ASSOC_SPLAT_NODE => {
                    const splat = @as(*prism.pm_assoc_splat_node_t, @ptrCast(@alignCast(r)));
                    rest = .any;
                    if (splat.value) |target| {
                        if (target.type != prism.PM_LOCAL_VARIABLE_TARGET_NODE) return .unsupported;
                        const name = prism.slice(ctx.source, target.location);
                        if (!std.mem.eql(u8, name, "_")) rest = .{ .binding = name };
                    }
                },
                else => return .unsupported,
            };
            return .{ .hash = .{
                .constant = if (hash_pattern.constant) |c| translateNode(ctx, c) else null,
                .entries = entries,
                .rest = rest,
            } };
        },
        prism.PM_FIND_PATTERN_NODE => {
            const find = @as(*prism.pm_find_pattern_node_t, @ptrCast(@alignCast(node)));
            const requireds = ctx.arena.alloc(ast.Pattern, find.requireds.size);
            for (requireds, 0..) |*element, i| element.* = translatePattern(ctx, find.requireds.nodes.?[i]);
            return .{ .find = .{
                .constant = if (find.constant) |c| translateNode(ctx, c) else null,
                .requireds = requireds,
                .left = patternRestName(ctx, &find.left.base),
                .right = patternRestName(ctx, &find.right.base),
            } };
        },
        prism.PM_ALTERNATION_PATTERN_NODE => {
            const alt = @as(*prism.pm_alternation_pattern_node_t, @ptrCast(@alignCast(node)));
            const left = ctx.arena.create(ast.Pattern);
            const right = ctx.arena.create(ast.Pattern);
            left.* = translatePattern(ctx, alt.left);
            right.* = translatePattern(ctx, alt.right);
            return .{ .alternative = .{ .left = left, .right = right } };
        },
        prism.PM_CAPTURE_PATTERN_NODE => {
            const capture = @as(*prism.pm_capture_pattern_node_t, @ptrCast(@alignCast(node)));
            const inner = ctx.arena.create(ast.Pattern);
            inner.* = translatePattern(ctx, capture.value);
            return .{ .capture = .{ .pattern = inner, .name = prism.slice(ctx.source, capture.target.location) } };
        },
        prism.PM_PINNED_VARIABLE_NODE => return .{ .value = translateNode(ctx, @as(*prism.pm_pinned_variable_node_t, @ptrCast(@alignCast(node))).variable) },
        prism.PM_PINNED_EXPRESSION_NODE => return .{ .value = translateNode(ctx, @as(*prism.pm_pinned_expression_node_t, @ptrCast(@alignCast(node))).expression) },
        prism.PM_INTEGER_NODE,
        prism.PM_FLOAT_NODE,
        prism.PM_STRING_NODE,
        prism.PM_SYMBOL_NODE,
        prism.PM_TRUE_NODE,
        prism.PM_FALSE_NODE,
        prism.PM_NIL_NODE,
        prism.PM_CONSTANT_READ_NODE,
        prism.PM_CONSTANT_PATH_NODE,
        prism.PM_RANGE_NODE,
        prism.PM_REGULAR_EXPRESSION_NODE,
        => return .{ .value = translateNode(ctx, node) },
        else => return .unsupported,
    }
}

fn patternRestName(ctx: *Translator, node: *prism.pm_node_t) ?[]const u8 {
    if (node.type != prism.PM_SPLAT_NODE) return null;
    const splat = @as(*prism.pm_splat_node_t, @ptrCast(@alignCast(node)));
    const target = splat.expression orelse return null;
    if (target.type != prism.PM_LOCAL_VARIABLE_TARGET_NODE) return null;
    const name = prism.slice(ctx.source, target.location);
    return if (std.mem.eql(u8, name, "_")) null else name;
}

fn translateWhenNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const when_node = @as(*prism.pm_when_node_t, @ptrCast(@alignCast(node)));

    const body = when_node.conditions;
    const conditions = ctx.arena.alloc(ast.Node, body.size);
    var i: usize = 0;
    while (i < body.size) : (i += 1) {
        // `when *list` keeps its splat (see `ast.CaseNode`).
        conditions[i] = translateArrayElement(ctx, body.nodes.?[i]);
    }

    return ast.makeNode(ctx.arena, ast.WhenNode{
        .loc = loc,
        .conditions = conditions,
        .body = translateOptionalStatements(ctx, when_node.statements, loc),
    });
}

fn translateAndNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const and_node = @as(*prism.pm_and_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.AndNode{
        .loc = loc,
        .left = translateNode(ctx, and_node.left),
        .right = translateNode(ctx, and_node.right),
    });
}

fn translateOrNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const or_node = @as(*prism.pm_or_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.OrNode{
        .loc = loc,
        .left = translateNode(ctx, or_node.left),
        .right = translateNode(ctx, or_node.right),
    });
}

fn aliasName(ctx: *Translator, node: *prism.pm_node_t) []const u8 {
    const sym = @as(*prism.pm_symbol_node_t, @ptrCast(@alignCast(node)));
    return prism.slice(ctx.source, sym.value_loc);
}

fn translateBeginNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const begin_node = @as(*prism.pm_begin_node_t, @ptrCast(@alignCast(node)));
    var rescues: std.ArrayList(ast.RescueNode) = .empty;
    defer rescues.deinit(ctx.allocator);
    var current = begin_node.rescue_clause;
    while (current) |clause| {
        const translated = translateRescueNode(ctx, &clause.base);
        rescues.append(ctx.allocator, translated.rescue.*) catch unreachable;
        current = clause.subsequent;
    }
    const else_branch: ?ast.Node = if (begin_node.else_clause) |clause|
        translateOptionalStatements(ctx, clause.statements, locationFromPrism(ctx.source, clause.base.location))
    else
        null;
    const ensure_branch: ?ast.EnsureNode = if (begin_node.ensure_clause) |clause|
        translateEnsureNode(ctx, &clause.base).ensure.*
    else
        null;
    return ast.makeNode(ctx.arena, ast.BeginNode{
        .loc = loc,
        .body = translateOptionalStatements(ctx, begin_node.statements, loc),
        .rescues = ctx.arena.allocator.dupe(ast.RescueNode, rescues.items) catch unreachable,
        .else_branch = else_branch,
        .ensure_branch = ensure_branch,
    });
}

fn translateRescueNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const rescue_node = @as(*prism.pm_rescue_node_t, @ptrCast(@alignCast(node)));
    const exceptions = ctx.arena.alloc(ast.Node, rescue_node.exceptions.size);
    for (exceptions, 0..) |*exception, i| exception.* = translateNode(ctx, rescue_node.exceptions.nodes.?[i]);
    const variable: ?ast.LocalVariableReadNode = if (rescue_node.reference) |reference| blk: {
        if (reference.type != prism.PM_LOCAL_VARIABLE_TARGET_NODE) {
            ctx.reportError(.UnsupportedNode, locationFromPrism(ctx.source, reference.location), "unsupported rescue binding", .{});
            break :blk null;
        }
        break :blk .{ .loc = locationFromPrism(ctx.source, reference.location), .name = prism.slice(ctx.source, reference.location) };
    } else null;
    return ast.makeNode(ctx.arena, ast.RescueNode{
        .loc = loc,
        .exceptions = exceptions,
        .variable = variable,
        .body = translateOptionalStatements(ctx, rescue_node.statements, loc),
    });
}

fn translateEnsureNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
    const ensure_node = @as(*prism.pm_ensure_node_t, @ptrCast(@alignCast(node)));
    return ast.makeNode(ctx.arena, ast.EnsureNode{
        .loc = loc,
        .body = translateOptionalStatements(ctx, ensure_node.statements, loc),
    });
}

fn translateAssignmentNode(ctx: *Translator, node: *prism.pm_node_t) ast.Node {
    const loc = locationFromPrism(ctx.source, node.location);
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
fn locationFromPrism(source: []const u8, ploc: prism.pm_location_t) ast.Location {
    const position = lineColumnAt(source, ploc.start);
    return .{
        .offset = ploc.start,
        .length = ploc.length,
        .line = position.line,
        .column = position.column,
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

    try std.testing.expect(std.meta.activeTag(fola_ast) == .program);
    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .integer_literal);
    try std.testing.expectEqual(@as(i64, 42), stmt.integer_literal.value);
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

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .integer_literal);
    try std.testing.expectEqual(@as(i64, 1000), stmt.integer_literal.value);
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

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .float_literal);
    try std.testing.expectApproxEqAbs(@as(f64, 3.14), stmt.float_literal.value, 1e-9);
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

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .float_literal);
    try std.testing.expectApproxEqAbs(@as(f64, 1000.5), stmt.float_literal.value, 1e-9);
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

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .string_literal);
    try std.testing.expectEqualStrings("hello", stmt.string_literal.value);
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

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .string_literal);
    try std.testing.expectEqualStrings("a\nb", stmt.string_literal.value);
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

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .string_literal);
    try std.testing.expectEqualStrings("hello", stmt.string_literal.value);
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

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .symbol_literal);
    try std.testing.expectEqualStrings("foo", stmt.symbol_literal.value);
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

    try std.testing.expect(std.meta.activeTag(fola_ast.program.statements[0]) == .true_literal);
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

    try std.testing.expect(std.meta.activeTag(fola_ast.program.statements[0]) == .false_literal);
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

    try std.testing.expect(std.meta.activeTag(fola_ast.program.statements[0]) == .nil_literal);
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

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .local_variable_write);
    try std.testing.expectEqualStrings("foo", stmt.local_variable_write.name);
    try std.testing.expect(std.meta.activeTag(stmt.local_variable_write.value) == .integer_literal);
    try std.testing.expectEqual(@as(i64, 1), stmt.local_variable_write.value.integer_literal.value);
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

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .binary);
    try std.testing.expectEqual(ast.BinOp.add, stmt.binary.op);
    try std.testing.expectEqual(@as(i64, 1), stmt.binary.left.integer_literal.value);
    try std.testing.expectEqual(@as(i64, 2), stmt.binary.right.integer_literal.value);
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

    try std.testing.expect(std.meta.activeTag(fola_ast) == .program);
    const stmts = fola_ast.program.statements;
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

    try std.testing.expect(std.meta.activeTag(fola_ast) == .program);
    const stmts = fola_ast.program.statements;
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

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .unary);
    try std.testing.expectEqual(ast.UnOp.not, stmt.unary.op);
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

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .call);
    try std.testing.expectEqualStrings("bar", stmt.call.method);
    const receiver = stmt.call.receiver orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.meta.activeTag(receiver) == .call);
    try std.testing.expectEqualStrings("foo", receiver.call.method);
    try std.testing.expectEqual(@as(usize, 1), stmt.call.args.len);
    try std.testing.expect(std.meta.activeTag(stmt.call.args[0]) == .call);
    try std.testing.expectEqualStrings("baz", stmt.call.args[0].call.method);
    try std.testing.expect(!translator.hasErrors());
}

test "translate attribute write resolves to the setter method" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "p.x = 10";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .call);
    try std.testing.expectEqualStrings("x=", stmt.call.method);
    const receiver = stmt.call.receiver orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("p", receiver.call.method);
    try std.testing.expectEqual(@as(usize, 1), stmt.call.args.len);
    try std.testing.expectEqual(@as(i64, 10), stmt.call.args[0].integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate self attribute write resolves to the setter method" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "self.x = 9";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .call);
    try std.testing.expectEqualStrings("x=", stmt.call.method);
    const receiver = stmt.call.receiver orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.meta.activeTag(receiver) == .self);
    try std.testing.expectEqual(@as(i64, 9), stmt.call.args[0].integer_literal.value);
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

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .call);
    try std.testing.expectEqualStrings("foo", stmt.call.method);
    try std.testing.expect(stmt.call.receiver == null);
    try std.testing.expectEqual(@as(usize, 2), stmt.call.args.len);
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

test "translate range literal" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "(1..5).to_a";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    _ = translate(&translator, root);

    try std.testing.expect(!translator.hasErrors());
}

test "translate program wraps statements in a ProgramNode" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "1\n2\n3";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .program);
    try std.testing.expectEqual(@as(usize, 3), fola_ast.program.statements.len);
    try std.testing.expectEqual(@as(i64, 1), fola_ast.program.statements[0].integer_literal.value);
    try std.testing.expectEqual(@as(i64, 2), fola_ast.program.statements[1].integer_literal.value);
    try std.testing.expectEqual(@as(i64, 3), fola_ast.program.statements[2].integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate if/elsif/elsif/else chain" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\if a
        \\  1
        \\elsif b
        \\  2
        \\elsif c
        \\  3
        \\else
        \\  4
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .if_node);
    const if_node = stmt.if_node;

    try std.testing.expectEqual(@as(i64, 1), if_node.then_branch.integer_literal.value);

    try std.testing.expectEqual(@as(usize, 2), if_node.elsif_branches.len);
    try std.testing.expectEqual(@as(i64, 2), if_node.elsif_branches[0].body.integer_literal.value);
    try std.testing.expectEqual(@as(i64, 3), if_node.elsif_branches[1].body.integer_literal.value);

    const else_branch = if_node.else_branch orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 4), else_branch.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate bare if with no else" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\if a
        \\  1
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .if_node);
    try std.testing.expectEqual(@as(usize, 0), stmt.if_node.elsif_branches.len);
    try std.testing.expect(stmt.if_node.else_branch == null);
    try std.testing.expect(!translator.hasErrors());
}

test "translate while loop" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\while a
        \\  1
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .while_node);
    try std.testing.expectEqual(@as(i64, 1), stmt.while_node.body.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate until loop desugars to negated while" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\until a
        \\  1
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .while_node);
    try std.testing.expect(std.meta.activeTag(stmt.while_node.condition) == .unary);
    try std.testing.expect(stmt.while_node.condition.unary.op == .not);
    try std.testing.expectEqual(@as(i64, 1), stmt.while_node.body.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate def with no params and empty body" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\def foo
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .def);
    try std.testing.expectEqualStrings("foo", stmt.def.name);
    try std.testing.expectEqual(@as(usize, 0), stmt.def.params.len);
    try std.testing.expect(!translator.hasErrors());
}

test "translate def with a mix of parameter kinds" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\def foo(a, b = 1, *c, d:, e: 2, **f, &g)
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .def);
    const params = stmt.def.params;
    try std.testing.expectEqual(@as(usize, 7), params.len);

    try std.testing.expectEqualStrings("a", params[0].name);
    try std.testing.expectEqual(ast.ParamKind.positional, params[0].kind);
    try std.testing.expect(params[0].default_value == null);

    try std.testing.expectEqualStrings("b", params[1].name);
    try std.testing.expectEqual(ast.ParamKind.positional, params[1].kind);
    const b_default = params[1].default_value orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 1), b_default.integer_literal.value);

    try std.testing.expectEqualStrings("c", params[2].name);
    try std.testing.expectEqual(ast.ParamKind.rest, params[2].kind);

    try std.testing.expectEqualStrings("d", params[3].name);
    try std.testing.expectEqual(ast.ParamKind.keyword, params[3].kind);
    try std.testing.expect(params[3].default_value == null);

    try std.testing.expectEqualStrings("e", params[4].name);
    try std.testing.expectEqual(ast.ParamKind.keyword, params[4].kind);
    const e_default = params[4].default_value orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 2), e_default.integer_literal.value);

    try std.testing.expectEqualStrings("f", params[5].name);
    try std.testing.expectEqual(ast.ParamKind.keyword_rest, params[5].kind);

    try std.testing.expectEqualStrings("g", params[6].name);
    try std.testing.expectEqual(ast.ParamKind.block, params[6].kind);

    try std.testing.expect(!translator.hasErrors());
}

test "translate block parameters on a method call" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "foo { |x, y| x }";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .call);
    const block = stmt.call.block orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.meta.activeTag(block) == .block);
    try std.testing.expectEqual(@as(usize, 2), block.block.params.len);
    try std.testing.expectEqualStrings("x", block.block.params[0].name);
    try std.testing.expectEqualStrings("y", block.block.params[1].name);
    try std.testing.expectEqual(ast.ParamKind.positional, block.block.params[0].kind);
    try std.testing.expect(!translator.hasErrors());
}

test "translate acceptance criteria: def greet(name) + call" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\def greet(name)
        \\  "hello, " + name
        \\end
        \\greet("world")
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);

    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .program);
    try std.testing.expectEqual(@as(usize, 2), fola_ast.program.statements.len);

    const def_stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(def_stmt) == .def);
    try std.testing.expectEqualStrings("greet", def_stmt.def.name);
    try std.testing.expectEqual(@as(usize, 1), def_stmt.def.params.len);
    try std.testing.expectEqualStrings("name", def_stmt.def.params[0].name);
    try std.testing.expectEqual(ast.ParamKind.positional, def_stmt.def.params[0].kind);

    const body = def_stmt.def.body;
    try std.testing.expect(std.meta.activeTag(body) == .binary);
    try std.testing.expectEqual(ast.BinOp.add, body.binary.op);
    try std.testing.expectEqualStrings("hello, ", body.binary.left.string_literal.value);
    try std.testing.expect(std.meta.activeTag(body.binary.right) == .local_variable_read);
    try std.testing.expectEqualStrings("name", body.binary.right.local_variable_read.name);

    const call_stmt = fola_ast.program.statements[1];
    try std.testing.expect(std.meta.activeTag(call_stmt) == .call);
    try std.testing.expectEqualStrings("greet", call_stmt.call.method);
    try std.testing.expect(call_stmt.call.receiver == null);
    try std.testing.expectEqual(@as(usize, 1), call_stmt.call.args.len);
    try std.testing.expectEqualStrings("world", call_stmt.call.args[0].string_literal.value);

    try std.testing.expect(!translator.hasErrors());
}

//------------------------------------------------------------------------------
// Literals: arrays, hashes, integer overflow
//------------------------------------------------------------------------------

test "translate array literal" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "[1, 2, 3]";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .array_literal);
    try std.testing.expectEqual(@as(usize, 3), stmt.array_literal.elements.len);
    try std.testing.expectEqual(@as(i64, 1), stmt.array_literal.elements[0].integer_literal.value);
    try std.testing.expectEqual(@as(i64, 2), stmt.array_literal.elements[1].integer_literal.value);
    try std.testing.expectEqual(@as(i64, 3), stmt.array_literal.elements[2].integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate empty array literal" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "[]";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .array_literal);
    try std.testing.expectEqual(@as(usize, 0), stmt.array_literal.elements.len);
    try std.testing.expect(!translator.hasErrors());
}

test "translate hash literal" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "{a: 1, \"b\" => 2}";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .hash_literal);
    try std.testing.expectEqual(@as(usize, 2), stmt.hash_literal.elements.len);

    const pair0 = stmt.hash_literal.elements[0];
    try std.testing.expect(std.meta.activeTag(pair0.key) == .symbol_literal);
    try std.testing.expectEqualStrings("a", pair0.key.symbol_literal.value);
    try std.testing.expectEqual(@as(i64, 1), pair0.value.integer_literal.value);

    const pair1 = stmt.hash_literal.elements[1];
    try std.testing.expect(std.meta.activeTag(pair1.key) == .string_literal);
    try std.testing.expectEqualStrings("b", pair1.key.string_literal.value);
    try std.testing.expectEqual(@as(i64, 2), pair1.value.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate empty hash literal" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "{}";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .hash_literal);
    try std.testing.expectEqual(@as(usize, 0), stmt.hash_literal.elements.len);
    try std.testing.expect(!translator.hasErrors());
}

test "translate integer literal overflow reports InvalidStructure" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    // Wider than i64 (max ~9.2e18); Prism represents this with a
    // multi-word `pm_integer_t`, which the translator does not attempt to
    // reduce, so it reports InvalidStructure and falls back to 0.
    const source = "99999999999999999999999999999999";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .integer_literal);
    try std.testing.expectEqual(@as(i64, 0), stmt.integer_literal.value);

    try std.testing.expect(translator.hasErrors());
    try std.testing.expectEqual(TranslationError.InvalidStructure, translator.errors.items[0].kind);
}

//------------------------------------------------------------------------------
// Variables: ivar, cvar, gvar, constant, self
//------------------------------------------------------------------------------

test "translate instance variable write" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "@x = 1";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .instance_variable_write);
    try std.testing.expectEqualStrings("@x", stmt.instance_variable_write.name);
    try std.testing.expectEqual(@as(i64, 1), stmt.instance_variable_write.value.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate instance variable read" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "@x = 1; @x";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[1];
    try std.testing.expect(std.meta.activeTag(stmt) == .instance_variable_read);
    try std.testing.expectEqualStrings("@x", stmt.instance_variable_read.name);
    try std.testing.expect(!translator.hasErrors());
}

test "translate class variable read" {
    // Isolate the read by reaching directly into the parsed tree, matching
    // the local-variable-read test's approach.
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "@@x = 1; @@x";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);
    const program = @as(*prism.pm_program_node_t, @ptrCast(@alignCast(root)));
    const statements = program.statements orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), statements.body.size);

    const read_node = statements.body.nodes.?[1];
    try std.testing.expectEqual(prism.PM_CLASS_VARIABLE_READ_NODE, read_node.type);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_node = translateNode(&translator, read_node);

    try std.testing.expect(std.meta.activeTag(fola_node) == .class_variable_read);
    try std.testing.expectEqualStrings("@@x", fola_node.class_variable_read.name);
    try std.testing.expect(!translator.hasErrors());
}

test "translate global variable write" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "$SAFE = 1";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);
    const program = @as(*prism.pm_program_node_t, @ptrCast(@alignCast(root)));
    const statements = program.statements orelse return error.TestUnexpectedResult;
    const write_node = statements.body.nodes.?[0];
    try std.testing.expectEqual(prism.PM_GLOBAL_VARIABLE_WRITE_NODE, write_node.type);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_node = translateNode(&translator, write_node);

    try std.testing.expect(std.meta.activeTag(fola_node) == .global_variable_write);
    try std.testing.expectEqualStrings("$SAFE", fola_node.global_variable_write.name);
    try std.testing.expectEqual(@as(i64, 1), fola_node.global_variable_write.value.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate global variable read" {
    // Isolate the read from the assignment before it, as above.
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "$x = 1; $x";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);
    const program = @as(*prism.pm_program_node_t, @ptrCast(@alignCast(root)));
    const statements = program.statements orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), statements.body.size);

    const read_node = statements.body.nodes.?[1];
    try std.testing.expectEqual(prism.PM_GLOBAL_VARIABLE_READ_NODE, read_node.type);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_node = translateNode(&translator, read_node);

    try std.testing.expect(std.meta.activeTag(fola_node) == .global_variable_read);
    try std.testing.expectEqualStrings("$x", fola_node.global_variable_read.name);
    try std.testing.expect(!translator.hasErrors());
}

test "translate global variable compound assignment" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "$count += 2";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);
    const program = @as(*prism.pm_program_node_t, @ptrCast(@alignCast(root)));
    const statements = program.statements orelse return error.TestUnexpectedResult;
    const write_node = statements.body.nodes.?[0];
    try std.testing.expectEqual(prism.PM_GLOBAL_VARIABLE_OPERATOR_WRITE_NODE, write_node.type);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_node = translateNode(&translator, write_node);

    // `$count += 2` becomes `$count = $count + 2`.
    try std.testing.expect(std.meta.activeTag(fola_node) == .global_variable_write);
    try std.testing.expectEqualStrings("$count", fola_node.global_variable_write.name);
    const sum = fola_node.global_variable_write.value.binary;
    try std.testing.expectEqual(ast.BinOp.add, sum.op);
    try std.testing.expectEqualStrings("$count", sum.left.global_variable_read.name);
    try std.testing.expectEqual(@as(i64, 2), sum.right.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate constant and class variable writes, and a constant path" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "MAX = 10; @@n = 1; @@n += 2; M::X; ::Y";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const stmts = translate(&translator, root).program.statements;
    try std.testing.expect(!translator.hasErrors());

    try std.testing.expectEqualStrings("MAX", stmts[0].constant_write.name);
    try std.testing.expectEqual(@as(i64, 10), stmts[0].constant_write.value.integer_literal.value);
    try std.testing.expectEqualStrings("@@n", stmts[1].class_variable_write.name);
    // `@@n += 2` becomes `@@n = @@n + 2`.
    const sum = stmts[2].class_variable_write.value.binary;
    try std.testing.expectEqual(ast.BinOp.add, sum.op);
    try std.testing.expectEqualStrings("@@n", sum.left.class_variable_read.name);
    // `M::X` reads `X` from `M`; `::Y` reads `Y` from `Object`.
    try std.testing.expect(stmts[3].call.constant_path);
    try std.testing.expectEqualStrings("X", stmts[3].call.method);
    try std.testing.expectEqualStrings("M", stmts[3].call.receiver.?.constant_read.name);
    try std.testing.expect(stmts[4].call.constant_path);
    try std.testing.expectEqualStrings("Object", stmts[4].call.receiver.?.constant_read.name);
}

test "translate constant read" {
    // Isolate the read as above.
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "Foo = 1; Foo";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);
    const program = @as(*prism.pm_program_node_t, @ptrCast(@alignCast(root)));
    const statements = program.statements orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), statements.body.size);

    const read_node = statements.body.nodes.?[1];
    try std.testing.expectEqual(prism.PM_CONSTANT_READ_NODE, read_node.type);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_node = translateNode(&translator, read_node);

    try std.testing.expect(std.meta.activeTag(fola_node) == .constant_read);
    try std.testing.expectEqualStrings("Foo", fola_node.constant_read.name);
    try std.testing.expect(!translator.hasErrors());
}

test "translate self" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "self";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast.program.statements[0]) == .self);
    try std.testing.expect(!translator.hasErrors());
}

//------------------------------------------------------------------------------
// Methods & calls: class, module, yield, return
//------------------------------------------------------------------------------

test "translate class definition" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\class Foo
        \\  1
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .class_def);
    try std.testing.expectEqualStrings("Foo", stmt.class_def.name);
    // Superclass is only populated when the class explicitly extends one.
    try std.testing.expect(stmt.class_def.superclass == null);
    try std.testing.expectEqual(@as(i64, 1), stmt.class_def.body.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate class definition with superclass" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\class Foo < Bar
        \\  1
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .class_def);
    try std.testing.expectEqualStrings("Foo", stmt.class_def.name);
    const superclass = stmt.class_def.superclass orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.meta.activeTag(superclass) == .constant_read);
    try std.testing.expectEqualStrings("Bar", superclass.constant_read.name);
    try std.testing.expect(!translator.hasErrors());
}

test "translate empty class definition" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\class Foo
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .class_def);
    try std.testing.expect(std.meta.activeTag(stmt.class_def.body) == .nil_literal);
    try std.testing.expect(!translator.hasErrors());
}

test "translate module definition" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\module Foo
        \\  1
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .module_def);
    try std.testing.expectEqualStrings("Foo", stmt.module_def.name);
    try std.testing.expectEqual(@as(i64, 1), stmt.module_def.body.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate yield with arguments" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\def foo
        \\  yield 1, 2
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const body = fola_ast.program.statements[0].def.body;
    try std.testing.expect(std.meta.activeTag(body) == .yield_node);
    try std.testing.expectEqual(@as(usize, 2), body.yield_node.args.len);
    try std.testing.expectEqual(@as(i64, 1), body.yield_node.args[0].integer_literal.value);
    try std.testing.expectEqual(@as(i64, 2), body.yield_node.args[1].integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate yield with no arguments" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\def foo
        \\  yield
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const body = fola_ast.program.statements[0].def.body;
    try std.testing.expect(std.meta.activeTag(body) == .yield_node);
    try std.testing.expectEqual(@as(usize, 0), body.yield_node.args.len);
    try std.testing.expect(!translator.hasErrors());
}

test "translate return with value" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "return 1";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .return_node);
    const value = stmt.return_node.value orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 1), value.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate return with no value" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "return";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .return_node);
    try std.testing.expect(stmt.return_node.value == null);
    try std.testing.expect(!translator.hasErrors());
}

//------------------------------------------------------------------------------
// Control flow: unless, for, case/when, and/or
//------------------------------------------------------------------------------

test "translate unless with else" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\unless a
        \\  1
        \\else
        \\  2
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .unless_node);
    try std.testing.expectEqual(@as(i64, 1), stmt.unless_node.then_branch.integer_literal.value);
    const else_branch = stmt.unless_node.else_branch orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 2), else_branch.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate bare unless with no else" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\unless a
        \\  1
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .unless_node);
    try std.testing.expectEqual(@as(i64, 1), stmt.unless_node.then_branch.integer_literal.value);
    try std.testing.expect(stmt.unless_node.else_branch == null);
    try std.testing.expect(!translator.hasErrors());
}

test "translate for loop" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\for x in [1, 2]
        \\  x
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .for_node);
    try std.testing.expectEqual(@as(usize, 1), stmt.for_node.vars.len);
    try std.testing.expectEqualStrings("x", stmt.for_node.vars[0].name);
    try std.testing.expect(std.meta.activeTag(stmt.for_node.iterable) == .array_literal);
    try std.testing.expectEqual(@as(usize, 2), stmt.for_node.iterable.array_literal.elements.len);
    try std.testing.expect(!translator.hasErrors());
}

test "translate case/when with multiple whens and else" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\case x
        \\when 1
        \\  :a
        \\when 2
        \\  :b
        \\else
        \\  :c
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .case_node);
    const case_node = stmt.case_node;

    const expr = case_node.expression orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.meta.activeTag(expr) == .call);
    try std.testing.expectEqualStrings("x", expr.call.method);

    try std.testing.expectEqual(@as(usize, 2), case_node.whens.len);
    try std.testing.expectEqual(@as(usize, 1), case_node.whens[0].conditions.len);
    try std.testing.expectEqual(@as(i64, 1), case_node.whens[0].conditions[0].integer_literal.value);
    try std.testing.expectEqualStrings("a", case_node.whens[0].body.symbol_literal.value);
    try std.testing.expectEqual(@as(i64, 2), case_node.whens[1].conditions[0].integer_literal.value);
    try std.testing.expectEqualStrings("b", case_node.whens[1].body.symbol_literal.value);

    const else_branch = case_node.else_branch orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("c", else_branch.symbol_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate case with no expression" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\case
        \\when true
        \\  1
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .case_node);
    try std.testing.expect(stmt.case_node.expression == null);
    try std.testing.expectEqual(@as(usize, 1), stmt.case_node.whens.len);
    try std.testing.expect(!translator.hasErrors());
}

test "translate when node directly" {
    // WhenNode is only reachable as an element of CaseNode.conditions, not
    // as a top-level statement, so isolate it directly to get a direct
    // `.when_node` tag assertion alongside the case/when integration above.
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\case x
        \\when 1, 2
        \\  :a
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);
    const program = @as(*prism.pm_program_node_t, @ptrCast(@alignCast(root)));
    const statements = program.statements orelse return error.TestUnexpectedResult;
    const case_node = @as(*prism.pm_case_node_t, @ptrCast(@alignCast(statements.body.nodes.?[0])));
    try std.testing.expectEqual(@as(usize, 1), case_node.conditions.size);
    const when_ptr = case_node.conditions.nodes.?[0];
    try std.testing.expectEqual(prism.PM_WHEN_NODE, when_ptr.type);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_node = translateNode(&translator, when_ptr);

    try std.testing.expect(std.meta.activeTag(fola_node) == .when_node);
    try std.testing.expectEqual(@as(usize, 2), fola_node.when_node.conditions.len);
    try std.testing.expectEqual(@as(i64, 1), fola_node.when_node.conditions[0].integer_literal.value);
    try std.testing.expectEqual(@as(i64, 2), fola_node.when_node.conditions[1].integer_literal.value);
    try std.testing.expectEqualStrings("a", fola_node.when_node.body.symbol_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate and expression" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "a = true; b = true; a && b";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmts = fola_ast.program.statements;
    const expr = stmts[stmts.len - 1];
    try std.testing.expect(std.meta.activeTag(expr) == .and_node);
    try std.testing.expectEqualStrings("a", expr.and_node.left.local_variable_read.name);
    try std.testing.expectEqualStrings("b", expr.and_node.right.local_variable_read.name);
    try std.testing.expect(!translator.hasErrors());
}

test "translate or expression" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "a = true; b = true; a || b";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmts = fola_ast.program.statements;
    const expr = stmts[stmts.len - 1];
    try std.testing.expect(std.meta.activeTag(expr) == .or_node);
    try std.testing.expectEqualStrings("a", expr.or_node.left.local_variable_read.name);
    try std.testing.expectEqualStrings("b", expr.or_node.right.local_variable_read.name);
    try std.testing.expect(!translator.hasErrors());
}

//------------------------------------------------------------------------------
// Begin / Rescue / Ensure
//------------------------------------------------------------------------------

test "translate begin/end block" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\begin
        \\  1
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .begin);
    try std.testing.expectEqual(@as(i64, 1), stmt.begin.body.integer_literal.value);
    // Simplified: rescue/else/ensure clauses are not yet threaded through
    // from Prism's BeginNode into the Fola BeginNode.
    try std.testing.expectEqual(@as(usize, 0), stmt.begin.rescues.len);
    try std.testing.expect(stmt.begin.else_branch == null);
    try std.testing.expect(stmt.begin.ensure_branch == null);
    try std.testing.expect(!translator.hasErrors());
}

test "translate rescue node directly" {
    // RescueNode is only reachable as BeginNode.rescue_clause, not as a
    // top-level statement, so isolate it directly.
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\begin
        \\  1
        \\rescue => e
        \\  2
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);
    const program = @as(*prism.pm_program_node_t, @ptrCast(@alignCast(root)));
    const statements = program.statements orelse return error.TestUnexpectedResult;
    const begin_node = @as(*prism.pm_begin_node_t, @ptrCast(@alignCast(statements.body.nodes.?[0])));
    const rescue_node = begin_node.rescue_clause orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(prism.PM_RESCUE_NODE, rescue_node.base.type);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_node = translateNode(&translator, &rescue_node.base);

    try std.testing.expect(std.meta.activeTag(fola_node) == .rescue);
    try std.testing.expectEqual(@as(i64, 2), fola_node.rescue.body.integer_literal.value);
    try std.testing.expectEqual(@as(usize, 0), fola_node.rescue.exceptions.len);
    try std.testing.expectEqualStrings("e", fola_node.rescue.variable.?.name);
    try std.testing.expect(!translator.hasErrors());
}

test "translate ensure node directly" {
    // EnsureNode is only reachable as BeginNode.ensure_clause, not as a
    // top-level statement, so isolate it directly.
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\begin
        \\  1
        \\ensure
        \\  2
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);
    const program = @as(*prism.pm_program_node_t, @ptrCast(@alignCast(root)));
    const statements = program.statements orelse return error.TestUnexpectedResult;
    const begin_node = @as(*prism.pm_begin_node_t, @ptrCast(@alignCast(statements.body.nodes.?[0])));
    const ensure_node = begin_node.ensure_clause orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(prism.PM_ENSURE_NODE, ensure_node.base.type);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_node = translateNode(&translator, &ensure_node.base);

    try std.testing.expect(std.meta.activeTag(fola_node) == .ensure);
    try std.testing.expectEqual(@as(i64, 2), fola_node.ensure.body.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

//------------------------------------------------------------------------------
// Diagnostics: unsupported features
//------------------------------------------------------------------------------

test "multiple unsupported nodes accumulate diagnostics" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "alias foo bar\nundef foo";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expectEqual(@as(usize, 2), translator.errors.items.len);
    try std.testing.expectEqual(TranslationError.UnsupportedNode, translator.errors.items[0].kind);
    try std.testing.expectEqual(@as(u32, 1), translator.errors.items[0].line);
    try std.testing.expectEqual(TranslationError.UnsupportedNode, translator.errors.items[1].kind);
    try std.testing.expectEqual(@as(u32, 2), translator.errors.items[1].line);

    // Both unsupported statements still produce NoOp placeholders rather
    // than aborting the rest of the translation.
    try std.testing.expectEqual(@as(usize, 2), fola_ast.program.statements.len);
    try std.testing.expect(std.meta.activeTag(fola_ast.program.statements[0]) == .no_op);
    try std.testing.expect(std.meta.activeTag(fola_ast.program.statements[1]) == .no_op);
}

test "unsupported node nested inside if body still translates the rest of the tree" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\if true
        \\  alias foo bar
        \\end
        \\1
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(translator.hasErrors());
    try std.testing.expectEqual(TranslationError.UnsupportedNode, translator.errors.items[0].kind);

    try std.testing.expectEqual(@as(usize, 2), fola_ast.program.statements.len);
    const if_stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(if_stmt) == .if_node);
    try std.testing.expect(std.meta.activeTag(if_stmt.if_node.then_branch) == .no_op);

    // The sibling statement after the `if` is unaffected.
    try std.testing.expectEqual(@as(i64, 1), fola_ast.program.statements[1].integer_literal.value);
}

//------------------------------------------------------------------------------
// Integration: full programs
//------------------------------------------------------------------------------

test "translate integration: class with methods, conditionals, and a call" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\class Calculator
        \\  def add(a, b)
        \\    a + b
        \\  end
        \\
        \\  def classify(n)
        \\    if n > 0
        \\      :positive
        \\    elsif n < 0
        \\      :negative
        \\    else
        \\      :zero
        \\    end
        \\  end
        \\end
        \\Calculator.new
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .program);
    try std.testing.expectEqual(@as(usize, 2), fola_ast.program.statements.len);

    const class_stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(class_stmt) == .class_def);
    try std.testing.expectEqualStrings("Calculator", class_stmt.class_def.name);

    const body = class_stmt.class_def.body;
    try std.testing.expect(std.meta.activeTag(body) == .statements);
    try std.testing.expectEqual(@as(usize, 2), body.statements.statements.len);

    const add_def = body.statements.statements[0];
    try std.testing.expect(std.meta.activeTag(add_def) == .def);
    try std.testing.expectEqualStrings("add", add_def.def.name);
    try std.testing.expectEqual(@as(usize, 2), add_def.def.params.len);
    try std.testing.expect(std.meta.activeTag(add_def.def.body) == .binary);
    try std.testing.expectEqual(ast.BinOp.add, add_def.def.body.binary.op);

    const classify_def = body.statements.statements[1];
    try std.testing.expect(std.meta.activeTag(classify_def) == .def);
    try std.testing.expectEqualStrings("classify", classify_def.def.name);

    const if_node = classify_def.def.body;
    try std.testing.expect(std.meta.activeTag(if_node) == .if_node);
    try std.testing.expect(std.meta.activeTag(if_node.if_node.condition) == .binary);
    try std.testing.expectEqualStrings("positive", if_node.if_node.then_branch.symbol_literal.value);
    try std.testing.expectEqual(@as(usize, 1), if_node.if_node.elsif_branches.len);
    try std.testing.expectEqualStrings("negative", if_node.if_node.elsif_branches[0].body.symbol_literal.value);
    const else_branch = if_node.if_node.else_branch orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("zero", else_branch.symbol_literal.value);

    const call_stmt = fola_ast.program.statements[1];
    try std.testing.expect(std.meta.activeTag(call_stmt) == .call);
    try std.testing.expectEqualStrings("new", call_stmt.call.method);
    const receiver = call_stmt.call.receiver orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Calculator", receiver.constant_read.name);

    try std.testing.expect(!translator.hasErrors());
}

test "translate integration: block over an array literal building a hash" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\[1, 2, 3].each do |n|
        \\  {value: n}
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const stmt = fola_ast.program.statements[0];
    try std.testing.expect(std.meta.activeTag(stmt) == .call);
    try std.testing.expectEqualStrings("each", stmt.call.method);

    const receiver = stmt.call.receiver orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.meta.activeTag(receiver) == .array_literal);
    try std.testing.expectEqual(@as(usize, 3), receiver.array_literal.elements.len);

    const block = stmt.call.block orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.meta.activeTag(block) == .block);
    try std.testing.expectEqual(@as(usize, 1), block.block.params.len);
    try std.testing.expectEqualStrings("n", block.block.params[0].name);

    const hash = block.block.body;
    try std.testing.expect(std.meta.activeTag(hash) == .hash_literal);
    try std.testing.expectEqual(@as(usize, 1), hash.hash_literal.elements.len);
    try std.testing.expectEqualStrings("value", hash.hash_literal.elements[0].key.symbol_literal.value);
    try std.testing.expectEqualStrings("n", hash.hash_literal.elements[0].value.local_variable_read.name);

    try std.testing.expect(!translator.hasErrors());
}

//------------------------------------------------------------------------------
// Edge cases
//------------------------------------------------------------------------------

test "translate empty program" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .program);
    try std.testing.expectEqual(@as(usize, 0), fola_ast.program.statements.len);
    try std.testing.expect(!translator.hasErrors());
}

test "translate program with only a comment" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source = "  # just a comment\n";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    try std.testing.expect(std.meta.activeTag(fola_ast) == .program);
    try std.testing.expectEqual(@as(usize, 0), fola_ast.program.statements.len);
    try std.testing.expect(!translator.hasErrors());
}

test "translate deeply nested if statements" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\if true
        \\  if true
        \\    if true
        \\      if true
        \\        42
        \\      end
        \\    end
        \\  end
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    var current = fola_ast.program.statements[0];
    var depth: usize = 0;
    while (std.meta.activeTag(current) == .if_node) : (depth += 1) {
        current = current.if_node.then_branch;
    }
    try std.testing.expectEqual(@as(usize, 4), depth);
    try std.testing.expect(std.meta.activeTag(current) == .integer_literal);
    try std.testing.expectEqual(@as(i64, 42), current.integer_literal.value);
    try std.testing.expect(!translator.hasErrors());
}

test "translate deeply nested arithmetic expression" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    // Left-associative subtraction produces the nested expression here.
    const source = "1 - 2 - 3 - 4 - 5";
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    // `1 - 2 - 3 - 4 - 5` parses as `(((1 - 2) - 3) - 4) - 5`.
    var current = fola_ast.program.statements[0];
    var depth: usize = 0;
    while (std.meta.activeTag(current) == .binary) : (depth += 1) {
        try std.testing.expectEqual(ast.BinOp.sub, current.binary.op);
        current = current.binary.left;
    }
    try std.testing.expectEqual(@as(usize, 4), depth);
    try std.testing.expect(std.meta.activeTag(current) == .integer_literal);
    try std.testing.expectEqual(@as(i64, 1), current.integer_literal.value);

    try std.testing.expect(!translator.hasErrors());
}

test "translate single-statement def body collapses instead of wrapping in StatementsNode" {
    const gpa = std.testing.allocator;
    var fola_ast_obj = ast.Ast.init(gpa);
    defer fola_ast_obj.deinit();

    const source =
        \\def foo
        \\  1
        \\end
    ;
    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var translator = Translator.init(gpa, &fola_ast_obj, source);
    defer translator.deinit();
    const fola_ast = translate(&translator, root);

    const body = fola_ast.program.statements[0].def.body;
    // A single-statement body collapses to the bare node rather than being
    // wrapped in a StatementsNode.
    try std.testing.expect(std.meta.activeTag(body) == .integer_literal);
    try std.testing.expect(!translator.hasErrors());
}
