//! Tree-walking evaluator for the Fola AST.
//!
//! `eval()` recursively walks a Fola `ast.Node` tree, producing a runtime
//! `Value`. It covers literals, binary operations, local variable reads and
//! writes, and a minimal `puts`/`print` builtin — enough to evaluate:
//! ```ruby
//! x = 3
//! y = 4
//! puts x + y
//! ```
//! Control flow, method/class definitions, and other statement forms are not
//! yet supported and surface as `error.UnsupportedNode`.

const std = @import("std");
const ast = @import("ast");
const value = @import("value.zig");
const env_mod = @import("env.zig");

const Value = value.Value;
const Environment = env_mod.Environment;

pub const EvalError = error{
    TypeMismatch,
    DivisionByZero,
    UndefinedVariable,
    UnknownMethod,
    UnsupportedNode,
    OutOfMemory,
    WriteFailed,
};

/// Evaluate `node` against `env`, using `allocator` for any heap allocation
/// (e.g. string concatenation) and `writer` for builtin output (`puts`).
pub fn eval(node: ast.Node, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    return switch (node) {
        .program => |n| evalStatements(n.statements, env, allocator, writer),
        .statements => |n| evalStatements(n.statements, env, allocator, writer),

        .integer_literal => |n| .{ .integer = n.value },
        .float_literal => |n| .{ .float = n.value },
        .string_literal => |n| .{ .string = n.value },
        .symbol_literal => |n| .{ .symbol = n.value },
        .true_literal => .{ .boolean = true },
        .false_literal => .{ .boolean = false },
        .nil_literal => .{ .nil = {} },

        .local_variable_read => |n| env.get(n.name) orelse error.UndefinedVariable,
        .local_variable_write => |n| blk: {
            const val = try eval(n.value, env, allocator, writer);
            env.set(n.name, val) catch return error.OutOfMemory;
            break :blk val;
        },
        .assignment => |n| blk: {
            const val = try eval(n.value, env, allocator, writer);
            const name = switch (n.target) {
                .local_variable_write => |t| t.name,
                .local_variable_read => |t| t.name,
                else => return error.UnsupportedNode,
            };
            env.set(name, val) catch return error.OutOfMemory;
            break :blk val;
        },

        .binary => |n| evalBinary(n, env, allocator, writer),
        .call => |n| evalCall(n, env, allocator, writer),

        else => error.UnsupportedNode,
    };
}

fn evalStatements(statements: []ast.Node, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    var result: Value = .{ .nil = {} };
    for (statements) |stmt| {
        result = try eval(stmt, env, allocator, writer);
    }
    return result;
}

fn evalBinary(n: *ast.BinaryNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const left = try eval(n.left, env, allocator, writer);
    const right = try eval(n.right, env, allocator, writer);

    return switch (n.op) {
        .add => left.add(right, allocator) catch |err| mapOpError(err),
        .sub => left.sub(right) catch |err| mapOpError(err),
        .mul => left.mul(right) catch |err| mapOpError(err),
        .div => left.div(right) catch |err| mapOpError(err),
        .mod => left.mod(right) catch |err| mapOpError(err),
        .pow => left.pow(right) catch |err| mapOpError(err),
        .bitwise_and => left.bitwiseAnd(right) catch |err| mapOpError(err),
        .bitwise_or => left.bitwiseOr(right) catch |err| mapOpError(err),
        .bitwise_xor => left.bitwiseXor(right) catch |err| mapOpError(err),
        .lshift => left.lshift(right) catch |err| mapOpError(err),
        .rshift => left.rshift(right) catch |err| mapOpError(err),
        .eq => .{ .boolean = left.equals(right) },
        .neq => .{ .boolean = !left.equals(right) },
        .lt => .{ .boolean = (left.compare(right) catch return error.TypeMismatch) == .lt },
        .gt => .{ .boolean = (left.compare(right) catch return error.TypeMismatch) == .gt },
        .leq => .{ .boolean = (left.compare(right) catch return error.TypeMismatch) != .gt },
        .geq => .{ .boolean = (left.compare(right) catch return error.TypeMismatch) != .lt },
        .and_ => .{ .boolean = left.isTruthy() and right.isTruthy() },
        .or_ => .{ .boolean = left.isTruthy() or right.isTruthy() },
    };
}

fn mapOpError(err: Value.OpError) EvalError {
    return switch (err) {
        error.TypeMismatch => error.TypeMismatch,
        error.DivisionByZero => error.DivisionByZero,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn evalCall(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.receiver != null) return error.UnsupportedNode;

    if (std.mem.eql(u8, n.method, "puts") or std.mem.eql(u8, n.method, "print")) {
        const newline = std.mem.eql(u8, n.method, "puts");
        if (n.args.len == 0) {
            if (newline) writer.writeAll("\n") catch return error.WriteFailed;
            return .{ .nil = {} };
        }
        for (n.args) |arg_node| {
            const arg_val = try eval(arg_node, env, allocator, writer);
            writeValue(writer, arg_val) catch return error.WriteFailed;
            if (newline) writer.writeAll("\n") catch return error.WriteFailed;
        }
        return .{ .nil = {} };
    }

    return error.UnknownMethod;
}

fn writeValue(writer: *std.Io.Writer, val: Value) !void {
    switch (val) {
        .integer => |v| try writer.print("{d}", .{v}),
        .float => |v| try writer.print("{d}", .{v}),
        .string => |v| try writer.writeAll(v),
        .symbol => |v| try writer.writeAll(v),
        .boolean => |v| try writer.writeAll(if (v) "true" else "false"),
        .nil => try writer.writeAll(""),
        else => try writer.print("#<{s}>", .{val.typeName()}),
    }
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------
//
// AST nodes are arena-allocated (see ast.zig) so tests back their AstArena
// with a std.heap.ArenaAllocator and free the whole tree in one `deinit()`,
// matching the convention used in ast.zig's own tests.

test "eval: integer literal" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());

    var env = Environment.init(std.testing.allocator, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const node = ast.makeInteger(arena, 42);
    const result = try eval(node, &env, std.testing.allocator, &w);
    try std.testing.expectEqual(@as(i64, 42), result.integer);
}

test "eval: all literal kinds" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try std.testing.expectEqual(@as(f64, 3.5), (try eval(ast.makeFloat(arena, 3.5), &env, alloc, &w)).float);
    try std.testing.expectEqualStrings("hi", (try eval(ast.makeString(arena, "hi"), &env, alloc, &w)).string);
    try std.testing.expect((try eval(ast.makeTrue(arena), &env, alloc, &w)).boolean);
    try std.testing.expect(!(try eval(ast.makeFalse(arena), &env, alloc, &w)).boolean);
    try std.testing.expect((try eval(ast.makeNil(arena), &env, alloc, &w)) == .nil);
}

test "eval: binary arithmetic ops" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const add_node = ast.makeBinary(arena, .add, ast.makeInteger(arena, 3), ast.makeInteger(arena, 4));
    try std.testing.expectEqual(@as(i64, 7), (try eval(add_node, &env, alloc, &w)).integer);

    const sub_node = ast.makeBinary(arena, .sub, ast.makeInteger(arena, 10), ast.makeInteger(arena, 4));
    try std.testing.expectEqual(@as(i64, 6), (try eval(sub_node, &env, alloc, &w)).integer);

    const mul_node = ast.makeBinary(arena, .mul, ast.makeInteger(arena, 3), ast.makeInteger(arena, 4));
    try std.testing.expectEqual(@as(i64, 12), (try eval(mul_node, &env, alloc, &w)).integer);

    const div_node = ast.makeBinary(arena, .div, ast.makeInteger(arena, 12), ast.makeInteger(arena, 4));
    try std.testing.expectEqual(@as(i64, 3), (try eval(div_node, &env, alloc, &w)).integer);

    const mod_node = ast.makeBinary(arena, .mod, ast.makeInteger(arena, 7), ast.makeInteger(arena, 3));
    try std.testing.expectEqual(@as(i64, 1), (try eval(mod_node, &env, alloc, &w)).integer);
}

test "eval: division by zero returns DivisionByZero" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const div_node = ast.makeBinary(arena, .div, ast.makeInteger(arena, 1), ast.makeInteger(arena, 0));
    try std.testing.expectError(error.DivisionByZero, eval(div_node, &env, alloc, &w));
}

test "eval: type mismatch surfaces as TypeMismatch" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const node = ast.makeBinary(arena, .add, ast.makeInteger(arena, 1), ast.makeString(arena, "s"));
    try std.testing.expectError(error.TypeMismatch, eval(node, &env, alloc, &w));
}

test "eval: string concatenation via add" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const node = ast.makeBinary(arena, .add, ast.makeString(arena, "foo"), ast.makeString(arena, "bar"));
    const result = try eval(node, &env, alloc, &w);
    defer alloc.free(result.string);
    try std.testing.expectEqualStrings("foobar", result.string);
}

test "eval: local variable read on undefined variable errors" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const node = ast.makeLocalVarRead(arena, "x");
    try std.testing.expectError(error.UndefinedVariable, eval(node, &env, alloc, &w));
}

test "eval: local variable write defines and returns the assigned value" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const write_node = ast.makeLocalVarWrite(arena, "x", ast.makeInteger(arena, 5));
    const result = try eval(write_node, &env, alloc, &w);
    try std.testing.expectEqual(@as(i64, 5), result.integer);
    try std.testing.expectEqual(@as(i64, 5), env.get("x").?.integer);

    const read_node = ast.makeLocalVarRead(arena, "x");
    try std.testing.expectEqual(@as(i64, 5), (try eval(read_node, &env, alloc, &w)).integer);
}

test "eval: generic assignment node with local_variable_read target" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const node = ast.makeAssignment(arena, ast.makeLocalVarRead(arena, "x"), ast.makeInteger(arena, 9));
    const result = try eval(node, &env, alloc, &w);
    try std.testing.expectEqual(@as(i64, 9), result.integer);
    try std.testing.expectEqual(@as(i64, 9), env.get("x").?.integer);
}

test "eval: unknown method call errors" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const node = ast.makeCall(arena, null, "frobnicate", &.{}, null);
    try std.testing.expectError(error.UnknownMethod, eval(node, &env, alloc, &w));
}

test "acceptance: x = 3; y = 4; puts x + y prints 7" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const x_write = ast.makeLocalVarWrite(arena, "x", ast.makeInteger(arena, 3));
    const y_write = ast.makeLocalVarWrite(arena, "y", ast.makeInteger(arena, 4));
    const sum = ast.makeBinary(arena, .add, ast.makeLocalVarRead(arena, "x"), ast.makeLocalVarRead(arena, "y"));
    const args = arena.alloc(ast.Node, 1);
    args[0] = sum;
    const puts_call = ast.makeCall(arena, null, "puts", args, null);

    const statements = arena.alloc(ast.Node, 3);
    statements[0] = x_write;
    statements[1] = y_write;
    statements[2] = puts_call;
    const program = ast.makeProgram(arena, statements);

    _ = try eval(program, &env, alloc, &w);
    try std.testing.expectEqualStrings("7\n", w.buffered());
}
