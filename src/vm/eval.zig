//! Tree-walking evaluator for the Fola AST.
//!
//! `eval()` recursively walks a Fola `ast.Node` tree, producing a runtime
//! `Value`. It covers literals, binary operations, local variable reads and
//! writes, `if`/`elsif`/`else`, `unless`, `while` (and desugared `until`),
//! method definitions and calls, blocks/`yield`, `return`, and a minimal
//! `puts`/`print` builtin — enough to evaluate:
//! ```ruby
//! x = 3
//! y = 4
//! puts x + y
//! ```
//! Class definitions and object instantiation are also supported: `class
//! Point ... end` registers a runtime class object, `Point.new(args)` allocates
//! an instance and invokes its `initialize`, and defined instance methods can
//! be dispatched on objects (with `self` and `@ivar` access in scope). Other
//! statement forms surface as `error.UnsupportedNode`.

const std = @import("std");
const ast = @import("ast");
const value = @import("value");
const array = @import("array.zig");
const hash = @import("hash.zig");
const string = @import("string.zig");
const regexp = @import("regexp.zig");
const kernel = @import("kernel.zig");
const file = @import("file.zig");
const dirs = @import("dir.zig");
const sockets = @import("socket.zig");
const uris = @import("uri.zig");
const json = @import("json.zig");
const marshal = @import("marshal.zig");
const ffi = @import("ffi.zig");
const extension = @import("extension.zig");
const sqlite = @import("sqlite.zig");
const redis = @import("redis.zig");
const formats = @import("formats.zig");
const http = @import("http.zig");
const times = @import("time.zig");
const dates = @import("date.zig");
const collections = value.collections;
const processes = @import("process.zig");
const env_mod = @import("env.zig");
const threads = @import("thread.zig");
const wasi = @import("wasi.zig");
const js = @import("js.zig");
const profiler = @import("profiler.zig");

const Value = value.Value;
const Environment = env_mod.Environment;

pub const EvalError = error{
    TypeMismatch,
    DivisionByZero,
    UndefinedVariable,
    UndefinedConstant,
    UnknownMethod,
    ArgumentError,
    IndexError,
    KeyError,
    NoBlockGiven,
    UnsupportedNode,
    OutOfMemory,
    WriteFailed,
    /// Internal control-flow signal for `return`; always caught by the
    /// enclosing method call (`callFunction`) and never observed by
    /// `eval`'s callers. See `Environment.return_slot`.
    Return,
    Retry,
    /// Raised by `raise`/`fail`, caught by a matching `begin`/`rescue` or
    /// propagated to the host with `Environment.pending_exception` set.
    RaisedException,
    /// Raised by `throw`. Caught by the innermost enclosing `catch` whose
    /// tag matches (see `evalCatch`); otherwise propagates like any other
    /// error. See `Environment.pending_throw_tag`/`pending_throw_value`.
    Thrown,
    /// Unwinds a thread that `Thread#kill` (or `Thread.exit`) ended; caught
    /// where the thread's block was called (see `runThread`).
    ThreadKilled,
};

/// Evaluate `node` against `env`, using `allocator` for any heap allocation
/// (e.g. string concatenation) and `writer` for builtin output (`puts`).
pub fn eval(node: ast.Node, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    @import("spec.zig").recordHit(node, env);
    profiler.tick();
    if (threads.current()) |t| try t.scheduler.checkpoint(t);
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
            env.assign(n.name, val) catch return error.OutOfMemory;
            break :blk val;
        },
        .global_variable_read => |n| evalGlobalRead(n.name, env, allocator),
        .constant_read => |n| if (env.getConstant(n.name)) |v|
            v
        else if (if (env.insideActor()) null else try specialConstant(env, allocator, n.name)) |v|
            v
        else if (isBuiltinClassName(n.name) and !(env.insideActor() and actorForbiddenClass(n.name)))
            .{ .class = try getBuiltinClass(env.root(), allocator, n.name) }
        else
            error.UndefinedConstant,
        .self => env.findSelf() orelse error.UnsupportedNode,
        .instance_variable_read => |n| evalIvarRead(n, env),
        .instance_variable_write => |n| evalIvarWrite(n, env, allocator, writer),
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
        // Short-circuit `&&`/`and` and `||`/`or`: the right side runs only
        // when the left doesn't decide the result, which is returned as-is.
        .and_node => |n| blk: {
            const left = try eval(n.left, env, allocator, writer);
            break :blk if (left.isTruthy()) try eval(n.right, env, allocator, writer) else left;
        },
        .or_node => |n| blk: {
            const left = try eval(n.left, env, allocator, writer);
            break :blk if (left.isTruthy()) left else try eval(n.right, env, allocator, writer);
        },
        .call => |n| evalCall(n, env, allocator, writer),
        .array_literal => |n| evalArrayLiteral(n, env, allocator, writer),
        .hash_literal => |n| evalHashLiteral(n, env, allocator, writer),
        .range => |n| evalRange(n, env, allocator, writer),

        .if_node => |n| evalIf(n, env, allocator, writer),
        .unless_node => |n| evalUnless(n, env, allocator, writer),
        .while_node => |n| evalWhile(n, env, allocator, writer),
        .case_match_node => |n| evalCaseMatch(n, env, allocator, writer),
        .unary => |n| evalUnary(n, env, allocator, writer),
        .def => |n| evalDef(n, env, allocator),
        .class_def => |n| if (env.insideActor()) actorError(env, allocator, "actors cannot define or reopen classes") else evalClassDef(n, env, allocator, writer),
        .module_def => |n| if (env.insideActor()) actorError(env, allocator, "actors cannot define or reopen modules") else evalModuleDef(n, env, allocator, writer),
        .return_node => |n| evalReturn(n, env, allocator, writer),
        .yield_node => |n| evalYield(n, env, allocator, writer),
        .super_node => |n| evalSuper(n, env, allocator, writer),
        .begin => |n| evalBegin(n, env, allocator, writer),
        .retry => if (env.root().rescue_depth > 0) error.Retry else error.UnsupportedNode,

        else => error.UnsupportedNode,
    };
}

fn rescueMatches(clause: ast.RescueNode, exception: Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!bool {
    if (exception != .object) return false;
    if (clause.exceptions.len == 0) {
        const standard = try getBuiltinClass(env.root(), allocator, "StandardError");
        return classInherits(exception.object.class, standard);
    }
    for (clause.exceptions) |node| {
        const candidate = try eval(node, env, allocator, writer);
        if (candidate != .class) return error.TypeMismatch;
        if (classInherits(exception.object.class, candidate.class)) return true;
    }
    return false;
}

fn classInherits(actual: *value.Class, expected: *value.Class) bool {
    var current: ?*value.Class = actual;
    while (current) |class_obj| : (current = class_obj.superclass) {
        if (class_obj == expected) return true;
    }
    return false;
}

fn evalBegin(n: *ast.BeginNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const root = env.root();
    const prior_exception = root.current_exception;
    var outcome: EvalError!Value = undefined;
    retry_loop: while (true) {
        outcome = eval(n.body, env, allocator, writer);
        if (outcome) |body_value| {
            outcome = if (n.else_branch) |branch| eval(branch, env, allocator, writer) else body_value;
        } else |body_error| {
            if (body_error == error.RaisedException) {
                const exception = root.pending_exception;
                for (n.rescues) |clause| {
                    const matches = rescueMatches(clause, exception, env, allocator, writer) catch |err| {
                        outcome = err;
                        break;
                    };
                    if (!matches) continue;
                    root.current_exception = exception;
                    if (clause.variable) |binding| {
                        env.set(binding.name, exception) catch {
                            outcome = error.OutOfMemory;
                            break;
                        };
                    }
                    root.rescue_depth += 1;
                    outcome = eval(clause.body, env, allocator, writer);
                    root.rescue_depth -= 1;
                    if (outcome) |_| {
                        root.current_exception = prior_exception;
                    } else |rescue_error| {
                        if (rescue_error == error.Retry) {
                            root.current_exception = prior_exception;
                            continue :retry_loop;
                        }
                    }
                    break;
                }
            }
        }
        break;
    }
    if (n.ensure_branch) |ensure_branch| {
        _ = eval(ensure_branch.body, env, allocator, writer) catch |err| {
            if (err != error.RaisedException) root.current_exception = prior_exception;
            return err;
        };
    }
    if (outcome) |_| root.current_exception = prior_exception else |err| {
        if (err != error.RaisedException) root.current_exception = prior_exception;
    }
    return outcome;
}

fn evalStatements(statements: []ast.Node, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    var result: Value = .{ .nil = {} };
    for (statements) |stmt| {
        result = try eval(stmt, env, allocator, writer);
        try runPendingTraps(env, allocator, writer);
    }
    return result;
}

/// Evaluate an array literal (e.g. `[1, 2, 3]`): a fresh heap-allocated
/// `value.Array` holding each element's evaluated value.
fn evalArrayLiteral(n: *ast.ArrayLiteralNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const list = array.create(allocator) catch return error.OutOfMemory;
    for (n.elements) |element| {
        const val = try eval(element, env, allocator, writer);
        list.append(allocator, val) catch return error.OutOfMemory;
    }
    return .{ .array = list };
}

/// Evaluate a hash literal (e.g. `{a: 1, "b" => 2}`): a fresh heap-allocated
/// `value.Hash` holding each key/value pair's evaluated values. Keys must be
/// scalar runtime values (symbol, string, integer, float, boolean, nil);
/// anything else (e.g. an array or hash key) is a `TypeMismatch`.
fn evalHashLiteral(n: *ast.HashLiteralNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const table = hash.create(allocator) catch return error.OutOfMemory;
    for (n.elements) |pair| {
        const key = try eval(pair.key, env, allocator, writer);
        const val = try eval(pair.value, env, allocator, writer);
        _ = hash.set(table, allocator, key, val) catch |err| return mapHashError(err);
    }
    return .{ .hash = table };
}

fn evalBinary(n: *ast.BinaryNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const left = try eval(n.left, env, allocator, writer);
    const right = try eval(n.right, env, allocator, writer);
    if (left == .integer and right == .integer) {
        if (integerBinary(n.op, left.integer, right.integer)) |result| return result;
    } else if (left == .float and right == .float) {
        if (floatBinary(n.op, left.float, right.float)) |result| return result;
    }
    return evalBinaryValues(n, left, right, env, allocator, writer);
}

/// `a op b` for two Integers, or `null` where the general path is needed
/// (overflow into a big integer, division, powers, shifts).
inline fn integerBinary(op: ast.BinOp, a: i64, b: i64) ?Value {
    switch (op) {
        .add => {
            const result, const overflow = @addWithOverflow(a, b);
            return if (overflow == 0) .{ .integer = result } else null;
        },
        .sub => {
            const result, const overflow = @subWithOverflow(a, b);
            return if (overflow == 0) .{ .integer = result } else null;
        },
        .mul => {
            const result, const overflow = @mulWithOverflow(a, b);
            return if (overflow == 0) .{ .integer = result } else null;
        },
        .eq => return .{ .boolean = a == b },
        .neq => return .{ .boolean = a != b },
        .lt => return .{ .boolean = a < b },
        .gt => return .{ .boolean = a > b },
        .leq => return .{ .boolean = a <= b },
        .geq => return .{ .boolean = a >= b },
        .bitwise_and => return .{ .integer = a & b },
        .bitwise_or => return .{ .integer = a | b },
        .bitwise_xor => return .{ .integer = a ^ b },
        else => return null,
    }
}

/// `a op b` for two Floats, or `null` where the general path is needed.
inline fn floatBinary(op: ast.BinOp, a: f64, b: f64) ?Value {
    return switch (op) {
        .add => .{ .float = a + b },
        .sub => .{ .float = a - b },
        .mul => .{ .float = a * b },
        else => null,
    };
}

noinline fn evalBinaryValues(n: *ast.BinaryNode, left: Value, right: Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (left == .object and isBuiltinClass(env, left.object.class, "Pathname")) {
        if (try evalPathnameBinary(n.op, left.object, right, env, allocator)) |result| return result;
    }
    if (left == .object and uriKindOf(left.object) != null) {
        if (try evalUriBinary(n.op, left.object, right, env, allocator)) |result| return result;
    }
    if (left == .object and isTimeObject(env, left.object)) {
        if (try evalTimeBinary(n.op, left.object, right, env, allocator)) |result| return result;
    }
    if (left == .object and isDateObject(env, left.object)) {
        if (try evalDateBinary(n.op, left.object, right, env, allocator)) |result| return result;
    }
    if (left == .object and (n.op == .eq or n.op == .neq) and isDbModelClass(env, left.object.class)) {
        const same = if (findMethod(left.object.class, "==")) |func|
            (try invokeFunctionValues(func, &.{right}, null, left, env, allocator, writer)).isTruthy()
        else
            try dbSameRecord(left.object, right, env, allocator, writer);
        return .{ .boolean = same == (n.op == .eq) };
    }

    return switch (n.op) {
        .add => left.add(right, allocator) catch |err| mapOpError(err),
        .sub => left.sub(right, allocator) catch |err| mapOpError(err),
        // `"ab" * count` repeats the string, matching Ruby; numeric operands
        // stay multiplication.
        .mul => blk: {
            if (left == .string) {
                const count = switch (right) {
                    .integer => |v| v,
                    else => return error.TypeMismatch,
                };
                break :blk Value{ .string = string.repeat(allocator, left.string, count) catch |err| return mapStringError(err) };
            }
            break :blk left.mul(right, allocator) catch |err| mapOpError(err);
        },
        .div => left.div(right, allocator) catch |err| mapOpError(err),
        .mod => left.mod(right, allocator) catch |err| mapOpError(err),
        .pow => left.pow(right, allocator) catch |err| mapOpError(err),
        .bitwise_and => left.bitwiseAnd(right) catch |err| mapOpError(err),
        .bitwise_or => left.bitwiseOr(right) catch |err| mapOpError(err),
        .bitwise_xor => left.bitwiseXor(right) catch |err| mapOpError(err),
        // `array << value` appends in place and evaluates to the array,
        // matching Ruby; integer `<<` stays a bitwise shift; `string << s`
        // appends (immutably, returning a fresh buffer).
        .lshift => blk: {
            if (left == .array) {
                left.array.append(allocator, right) catch return error.OutOfMemory;
                break :blk left;
            }
            // `file << obj` writes `obj.to_s` and evaluates to the file.
            if (left == .object and isFileObject(env, left.object)) {
                try fileWrite(left.object, try valueToS(right, allocator), env, allocator);
                break :blk left;
            }
            // `heap << item`, `set << item`, and `trie << word` add in place.
            if (left == .object and left.object.native_collection != null) {
                if (try collectionCall(left.object, "<<", &.{right}, null, env, allocator, writer)) |result| break :blk result;
            }
            // `socket << obj` likewise writes to the peer.
            if (left == .object and isStreamSocket(env, left.object)) {
                try socketWrite(left.object, try valueToS(right, allocator), env, allocator);
                break :blk left;
            }
            if (left == .string) {
                const suffix = switch (right) {
                    .string => |v| v,
                    else => return error.TypeMismatch,
                };
                break :blk Value{ .string = string.concat(allocator, left.string, suffix) catch |err| return mapStringError(err) };
            }
            break :blk left.lshift(right) catch |err| mapOpError(err);
        },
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

fn evalIf(n: *ast.IfNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if ((try eval(n.condition, env, allocator, writer)).isTruthy()) {
        return eval(n.then_branch, env, allocator, writer);
    }
    for (n.elsif_branches) |branch| {
        if ((try eval(branch.condition, env, allocator, writer)).isTruthy()) {
            return eval(branch.body, env, allocator, writer);
        }
    }
    if (n.else_branch) |else_branch| {
        return eval(else_branch, env, allocator, writer);
    }
    return .{ .nil = {} };
}

fn evalCaseMatch(n: *ast.CaseMatchNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const subject = try eval(n.expression, env, allocator, writer);
    for (n.clauses) |clause| {
        var bindings = Environment.init(allocator, env);
        defer bindings.deinit();
        if (try matchPattern(clause.pattern, subject, &bindings, env, allocator, writer)) {
            if (clause.guard) |guard| {
                if (!(try eval(guard, &bindings, allocator, writer)).isTruthy()) continue;
            }
            var it = bindings.vars.iterator();
            while (it.next()) |entry| env.set(entry.key_ptr.*, entry.value_ptr.*) catch return error.OutOfMemory;
            return eval(clause.body, env, allocator, writer);
        }
    }
    if (n.else_branch) |other| return eval(other, env, allocator, writer);
    return raiseNamed(env, allocator, "NoMatchingPatternError", "no matching pattern", null);
}

fn matchPattern(pattern: ast.Pattern, subject: Value, bindings: *Environment, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!bool {
    return switch (pattern) {
        .literal => |expr| subject.equals(try eval(expr, env, allocator, writer)),
        .binding => |name| blk: {
            bindings.set(name, subject) catch return error.OutOfMemory;
            break :blk true;
        },
        .wildcard => true,
        .array => |p| blk: {
            if (subject != .array) break :blk false;
            const items = subject.array.items;
            const fixed = p.requireds.len + p.posts.len;
            if (items.len < fixed or (!p.has_rest and items.len != fixed)) break :blk false;
            for (p.requireds, items[0..p.requireds.len]) |element, item| {
                if (!try matchPattern(element, item, bindings, env, allocator, writer)) break :blk false;
            }
            for (p.posts, items[items.len - p.posts.len ..]) |element, item| {
                if (!try matchPattern(element, item, bindings, env, allocator, writer)) break :blk false;
            }
            if (p.rest) |name| bindings.set(name, .{ .array = array.copy(allocator, items[p.requireds.len .. items.len - p.posts.len]) catch return error.OutOfMemory }) catch return error.OutOfMemory;
            break :blk true;
        },
        .hash => |entries| blk: {
            if (subject != .hash) break :blk false;
            for (entries) |entry| {
                const key = try eval(entry.key, env, allocator, writer);
                const item = (hash.get(subject.hash, allocator, key) catch return error.OutOfMemory) orelse break :blk false;
                if (!try matchPattern(entry.pattern, item, bindings, env, allocator, writer)) break :blk false;
            }
            break :blk true;
        },
        .find => |p| blk: {
            if (subject != .array or subject.array.items.len < p.requireds.len) break :blk false;
            const items = subject.array.items;
            for (0..items.len - p.requireds.len + 1) |start| {
                var candidate = Environment.init(allocator, bindings);
                defer candidate.deinit();
                var matched = true;
                for (p.requireds, items[start .. start + p.requireds.len]) |element, item| {
                    if (!try matchPattern(element, item, &candidate, env, allocator, writer)) {
                        matched = false;
                        break;
                    }
                }
                if (!matched) continue;
                if (p.left) |name| candidate.set(name, .{ .array = array.copy(allocator, items[0..start]) catch return error.OutOfMemory }) catch return error.OutOfMemory;
                if (p.right) |name| candidate.set(name, .{ .array = array.copy(allocator, items[start + p.requireds.len ..]) catch return error.OutOfMemory }) catch return error.OutOfMemory;
                var it = candidate.vars.iterator();
                while (it.next()) |entry| bindings.set(entry.key_ptr.*, entry.value_ptr.*) catch return error.OutOfMemory;
                break :blk true;
            }
            break :blk false;
        },
        .alternative => |alt| blk: {
            var candidate = Environment.init(allocator, bindings);
            defer candidate.deinit();
            if (!try matchPattern(alt.left.*, subject, &candidate, env, allocator, writer) and
                !try matchPattern(alt.right.*, subject, &candidate, env, allocator, writer)) break :blk false;
            var it = candidate.vars.iterator();
            while (it.next()) |entry| bindings.set(entry.key_ptr.*, entry.value_ptr.*) catch return error.OutOfMemory;
            break :blk true;
        },
        .unsupported => error.UnsupportedNode,
    };
}

fn evalUnless(n: *ast.UnlessNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (!(try eval(n.condition, env, allocator, writer)).isTruthy()) {
        return eval(n.then_branch, env, allocator, writer);
    }
    if (n.else_branch) |else_branch| {
        return eval(else_branch, env, allocator, writer);
    }
    return .{ .nil = {} };
}

fn evalWhile(n: *ast.WhileNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    while ((try eval(n.condition, env, allocator, writer)).isTruthy()) {
        _ = try eval(n.body, env, allocator, writer);
    }
    return .{ .nil = {} };
}

/// Only `not` (used by `until`'s while-not desugaring) is currently
/// evaluated; `neg`/`bitwise_not` are not yet supported.
fn evalUnary(n: *ast.UnaryNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    return switch (n.op) {
        .not => .{ .boolean = !(try eval(n.operand, env, allocator, writer)).isTruthy() },
        else => error.UnsupportedNode,
    };
}

fn mapOpError(err: Value.OpError) EvalError {
    return switch (err) {
        error.TypeMismatch => error.TypeMismatch,
        error.DivisionByZero => error.DivisionByZero,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// Store a method definition. Inside a class body the method is registered on
/// the enclosing class's method table (the class owns it); otherwise it is
/// stored in `env`'s local scope. Returns the method name as a symbol,
/// matching Ruby's `def` return value.
fn evalDef(n: *ast.DefNode, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    const func = allocator.create(value.UserFunction) catch return error.OutOfMemory;
    func.* = .{ .name = n.name, .params = n.params, .body = n.body, .kind = n.kind };
    if (env.findCurrentClass()) |class_obj| {
        func.owner = class_obj;
        const methods = if (n.kind == .singleton) &class_obj.singleton_methods else &class_obj.methods;
        methods.put(allocator, n.name, func) catch return error.OutOfMemory;
    } else {
        env.setFunction(n.name, func) catch return error.OutOfMemory;
    }
    return .{ .symbol = n.name };
}

/// Evaluate a `class Name ... end` definition: allocate a runtime class
/// object, evaluate its body (so `def`s register instance methods on it), bind
/// the name as a constant, and return the class value. An explicit superclass
/// must resolve to a class before the body is evaluated.
fn evalClassDef(n: *ast.ClassDefNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const class_obj = allocator.create(value.Class) catch return error.OutOfMemory;
    class_obj.* = .{ .name = n.name, .superclass = null, .methods = .empty };

    // Take ownership immediately so the class (and any accessor allocations
    // made while evaluating its body) is freed by `env.deinit()` even when a
    // body error aborts before the constant is bound.
    env.classes.append(allocator, class_obj) catch return error.OutOfMemory;

    if (n.superclass) |superclass_node| {
        const super_val = try eval(superclass_node, env, allocator, writer);
        class_obj.superclass = switch (super_val) {
            .class => |superclass| if (!superclass.is_module) superclass else return error.TypeMismatch,
            else => return error.TypeMismatch,
        };
    } else if (!std.mem.eql(u8, n.name, "Object")) {
        // Every class implicitly descends from Object, matching Ruby, so
        // `superclass`/`ancestors`/`is_a?(Object)` are meaningful instead of
        // stopping immediately. See `getBuiltinClass`.
        class_obj.superclass = try getBuiltinClass(env.root(), allocator, "Object");
    }

    // Evaluate the body in a transient scope that routes `def` to the class
    // and exposes `self` (the class object) for instance-variable access.
    const class_env = Environment.create(allocator, env) catch return error.OutOfMemory;
    defer class_env.release();
    class_env.current_class = class_obj;
    class_env.current_self = .{ .class = class_obj };

    _ = try eval(n.body, class_env, allocator, writer);

    env.setConstant(n.name, .{ .class = class_obj }) catch return error.OutOfMemory;
    return .{ .class = class_obj };
}

fn evalModuleDef(n: *ast.ModuleDefNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const module_obj = allocator.create(value.Class) catch return error.OutOfMemory;
    module_obj.* = .{ .name = n.name, .is_module = true };
    env.classes.append(allocator, module_obj) catch return error.OutOfMemory;

    const module_env = Environment.create(allocator, env) catch return error.OutOfMemory;
    defer module_env.release();
    module_env.current_class = module_obj;
    module_env.current_self = .{ .class = module_obj };
    _ = try eval(n.body, module_env, allocator, writer);

    env.setConstant(n.name, .{ .class = module_obj }) catch return error.OutOfMemory;
    return .{ .class = module_obj };
}

/// Read an instance variable from the current `self` object. Ruby semantics:
/// an uninitialized instance variable evaluates to `nil`.
fn evalIvarRead(n: *ast.InstanceVariableReadNode, env: *Environment) EvalError!Value {
    const self_value = env.findSelf() orelse return error.UnsupportedNode;
    return switch (self_value) {
        .object => |o| o.ivars.get(n.name) orelse Value{ .nil = {} },
        .class => |c| c.ivars.get(n.name) orelse Value{ .nil = {} },
        else => return error.UnsupportedNode,
    };
}

/// Write an instance variable on the current self object. Returns the value,
/// matching Ruby's assignment semantics.
fn evalIvarWrite(n: *ast.InstanceVariableWriteNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const val = try eval(n.value, env, allocator, writer);
    const self_value = env.findSelf() orelse return error.UnsupportedNode;
    switch (self_value) {
        .object => |o| {
            if (actorOf(o) != null) return actorError(env, allocator, "actor handles cannot store instance variables");
            o.ivars.put(allocator, n.name, val) catch return error.OutOfMemory;
        },
        .class => |c| c.ivars.put(allocator, n.name, val) catch return error.OutOfMemory,
        else => return error.UnsupportedNode,
    }
    return val;
}

/// Evaluate a `return` statement: writes its value into the nearest
/// enclosing method call's return slot (walking up through any block
/// scopes, so a `return` inside a yielded block is a non-local return that
/// exits the method) and unwinds via `error.Return`.
fn evalReturn(n: *ast.ReturnNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const val = if (n.value) |v| try eval(v, env, allocator, writer) else Value{ .nil = {} };
    if (env.findReturnSlot()) |slot| {
        slot.* = val;
        env.root().pending_return_target = slot;
    }
    return error.Return;
}

/// Evaluate a `yield` by invoking the block passed to the nearest enclosing
/// method call.
fn evalYield(n: *ast.YieldNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const block = env.getBlock() orelse return error.NoBlockGiven;
    return invokeClosure(block, n.args, env, allocator, writer);
}

fn evalSuper(n: *ast.SuperNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const current_func = env.findCurrentFunction() orelse return error.UnknownMethod;
    const owner = current_func.owner orelse return error.UnknownMethod;
    const self_value = env.findSelf() orelse return error.UnknownMethod;
    const parent_func = if (current_func.kind == .singleton) blk: {
        const parent = owner.superclass orelse return error.UnknownMethod;
        break :blk findSingletonMethod(parent, current_func.name) orelse return error.UnknownMethod;
    } else blk: {
        const receiver_class = switch (self_value) {
            .object => |object| object.class,
            .class => |class_obj| class_obj,
            else => return error.UnknownMethod,
        };
        break :blk findMethodAfter(receiver_class, owner, current_func.name) orelse return error.UnknownMethod;
    };

    var closure: value.Closure = undefined;
    var block = env.getBlock();
    if (n.block) |block_node| {
        if (block_node != .block) return error.UnsupportedNode;
        closure = .{ .params = block_node.block.params, .body = block_node.block.body, .env = env };
        block = &closure;
    }

    if (n.forward_args) {
        return invokeFunctionValues(parent_func, env.findCurrentArgs(), block, self_value, env, allocator, writer);
    }
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    return invokeFunctionValues(parent_func, args, block, self_value, env, allocator, writer);
}

fn evalCall(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const previous = env.call_frame;
    const frame = @import("env.zig").CallFrame{
        .previous = previous,
        .path = env.active_path orelse env.root().active_path orelse env.root().script_path orelse "(eval)",
        .line = n.loc.line,
        .label = n.method,
    };
    env.call_frame = &frame;
    defer env.call_frame = previous;
    if (n.receiver) |r| {
        if (r == .constant_read and std.mem.eql(u8, r.constant_read.name, "FolaSpec")) {
            if (!std.mem.eql(u8, n.method, "run") or n.args.len != 0 or n.block != null) return error.ArgumentError;
            const result = try @import("spec.zig").run(env, allocator, writer, false);
            return .{ .boolean = result.failures == 0 };
        }
    }
    // Explicit receiver (e.g. `Point.new`, `p.distance(q)`).
    if (n.receiver) |receiver_node| {
        // The builtin `Math` module (e.g. `Math.sqrt(...)`) is dispatched
        // before the receiver node is evaluated, so `Math` need not be
        // registered as a runtime constant.
        if (receiver_node == .constant_read and std.mem.eql(u8, receiver_node.constant_read.name, "Math")) {
            return evalMathModuleCall(n, env, allocator, writer);
        }
        // The outer method has not started while its receiver is evaluated.
        // A nested `caller_locations` must see the enclosing call, not this
        // still-pending send (e.g. `caller_locations[0].lineno`).
        const receiver = blk: {
            env.call_frame = previous;
            defer env.call_frame = &frame;
            break :blk try eval(receiver_node, env, allocator, writer);
        };
        return evalReceiverCall(receiver, n, env, allocator, writer);
    }

    // puts / print builtins.
    if (std.mem.eql(u8, n.method, "puts") or std.mem.eql(u8, n.method, "print")) {
        const newline = std.mem.eql(u8, n.method, "puts");
        if (n.args.len == 0) {
            if (newline) writer.writeAll("\n") catch return error.WriteFailed;
            return .{ .nil = {} };
        }
        for (n.args) |arg_node| {
            const arg_val = try eval(arg_node, env, allocator, writer);
            writeValue(writer, arg_val, allocator) catch return error.WriteFailed;
            if (newline) writer.writeAll("\n") catch return error.WriteFailed;
        }
        return .{ .nil = {} };
    }

    // A user-defined top-level function registered with `def name ... end`.
    if (env.getFunction(n.method)) |func| {
        var closure: value.Closure = undefined;
        var block: ?*value.Closure = null;
        if (n.block) |block_node| {
            closure = .{ .params = block_node.block.params, .body = block_node.block.body, .env = env };
            block = &closure;
        }
        return invokeFunction(func, n.args, block, null, env, allocator, writer);
    }

    if (try @import("spec.zig").call(n, env, allocator, writer)) |result| return result;

    if (try evalKernelBuiltin(n, env, allocator, writer)) |result| return result;

    // Prism parses a bare name in a separately parsed `Binding#eval` line as
    // a call. Resolve captured locals when no method matched.
    if (n.args.len == 0 and n.block == null) {
        if (env.vars.get(n.method)) |local| return local;
    }

    // Implicit receiver inside a method body: dispatch on `self`.
    if (env.findSelf()) |self_val| {
        return evalReceiverCall(self_val, n, env, allocator, writer);
    }

    // `get "/" do ... end` at the top level, once `fola/web` is required.
    if (try webClassicCall(n, env, allocator, writer)) |result| return result;

    return error.UnknownMethod;
}

/// Dispatch table for the bare (no-receiver) `Kernel` builtins added past
/// `puts`/`print` — `p`/`pp`, `sprintf`/`format`, `raise`/`fail`,
/// `exit`/`abort`, `rand`/`srand`, `warn`, and `catch`/`throw`. Returns
/// `null` when `n.method` doesn't name one of these, so `evalCall` falls
/// through to user-defined function lookup and implicit-`self` dispatch.
fn evalKernelBuiltin(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const m = n.method;
    if (std.mem.eql(u8, m, "p") or std.mem.eql(u8, m, "pp")) return try evalP(n, env, allocator, writer);
    if (std.mem.eql(u8, m, "sprintf") or std.mem.eql(u8, m, "format")) return try evalSprintf(n, env, allocator, writer);
    if (std.mem.eql(u8, m, "raise") or std.mem.eql(u8, m, "fail")) return try evalRaise(n, env, allocator, writer);
    if (std.mem.eql(u8, m, "exit")) return try evalExitOrAbort(n, env, allocator, writer, false);
    if (std.mem.eql(u8, m, "abort")) return try evalExitOrAbort(n, env, allocator, writer, true);
    if (std.mem.eql(u8, m, "rand")) return try evalRand(n, env, allocator, writer);
    if (std.mem.eql(u8, m, "Complex")) return try evalComplexConstructor(n, env, allocator, writer);
    if (std.mem.eql(u8, m, "Rational")) return try evalRationalConstructor(n, env, allocator, writer);
    if (std.mem.eql(u8, m, "srand")) return try evalSrand(n, env, allocator, writer);
    if (std.mem.eql(u8, m, "warn")) return try evalWarn(n, env, allocator, writer);
    if (std.mem.eql(u8, m, "catch")) return try evalCatch(n, env, allocator, writer);
    if (std.mem.eql(u8, m, "throw")) return try evalThrow(n, env, allocator, writer);
    if (std.mem.eql(u8, m, "binding")) return try evalKernelBinding(env, allocator);
    if (std.mem.eql(u8, m, "caller")) return try evalCaller(n, env, allocator, writer, false);
    if (std.mem.eql(u8, m, "caller_locations")) return try evalCaller(n, env, allocator, writer, true);
    if (std.mem.eql(u8, m, "debugger") or std.mem.eql(u8, m, "breakpoint")) {
        if (n.args.len != 0) return error.ArgumentError;
        const captured = try evalKernelBinding(env, allocator);
        if (env.root().debugger_hook) |hook| hook(captured.binding, writer);
        return captured;
    }
    if (std.mem.eql(u8, m, "require")) return try evalRequire(n, env, allocator, writer);
    // A method named `load` is common, so a user-defined one wins.
    if (std.mem.eql(u8, m, "load") and !definesMethod(env, m)) return try evalLoad(n, env, allocator, writer);
    if (std.mem.eql(u8, m, "trap")) return try evalTrap(n, env, allocator, writer);
    if (std.mem.eql(u8, m, "sleep") and !definesMethod(env, m)) return try evalSleep(n, env, allocator, writer);
    if (std.mem.eql(u8, m, "exec")) {
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        return try processExec(env, allocator, writer, args);
    }
    if (std.mem.eql(u8, m, "URI")) {
        // `URI(uri_or_string)`
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        try expectArity(args, 1, 1);
        if (args[0] == .object and uriKindOf(args[0].object) != null) return args[0];
        return try uriObject(env, allocator, try parseUri(env, allocator, try stringArg(args[0])));
    }
    if (std.mem.eql(u8, m, "Pathname")) {
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        return try pathnameFromArgs(args, env, allocator);
    }
    return null;
}

fn formatFrame(allocator: std.mem.Allocator, frame: *const env_mod.CallFrame) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}:{d}:in `{s}'", .{ frame.path, frame.line, frame.label });
}

/// Both backtrace APIs share the same live call sites. The first frame is the
/// builtin itself, so the default offset of zero starts at its caller.
fn evalCaller(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer, locations: bool) EvalError!Value {
    if (n.args.len > 2) return error.ArgumentError;
    var skip: usize = 0;
    var limit: usize = std.math.maxInt(usize);
    if (n.args.len >= 1) {
        const v = try eval(n.args[0], env, allocator, writer);
        if (v != .integer or v.integer < 0) return error.ArgumentError;
        skip = @intCast(v.integer);
    }
    if (n.args.len == 2) {
        const v = try eval(n.args[1], env, allocator, writer);
        if (v != .integer or v.integer < 0) return error.ArgumentError;
        limit = @intCast(v.integer);
    }
    const list = array.create(allocator) catch return error.OutOfMemory;
    var frame = if (env.call_frame) |current| current.previous else null;
    while (frame) |site| : (frame = site.previous) {
        if (skip > 0) {
            skip -= 1;
            continue;
        }
        if (list.items.len >= limit) break;
        const formatted = formatFrame(allocator, site) catch return error.OutOfMemory;
        if (!locations) {
            list.append(allocator, .{ .string = formatted }) catch return error.OutOfMemory;
            continue;
        }
        const cls = try getBuiltinClass(env.root(), allocator, "Thread::Backtrace::Location");
        const obj = allocator.create(value.Object) catch return error.OutOfMemory;
        obj.* = .{ .class = cls, .ivars = .empty };
        env.root().registerObject(obj) catch return error.OutOfMemory;
        obj.ivars.put(allocator, "@path", .{ .string = site.path }) catch return error.OutOfMemory;
        obj.ivars.put(allocator, "@lineno", .{ .integer = site.line }) catch return error.OutOfMemory;
        obj.ivars.put(allocator, "@label", .{ .string = site.label }) catch return error.OutOfMemory;
        obj.ivars.put(allocator, "@to_s", .{ .string = formatted }) catch return error.OutOfMemory;
        list.append(allocator, .{ .object = obj }) catch return error.OutOfMemory;
    }
    return .{ .array = list };
}

/// `Kernel#p`/`Kernel#pp`: like `puts`, but each argument is written in
/// `inspect` form (quoted strings, `:`-prefixed symbols) rather than `to_s`
/// form. Returns `nil` for zero arguments, the argument itself for one, and
/// an array of them for more than one — matching Ruby's `p`.
fn evalP(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len == 0) return .{ .nil = {} };
    const results = allocator.alloc(Value, n.args.len) catch return error.OutOfMemory;
    defer allocator.free(results);
    for (n.args, 0..) |arg_node, i| {
        results[i] = try eval(arg_node, env, allocator, writer);
        writeInspectValue(writer, results[i], allocator) catch return error.WriteFailed;
        writer.writeAll("\n") catch return error.WriteFailed;
    }
    if (results.len == 1) return results[0];
    const list = array.copy(allocator, results) catch return error.OutOfMemory;
    return .{ .array = list };
}

/// `Kernel#sprintf`/`Kernel#format`: renders its first (string) argument as
/// a format string against the rest. See `kernel.zig` for the supported
/// directive subset.
fn evalSprintf(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len == 0) return error.ArgumentError;
    const fmt_val = try eval(n.args[0], env, allocator, writer);
    const fmt = switch (fmt_val) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };
    const rest = allocator.alloc(Value, n.args.len - 1) catch return error.OutOfMemory;
    defer allocator.free(rest);
    for (n.args[1..], 0..) |arg_node, i| rest[i] = try eval(arg_node, env, allocator, writer);
    const formatted = kernel.sprintf(allocator, fmt, rest) catch |err| return switch (err) {
        error.ArgumentError => error.ArgumentError,
        error.TypeMismatch => error.TypeMismatch,
        error.OutOfMemory => error.OutOfMemory,
    };
    return .{ .string = formatted };
}

/// `Kernel#raise`/`Kernel#fail` (`fail` is a plain alias): builds an
/// exception object from 0-2 arguments — no args defaults to a
/// `RuntimeError` with a generic message; a `String` wraps it in a
/// `RuntimeError` with that message; a `Class` allocates a bare instance
/// (message defaults to the class name); a `Class` plus a `String` allocates
/// an instance with that message; an already-built exception object is
/// raised as-is — records it on the root scope, and unwinds via
/// `error.RaisedException` for the nearest matching rescue clause.
fn evalRaise(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len > 2) return error.ArgumentError;
    if (n.args.len == 0 and env.root().current_exception != .nil) {
        env.root().pending_exception = env.root().current_exception;
        return error.RaisedException;
    }
    const exc: Value = switch (n.args.len) {
        0 => try buildException(env, allocator, null, "unhandled exception"),
        1 => blk: {
            const arg = try eval(n.args[0], env, allocator, writer);
            break :blk switch (arg) {
                .string => |s| try buildException(env, allocator, null, s),
                .class => |c| blk2: {
                    if (!classInherits(c, try getBuiltinClass(env.root(), allocator, "Exception"))) return error.TypeMismatch;
                    break :blk2 try buildException(env, allocator, c, c.name);
                },
                .object => |o| if (classInherits(o.class, try getBuiltinClass(env.root(), allocator, "Exception"))) arg else return error.TypeMismatch,
                else => return error.TypeMismatch,
            };
        },
        2 => blk: {
            const class_arg = try eval(n.args[0], env, allocator, writer);
            const msg_arg = try eval(n.args[1], env, allocator, writer);
            const class_obj = switch (class_arg) {
                .class => |c| c,
                else => return error.TypeMismatch,
            };
            if (!classInherits(class_obj, try getBuiltinClass(env.root(), allocator, "Exception"))) return error.TypeMismatch;
            const msg = switch (msg_arg) {
                .string => |s| s,
                else => return error.TypeMismatch,
            };
            break :blk try buildException(env, allocator, class_obj, msg);
        },
        else => unreachable,
    };
    env.root().pending_exception = exc;
    env.root().current_exception = exc;
    return error.RaisedException;
}

/// Allocate an exception instance of `class_obj` (or a lazily-created,
/// shared `RuntimeError` when `null`) with its `@message` ivar set.
fn buildException(env: *Environment, allocator: std.mem.Allocator, class_obj: ?*value.Class, message: []const u8) EvalError!Value {
    const root = env.root();
    const cls = class_obj orelse try getBuiltinClass(root, allocator, "RuntimeError");
    const obj = allocator.create(value.Object) catch return error.OutOfMemory;
    obj.* = .{ .class = cls, .ivars = .empty };
    root.registerObject(obj) catch return error.OutOfMemory;
    obj.ivars.put(allocator, "@message", .{ .string = message }) catch return error.OutOfMemory;
    const trace = array.create(allocator) catch return error.OutOfMemory;
    var frame = env.call_frame;
    while (frame) |site| : (frame = site.previous) {
        trace.append(allocator, .{ .string = formatFrame(allocator, site) catch return error.OutOfMemory }) catch return error.OutOfMemory;
    }
    if (trace.items.len == 0) trace.append(allocator, .{ .string = root.active_path orelse root.script_path orelse "(eval)" }) catch return error.OutOfMemory;
    obj.ivars.put(allocator, "@backtrace", .{ .array = trace }) catch return error.OutOfMemory;
    return .{ .object = obj };
}

/// `Kernel#exit`/`Kernel#abort`: flush the interpreter's output and
/// terminate the process immediately (no `at_exit` hooks, and — since
/// `begin`/`rescue` can't catch it anyway yet — no `SystemExit` exception
/// object). `exit(n)` takes an integer status (default 0) or a boolean
/// (`true` -> 0, `false` -> 1); `abort(msg)` takes an optional message
/// (written before exiting) and always exits 1.
fn evalExitOrAbort(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer, comptime is_abort: bool) EvalError!Value {
    if (n.args.len > 1) return error.ArgumentError;
    var status: u8 = if (is_abort) 1 else 0;
    if (n.args.len == 1) {
        const arg = try eval(n.args[0], env, allocator, writer);
        if (is_abort) {
            const msg = switch (arg) {
                .string => |s| s,
                else => return error.TypeMismatch,
            };
            writer.writeAll(msg) catch {};
            writer.writeAll("\n") catch {};
        } else {
            status = switch (arg) {
                .integer => |i| if (i < 0 or i > 255) 1 else @intCast(i),
                .boolean => |b| if (b) 0 else 1,
                else => return error.TypeMismatch,
            };
        }
    }
    try runExitTrap(env, allocator, writer);
    writer.flush() catch {};
    std.process.exit(status);
}

/// Single process-wide RNG backing `Kernel#rand`/`Kernel#srand`. `eval()`
/// has no `std.Io` handle to draw a time- or OS-entropy-based seed from, so
/// the default seed is a bumped counter rather than Ruby's true random
/// seeding — deterministic across runs unless `srand(n)` is called
/// explicitly. Module-level state is safe here since the evaluator is
/// single-threaded.
var rand_state: ?std.Random.DefaultPrng = null;
var rand_last_seed: i64 = 0;
var rand_default_seed_counter: i64 = 0;

fn getRandom() std.Random {
    if (rand_state == null) {
        rand_default_seed_counter += 1;
        rand_last_seed = rand_default_seed_counter;
        rand_state = std.Random.DefaultPrng.init(@bitCast(rand_last_seed));
    }
    return rand_state.?.random();
}

/// `Kernel#rand`: no args -> a `Float` in `[0, 1)`; an `Integer` `n` -> an
/// `Integer` in `[0, n)`; a `Float` `n` -> a `Float` in `[0, n)`.
fn evalRand(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len > 1) return error.ArgumentError;
    const r = getRandom();
    if (n.args.len == 0) return .{ .float = r.float(f64) };
    const arg = try eval(n.args[0], env, allocator, writer);
    return switch (arg) {
        .integer => |limit| if (limit <= 0) .{ .float = r.float(f64) } else .{ .integer = r.intRangeLessThan(i64, 0, limit) },
        .float => |limit| .{ .float = r.float(f64) * limit },
        else => error.TypeMismatch,
    };
}

/// `Kernel#srand`: reseeds the shared RNG (from the given integer, or a
/// bumped default counter if omitted — see `getRandom`) and returns the
/// previous seed, matching Ruby.
fn evalSrand(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len > 1) return error.ArgumentError;
    rand_default_seed_counter += 1;
    var seed: i64 = rand_default_seed_counter;
    if (n.args.len == 1) {
        const arg = try eval(n.args[0], env, allocator, writer);
        seed = switch (arg) {
            .integer => |i| i,
            else => return error.TypeMismatch,
        };
    }
    const previous = rand_last_seed;
    rand_last_seed = seed;
    rand_state = std.Random.DefaultPrng.init(@bitCast(seed));
    return .{ .integer = previous };
}

/// `Kernel#warn`: writes each argument's `to_s` form followed by a newline.
/// Ruby sends this to `STDERR`; since `eval()` only has the one output
/// writer available to it, this writes to the same stream as `puts`.
fn evalWarn(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    for (n.args) |arg_node| {
        const v = try eval(arg_node, env, allocator, writer);
        writeValue(writer, v, allocator) catch return error.WriteFailed;
        writer.writeAll("\n") catch return error.WriteFailed;
    }
    return .{ .nil = {} };
}

/// `Kernel#catch(tag) { ... }`: runs the block, returning its normal result
/// unless a `throw` executed inside it (however deeply nested) names this
/// same `tag` (by `Value.equals`) — in which case `catch` returns `throw`'s
/// value instead. A `throw` with a different tag propagates past this
/// `catch` unchanged, for an outer one (or the top level) to handle.
/// Ruby's tag-less `catch { ... }` form (a fresh unique tag per call) isn't
/// supported yet — `tag` is required.
fn evalCatch(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len != 1) return error.ArgumentError;
    const tag = try eval(n.args[0], env, allocator, writer);
    const block_node = n.block orelse return error.NoBlockGiven;
    if (block_node != .block) return error.UnsupportedNode;
    var closure = value.Closure{ .params = block_node.block.params, .body = block_node.block.body, .env = env };

    return invokeClosureValues(&closure, &.{}, allocator, writer) catch |err| {
        if (err == error.Thrown) {
            const root = env.root();
            if (root.pending_throw_tag) |thrown_tag| {
                if (thrown_tag.equals(tag)) {
                    const val = root.pending_throw_value;
                    root.pending_throw_tag = null;
                    root.pending_throw_value = .{ .nil = {} };
                    return val;
                }
            }
        }
        return err;
    };
}

/// `Kernel#throw(tag, value = nil)`: records `tag`/`value` on the root scope
/// and unwinds via `error.Thrown` to the innermost enclosing `catch` whose
/// tag matches (see `evalCatch`).
fn evalThrow(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len < 1 or n.args.len > 2) return error.ArgumentError;
    const tag = try eval(n.args[0], env, allocator, writer);
    const val = if (n.args.len == 2) try eval(n.args[1], env, allocator, writer) else Value{ .nil = {} };
    const root = env.root();
    root.pending_throw_tag = tag;
    root.pending_throw_value = val;
    return error.Thrown;
}

/// Implement the builtin `Math` module. Currently only `sqrt` is supported
/// (e.g. `Math.sqrt(9)`); the receiver node is the `Math` constant and the
/// single argument is evaluated against `env`. Only callable methods
/// dispatched from `evalCall` — `Math` is not a registered constant.
/// Evaluate a call node's argument as a number (Integer or Float), widening
/// to `f64`. Used throughout `evalMathModuleCall`/`evalFloatCall` since every
/// `Math` function and most `Float` methods accept either.
fn evalNumericArg(node: ast.Node, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!f64 {
    return switch (try eval(node, env, allocator, writer)) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => error.TypeMismatch,
    };
}

/// Abramowitz & Stegun 7.1.26: a maximum-error-1.5e-7 rational
/// approximation of the error function. `std` has no `erf`/`erfc`, and
/// Ruby's `Math.erf`/`Math.erfc` don't need more precision than this to be
/// useful.
fn erfApprox(x: f64) f64 {
    const sign: f64 = if (x < 0) -1 else 1;
    const ax = @abs(x);
    const a1 = 0.254829592;
    const a2 = -0.284496736;
    const a3 = 1.421413741;
    const a4 = -1.453152027;
    const a5 = 1.061405429;
    const p = 0.3275911;
    const t = 1.0 / (1.0 + p * ax);
    const poly = ((((a5 * t + a4) * t + a3) * t + a2) * t + a1) * t;
    const y = 1.0 - poly * @exp(-ax * ax);
    return sign * y;
}

/// `Math.foo(...)`/`Math::PI`-as-a-call dispatch. `Math` has no runtime
/// `*Class` (see the special case in `evalCall`), so every constant and
/// function it exposes is handled here directly rather than through a real
/// method table.
fn evalMathModuleCall(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const m = n.method;

    if (std.mem.eql(u8, m, "PI")) {
        if (n.args.len != 0) return error.ArgumentError;
        return .{ .float = std.math.pi };
    }
    if (std.mem.eql(u8, m, "E")) {
        if (n.args.len != 0) return error.ArgumentError;
        return .{ .float = std.math.e };
    }

    // `atan2(y, x)`/`hypot(x, y)`/`log(x, base)`/`ldexp(fraction, exponent)`
    // are the only functions that take more than one argument.
    if (std.mem.eql(u8, m, "atan2") or std.mem.eql(u8, m, "hypot")) {
        if (n.args.len != 2) return error.ArgumentError;
        const a = try evalNumericArg(n.args[0], env, allocator, writer);
        const b = try evalNumericArg(n.args[1], env, allocator, writer);
        return .{ .float = if (std.mem.eql(u8, m, "atan2")) std.math.atan2(a, b) else std.math.hypot(a, b) };
    }
    if (std.mem.eql(u8, m, "log")) {
        if (n.args.len < 1 or n.args.len > 2) return error.ArgumentError;
        const x = try evalNumericArg(n.args[0], env, allocator, writer);
        if (n.args.len == 1) return .{ .float = @log(x) };
        const base = try evalNumericArg(n.args[1], env, allocator, writer);
        return .{ .float = std.math.log(f64, base, x) };
    }
    if (std.mem.eql(u8, m, "ldexp")) {
        if (n.args.len != 2) return error.ArgumentError;
        const fraction = try evalNumericArg(n.args[0], env, allocator, writer);
        const exponent = try evalNumericArg(n.args[1], env, allocator, writer);
        return .{ .float = std.math.ldexp(fraction, @intFromFloat(exponent)) };
    }
    if (std.mem.eql(u8, m, "frexp")) {
        if (n.args.len != 1) return error.ArgumentError;
        const x = try evalNumericArg(n.args[0], env, allocator, writer);
        const fr = std.math.frexp(x);
        const result = array.create(allocator) catch return error.OutOfMemory;
        result.append(allocator, .{ .float = fr.significand }) catch return error.OutOfMemory;
        result.append(allocator, .{ .integer = fr.exponent }) catch return error.OutOfMemory;
        return .{ .array = result };
    }

    // Every remaining function takes exactly one numeric argument.
    if (n.args.len != 1) return error.ArgumentError;
    const x = try evalNumericArg(n.args[0], env, allocator, writer);
    const result: f64 = blk: {
        if (std.mem.eql(u8, m, "sqrt")) break :blk std.math.sqrt(x);
        if (std.mem.eql(u8, m, "cbrt")) break :blk std.math.cbrt(x);
        if (std.mem.eql(u8, m, "exp")) break :blk @exp(x);
        if (std.mem.eql(u8, m, "log2")) break :blk std.math.log2(x);
        if (std.mem.eql(u8, m, "log10")) break :blk std.math.log10(x);
        if (std.mem.eql(u8, m, "sin")) break :blk @sin(x);
        if (std.mem.eql(u8, m, "cos")) break :blk @cos(x);
        if (std.mem.eql(u8, m, "tan")) break :blk @tan(x);
        if (std.mem.eql(u8, m, "asin")) break :blk std.math.asin(x);
        if (std.mem.eql(u8, m, "acos")) break :blk std.math.acos(x);
        if (std.mem.eql(u8, m, "atan")) break :blk std.math.atan(x);
        if (std.mem.eql(u8, m, "sinh")) break :blk std.math.sinh(x);
        if (std.mem.eql(u8, m, "cosh")) break :blk std.math.cosh(x);
        if (std.mem.eql(u8, m, "tanh")) break :blk std.math.tanh(x);
        if (std.mem.eql(u8, m, "asinh")) break :blk std.math.asinh(x);
        if (std.mem.eql(u8, m, "acosh")) break :blk std.math.acosh(x);
        if (std.mem.eql(u8, m, "atanh")) break :blk std.math.atanh(x);
        if (std.mem.eql(u8, m, "gamma")) break :blk std.math.gamma(f64, x);
        if (std.mem.eql(u8, m, "lgamma")) break :blk std.math.lgamma(f64, x);
        if (std.mem.eql(u8, m, "erf")) break :blk erfApprox(x);
        if (std.mem.eql(u8, m, "erfc")) break :blk 1.0 - erfApprox(x);
        return error.UnknownMethod;
    };
    return .{ .float = result };
}

fn specialObject(root: *Environment, allocator: std.mem.Allocator, class_name: []const u8) EvalError!*value.Object {
    const class_obj = try getBuiltinClass(root, allocator, class_name);
    const object = allocator.create(value.Object) catch return error.OutOfMemory;
    object.* = .{ .class = class_obj };
    root.registerObject(object) catch return error.OutOfMemory;
    return object;
}

fn specialIvar(object: *value.Object, allocator: std.mem.Allocator, name: []const u8, val: Value) EvalError!void {
    object.ivars.put(allocator, name, val) catch return error.OutOfMemory;
}

fn specialGet(object: *value.Object, name: []const u8) EvalError!Value {
    return object.ivars.get(name) orelse error.TypeMismatch;
}

fn regexpPattern(arg: Value, env: *Environment) EvalError![]const u8 {
    return switch (arg) {
        .string => |s| s,
        .object => |o| if (isBuiltinClass(env, o.class, "Regexp"))
            (try specialGet(o, "source")).string
        else
            error.TypeMismatch,
        else => error.TypeMismatch,
    };
}

fn makeMatchData(data: regexp.MatchData, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    const object = try specialObject(env, allocator, "MatchData");
    const ptr = allocator.create(regexp.MatchData) catch return error.OutOfMemory;
    ptr.* = data;
    object.native_match_data = ptr;
    object.native_match_data_deinit = struct {
        fn deinit(raw: *anyopaque, a: std.mem.Allocator) void {
            a.destroy(@as(*regexp.MatchData, @ptrCast(@alignCast(raw))));
        }
    }.deinit;
    return .{ .object = object };
}

fn matchDataCall(object: *value.Object, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const data: *regexp.MatchData = @ptrCast(@alignCast(object.native_match_data orelse return null));
    const method = n.method;
    if (std.mem.eql(u8, method, "captures") or std.mem.eql(u8, method, "to_a")) {
        if (n.args.len != 0) return error.ArgumentError;
        const list = try array.create(allocator);
        const first: usize = if (std.mem.eql(u8, method, "to_a")) 0 else 1;
        for (first..data.count + 1) |i| {
            list.append(allocator, if (data.get(i)) |s| .{ .string = s } else .{ .nil = {} }) catch return error.OutOfMemory;
        }
        return .{ .array = list };
    }
    if (std.mem.eql(u8, method, "[]") or std.mem.eql(u8, method, "begin") or std.mem.eql(u8, method, "end")) {
        if (n.args.len != 1) return error.ArgumentError;
        const arg = try eval(n.args[0], env, allocator, writer);
        const index: usize = switch (arg) {
            .integer => |i| blk: {
                if (i < 0) {
                    const adjusted = @as(i64, @intCast(data.count + 1)) + i;
                    if (adjusted < 0) return .{ .nil = {} };
                    break :blk @intCast(adjusted);
                }
                break :blk @intCast(i);
            },
            .string, .symbol => |name| blk: {
                for (data.names[1 .. data.count + 1], 1..) |entry, i| {
                    if (entry) |candidate| if (std.mem.eql(u8, candidate, name)) break :blk i;
                }
                return .{ .nil = {} };
            },
            else => return error.TypeMismatch,
        };
        if (std.mem.eql(u8, method, "begin")) return if (data.begin(index)) |p| .{ .integer = @intCast(p) } else .{ .nil = {} };
        if (std.mem.eql(u8, method, "end")) return if (data.end(index)) |p| .{ .integer = @intCast(p) } else .{ .nil = {} };
        return if (data.get(index)) |s| .{ .string = s } else .{ .nil = {} };
    }
    if (std.mem.eql(u8, method, "to_s")) {
        if (n.args.len != 0) return error.ArgumentError;
        return .{ .string = data.get(0).? };
    }
    return null;
}

fn regexpObjectCall(object: *value.Object, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (!isBuiltinClass(env, object.class, "Regexp")) return null;
    const pattern = (try specialGet(object, "source")).string;
    if (std.mem.eql(u8, n.method, "source")) {
        if (n.args.len != 0) return error.ArgumentError;
        return .{ .string = pattern };
    }
    if (std.mem.eql(u8, n.method, "match") or std.mem.eql(u8, n.method, "match?") or std.mem.eql(u8, n.method, "=~")) {
        if (n.args.len != 1) return error.ArgumentError;
        const input = try evalStringArg(n.args[0], env, allocator, writer);
        const found = regexp.Regexp.init(pattern).matchData(input);
        if (std.mem.eql(u8, n.method, "match?")) return .{ .boolean = found != null };
        if (std.mem.eql(u8, n.method, "=~")) return if (found) |d| .{ .integer = @intCast(d.begin(0).?) } else .{ .nil = {} };
        return if (found) |d| try makeMatchData(d, env, allocator) else .{ .nil = {} };
    }
    return null;
}

fn regexpClassCall(class_obj: *value.Class, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (!isBuiltinClass(env, class_obj, "Regexp") or !std.mem.eql(u8, n.method, "new")) return null;
    if (n.args.len != 1) return error.ArgumentError;
    const pattern = try evalStringArg(n.args[0], env, allocator, writer);
    const object = try specialObject(env, allocator, "Regexp");
    try specialIvar(object, allocator, "source", .{ .string = pattern });
    return .{ .object = object };
}

fn evalComplexConstructor(n: *const ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len < 1 or n.args.len > 2) return error.ArgumentError;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    for (args) |arg| switch (arg) {
        .integer, .float => {},
        else => return error.TypeMismatch,
    };
    const object = try specialObject(env.root(), allocator, "Complex");
    try specialIvar(object, allocator, "real", args[0]);
    try specialIvar(object, allocator, "imag", if (args.len == 2) args[1] else .{ .integer = 0 });
    return .{ .object = object };
}

fn evalRationalConstructor(n: *const ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len < 1 or n.args.len > 2) return error.ArgumentError;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const numerator = switch (args[0]) {
        .integer => |v| v,
        else => return error.TypeMismatch,
    };
    const denominator = if (args.len == 2) switch (args[1]) {
        .integer => |v| v,
        else => return error.TypeMismatch,
    } else 1;
    return rationalValue(env, allocator, numerator, denominator);
}

/// A `Rational` `numerator/denominator` in lowest terms, with the sign on
/// the numerator.
fn rationalValue(env: *Environment, allocator: std.mem.Allocator, numerator: i128, denominator: i128) EvalError!Value {
    if (denominator == 0) return error.DivisionByZero;
    var a: u128 = @abs(numerator);
    var b: u128 = @abs(denominator);
    while (b != 0) {
        const remainder = a % b;
        a = b;
        b = remainder;
    }
    const divisor: i128 = @intCast(@max(a, 1));
    const sign: i128 = if (denominator < 0) -1 else 1;
    const final_numerator = std.math.cast(i64, @divTrunc(numerator, divisor) * sign) orelse return raiseNamed(env, allocator, "RangeError", "rational out of range", null);
    const final_denominator = std.math.cast(i64, @divTrunc(denominator, divisor) * sign) orelse return raiseNamed(env, allocator, "RangeError", "rational out of range", null);
    const object = try specialObject(env.root(), allocator, "Rational");
    try specialIvar(object, allocator, "numerator", .{ .integer = final_numerator });
    try specialIvar(object, allocator, "denominator", .{ .integer = final_denominator });
    return .{ .object = object };
}

/// `object` as `numerator/denominator` when it's a `Rational`.
fn rationalOf(object: *value.Object) ?struct { numerator: i64, denominator: i64 } {
    if (!std.mem.eql(u8, object.class.name, "Rational")) return null;
    const numerator = object.ivars.get("numerator") orelse return null;
    const denominator = object.ivars.get("denominator") orelse return null;
    if (numerator != .integer or denominator != .integer) return null;
    return .{ .numerator = numerator.integer, .denominator = denominator.integer };
}

fn evalSpecialNumericClass(class_obj: *value.Class, n: *const ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (std.mem.eql(u8, class_obj.name, "Complex")) {
        if (std.mem.eql(u8, n.method, "new")) return try evalComplexConstructor(n, env, allocator, writer);
    }
    if (std.mem.eql(u8, class_obj.name, "Rational") and std.mem.eql(u8, n.method, "new"))
        return try evalRationalConstructor(n, env, allocator, writer);
    if (std.mem.eql(u8, class_obj.name, "Random")) {
        if (std.mem.eql(u8, n.method, "DEFAULT")) {
            if (n.args.len != 0) return error.ArgumentError;
            if (env.root().random_default) |object| return .{ .object = object };
            const object = try specialObject(env.root(), allocator, "Random");
            try specialIvar(object, allocator, "state", .{ .integer = 1 });
            try specialIvar(object, allocator, "seed", .{ .integer = 1 });
            env.root().random_default = object;
            return .{ .object = object };
        }
        if (std.mem.eql(u8, n.method, "new")) {
            if (n.args.len > 1) return error.ArgumentError;
            const object_value = try evalSpecialNumericClass(class_obj, &ast.CallNode{ .loc = n.loc, .receiver = null, .method = "DEFAULT", .args = &.{}, .block = null }, env, allocator, writer);
            const default_object = object_value.?.object;
            const seed = if (n.args.len == 0) (try specialGet(default_object, "state")) else (try eval(n.args[0], env, allocator, writer));
            if (seed != .integer) return error.TypeMismatch;
            const object = try specialObject(env.root(), allocator, "Random");
            try specialIvar(object, allocator, "state", seed);
            try specialIvar(object, allocator, "seed", seed);
            return .{ .object = object };
        }
        if (std.mem.eql(u8, n.method, "rand") or std.mem.eql(u8, n.method, "bytes"))
            return evalSpecialNumericObject((try evalSpecialNumericClass(class_obj, &ast.CallNode{ .loc = n.loc, .receiver = null, .method = "DEFAULT", .args = &.{}, .block = null }, env, allocator, writer)).?.object, n, env, allocator, writer);
    }
    return null;
}

fn evalSpecialNumericObject(object: *value.Object, n: *const ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (std.mem.eql(u8, object.class.name, "Random")) {
        var state = switch (try specialGet(object, "state")) {
            .integer => |v| v,
            else => return error.TypeMismatch,
        };
        if (std.mem.eql(u8, n.method, "seed")) {
            if (n.args.len != 0) return error.ArgumentError;
            return try specialGet(object, "seed");
        }
        if (std.mem.eql(u8, n.method, "rand")) {
            if (n.args.len > 1) return error.ArgumentError;
            state = state *% 1103515245 +% 12345;
            try specialIvar(object, allocator, "state", .{ .integer = state });
            if (n.args.len == 0) {
                return .{ .float = @as(f64, @floatFromInt(@as(u64, @bitCast(state)) % 1000000)) / 1000000.0 };
            }
            const limit = switch (try eval(n.args[0], env, allocator, writer)) {
                .integer => |v| v,
                else => return error.TypeMismatch,
            };
            if (limit <= 0) return error.ArgumentError;
            return .{ .integer = @intCast(@as(u64, @bitCast(state)) % @as(u64, @intCast(limit))) };
        }
        if (std.mem.eql(u8, n.method, "bytes")) {
            if (n.args.len != 1) return error.ArgumentError;
            const count = switch (try eval(n.args[0], env, allocator, writer)) {
                .integer => |v| v,
                else => return error.TypeMismatch,
            };
            if (count < 0 or count > std.math.maxInt(usize)) return error.ArgumentError;
            const bytes = allocator.alloc(u8, std.math.cast(usize, count).?) catch return error.OutOfMemory;
            for (bytes) |*byte| {
                state = state *% 1103515245 +% 12345;
                byte.* = @truncate(@as(u64, @bitCast(state)));
            }
            try specialIvar(object, allocator, "state", .{ .integer = state });
            return .{ .string = bytes };
        }
        return null;
    }
    if (std.mem.eql(u8, object.class.name, "Complex")) {
        const real = try specialGet(object, "real");
        const imag = try specialGet(object, "imag");
        const real_int = switch (real) {
            .integer => |v| v,
            else => return error.TypeMismatch,
        };
        const imag_int = switch (imag) {
            .integer => |v| v,
            else => return error.TypeMismatch,
        };
        if (n.args.len == 0 and std.mem.eql(u8, n.method, "real")) return real;
        if (n.args.len == 0 and (std.mem.eql(u8, n.method, "imag") or std.mem.eql(u8, n.method, "imaginary"))) return imag;
        if (n.args.len == 0 and std.mem.eql(u8, n.method, "to_s")) {
            if (imag_int < 0) return .{ .string = try std.fmt.allocPrint(allocator, "{d}{d}i", .{ real_int, imag_int }) };
            return .{ .string = try std.fmt.allocPrint(allocator, "{d}+{d}i", .{ real_int, imag_int }) };
        }
        if (n.args.len != 1) return error.ArgumentError;
        const rhs = try eval(n.args[0], env, allocator, writer);
        if (rhs != .object or !std.mem.eql(u8, rhs.object.class.name, "Complex")) return error.TypeMismatch;
        const rr = try specialGet(rhs.object, "real");
        const ri = try specialGet(rhs.object, "imag");
        const a = switch (real) {
            .integer => |v| v,
            else => return error.TypeMismatch,
        };
        const b = switch (imag) {
            .integer => |v| v,
            else => return error.TypeMismatch,
        };
        const c = switch (rr) {
            .integer => |v| v,
            else => return error.TypeMismatch,
        };
        const d = switch (ri) {
            .integer => |v| v,
            else => return error.TypeMismatch,
        };
        if (std.mem.eql(u8, n.method, "==")) return .{ .boolean = a == c and b == d };
        if (!std.mem.eql(u8, n.method, "+") and !std.mem.eql(u8, n.method, "-")) return error.UnknownMethod;
        const result = try evalComplexConstructorFromInts(env, allocator, if (std.mem.eql(u8, n.method, "+")) a + c else a - c, if (std.mem.eql(u8, n.method, "+")) b + d else b - d);
        return result;
    }
    if (std.mem.eql(u8, object.class.name, "Rational")) {
        const numerator = try specialGet(object, "numerator");
        const denominator = try specialGet(object, "denominator");
        const numerator_int = switch (numerator) {
            .integer => |v| v,
            else => return error.TypeMismatch,
        };
        const denominator_int = switch (denominator) {
            .integer => |v| v,
            else => return error.TypeMismatch,
        };
        if (n.args.len == 0 and std.mem.eql(u8, n.method, "numerator")) return numerator;
        if (n.args.len == 0 and std.mem.eql(u8, n.method, "denominator")) return denominator;
        if (n.args.len == 0 and std.mem.eql(u8, n.method, "to_s")) return .{ .string = try std.fmt.allocPrint(allocator, "{d}/{d}", .{ numerator_int, denominator_int }) };
        if (n.args.len == 0 and std.mem.eql(u8, n.method, "inspect")) return .{ .string = try std.fmt.allocPrint(allocator, "({d}/{d})", .{ numerator_int, denominator_int }) };
        if (n.args.len == 0 and (std.mem.eql(u8, n.method, "to_i") or std.mem.eql(u8, n.method, "truncate"))) return .{ .integer = @divTrunc(numerator_int, denominator_int) };
        if (n.args.len == 0 and std.mem.eql(u8, n.method, "to_f")) return .{ .float = @as(f64, @floatFromInt(numerator_int)) / @as(f64, @floatFromInt(denominator_int)) };
        if (n.args.len == 0 and std.mem.eql(u8, n.method, "to_r")) return .{ .object = object };
        if (n.args.len == 1 and std.mem.eql(u8, n.method, "==")) {
            const other = try eval(n.args[0], env, allocator, writer);
            return .{ .boolean = switch (other) {
                .integer => |i| denominator_int == 1 and numerator_int == i,
                .object => |o| if (rationalOf(o)) |r| r.numerator == numerator_int and r.denominator == denominator_int else false,
                else => false,
            } };
        }
        return null;
    }
    return null;
}

fn evalComplexConstructorFromInts(env: *Environment, allocator: std.mem.Allocator, real: i64, imag: i64) EvalError!Value {
    const object = try specialObject(env.root(), allocator, "Complex");
    try specialIvar(object, allocator, "real", .{ .integer = real });
    try specialIvar(object, allocator, "imag", .{ .integer = imag });
    return .{ .object = object };
}

//------------------------------------------------------------------------------
// File
//
// `File` is a lazily-created builtin pseudo-class (see `getBuiltinClass`);
// an open file is a special object whose ivars hold its path, OS handle,
// current position, and access flags. Reads and writes are positional
// against the tracked `pos`, so no buffered stream state lives outside the
// object. Path manipulation and the filesystem calls themselves live in
// `file.zig`.
//------------------------------------------------------------------------------

/// The host `std.Io` the `File` builtins run against (see `Environment.io`).
fn fileIo(env: *Environment) std.Io {
    return env.root().io orelse file.defaultIo();
}

/// Whether `class_obj` is the builtin pseudo-class `name`, compared by
/// identity so a user-defined class of the same name keeps its own dispatch.
fn isBuiltinClass(env: *Environment, class_obj: *value.Class, name: []const u8) bool {
    const builtin_class = env.root().builtin_classes.get(name) orelse return false;
    return builtin_class == class_obj;
}

/// Raise an instance of the builtin exception class `class_name`, with
/// `message` suffixed by ` - detail` when given (Ruby's `Errno` style).
pub fn raiseNamed(env: *Environment, allocator: std.mem.Allocator, class_name: []const u8, message: []const u8, detail: ?[]const u8) EvalError {
    const cls = getBuiltinClass(env.root(), allocator, class_name) catch |err| return err;
    const text = if (detail) |d|
        std.fmt.allocPrint(allocator, "{s} - {s}", .{ message, d }) catch return error.OutOfMemory
    else
        message;
    env.root().pending_exception = buildException(env, allocator, cls, text) catch |err| return err;
    env.root().current_exception = env.root().pending_exception;
    return error.RaisedException;
}

/// Raise the Ruby exception (`Errno::ENOENT`, ...) for an I/O failure on `path`.
fn fileError(env: *Environment, allocator: std.mem.Allocator, err: anyerror, path: []const u8) EvalError {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const errno = file.errnoFor(err);
    return raiseNamed(env, allocator, errno.class_name, errno.message, path);
}

fn expectArity(args: []const Value, min: usize, max: ?usize) EvalError!void {
    if (args.len < min) return error.ArgumentError;
    if (max) |limit| if (args.len > limit) return error.ArgumentError;
}

fn expectInteger(val: Value) EvalError!i64 {
    return switch (val) {
        .integer => |i| i,
        else => error.TypeMismatch,
    };
}

/// Whether `object` is an open-file object: a `File` or a `Tempfile`.
fn isFileObject(env: *Environment, object: *value.Object) bool {
    return isBuiltinClass(env, object.class, "File") or isBuiltinClass(env, object.class, "Tempfile");
}

/// A path argument: a `String`, a `Pathname`, or an open `File`/`Tempfile`
/// (its `path`, like Ruby's `to_path` conversion).
fn filePathArg(val: Value, env: *Environment) EvalError![]const u8 {
    return switch (val) {
        .string => |s| s,
        .object => |o| if (isFileObject(env, o) or isBuiltinClass(env, o.class, "Pathname"))
            switch (try specialGet(o, "path")) {
                .string => |s| s,
                else => error.TypeMismatch,
            }
        else
            error.TypeMismatch,
        else => error.TypeMismatch,
    };
}

/// `val` in `to_s` form, as written by `File.write`/`IO#write`/`IO#print`.
fn valueToS(val: Value, allocator: std.mem.Allocator) EvalError![]const u8 {
    if (val == .string) return val.string;
    var out: std.Io.Writer.Allocating = .init(allocator);
    writeValue(&out.writer, val, allocator) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// Split `contents` into lines, each keeping its trailing `"\n"`.
fn linesArray(allocator: std.mem.Allocator, contents: []const u8) EvalError!*value.Array {
    const list = array.create(allocator) catch return error.OutOfMemory;
    var start: usize = 0;
    while (start < contents.len) {
        const end = if (std.mem.indexOfScalarPos(u8, contents, start, '\n')) |i| i + 1 else contents.len;
        list.append(allocator, .{ .string = contents[start..end] }) catch return error.OutOfMemory;
        start = end;
    }
    return list;
}

/// Append `val` to `out` the way `puts` writes it: arrays one element per
/// line, and a newline after anything that doesn't already end in one.
fn appendPutsLine(out: *std.ArrayList(u8), val: Value, allocator: std.mem.Allocator) EvalError!void {
    if (val == .array) {
        if (val.array.items.len == 0) out.append(allocator, '\n') catch return error.OutOfMemory;
        for (val.array.items) |item| try appendPutsLine(out, item, allocator);
        return;
    }
    const s = try valueToS(val, allocator);
    out.appendSlice(allocator, s) catch return error.OutOfMemory;
    if (s.len == 0 or s[s.len - 1] != '\n') out.append(allocator, '\n') catch return error.OutOfMemory;
}

/// The `mode:` option of `File.write(path, data, {mode: "a"})`.
fn fileWriteAppends(options: Value, allocator: std.mem.Allocator) EvalError!bool {
    const table = switch (options) {
        .hash => |h| h,
        else => return error.TypeMismatch,
    };
    const mode_val = (hash.get(table, allocator, .{ .symbol = "mode" }) catch return error.OutOfMemory) orelse return false;
    const mode = switch (mode_val) {
        .string => |s| s,
        else => return error.TypeMismatch,
    };
    const parsed = file.parseMode(mode) catch return error.ArgumentError;
    return parsed.append;
}

/// Collect `File.join`'s arguments, flattening nested arrays.
fn collectJoinParts(parts: *std.ArrayList([]const u8), val: Value, allocator: std.mem.Allocator) EvalError!void {
    switch (val) {
        .string => |s| parts.append(allocator, s) catch return error.OutOfMemory,
        .array => |list| for (list.items) |item| try collectJoinParts(parts, item, allocator),
        else => return error.TypeMismatch,
    }
}

fn fileStatObject(env: *Environment, allocator: std.mem.Allocator, s: file.Stat) EvalError!Value {
    const object = try specialObject(env.root(), allocator, "File::Stat");
    try specialIvar(object, allocator, "size", .{ .integer = @intCast(s.size) });
    try specialIvar(object, allocator, "mode", .{ .integer = file.modeBits(s) });
    try specialIvar(object, allocator, "ftype", .{ .string = file.ftypeName(s.kind) });
    try specialIvar(object, allocator, "mtime", .{ .integer = file.epochSeconds(s.mtime) });
    try specialIvar(object, allocator, "atime", .{ .integer = file.epochSeconds(s.atime orelse s.mtime) });
    try specialIvar(object, allocator, "ctime", .{ .integer = file.epochSeconds(s.ctime) });
    try specialIvar(object, allocator, "ino", .{ .integer = @bitCast(@as(u64, s.inode)) });
    try specialIvar(object, allocator, "nlink", .{ .integer = @intCast(s.nlink) });
    return .{ .object = object };
}

/// Open `path` in Ruby open-mode `mode` as a new `File` object.
fn openFileObject(env: *Environment, allocator: std.mem.Allocator, path: []const u8, mode: []const u8) EvalError!*value.Object {
    const parsed = file.parseMode(mode) catch return raiseNamed(env, allocator, "ArgumentError", "invalid access mode", mode);
    const handle = file.open(fileIo(env), path, parsed) catch |err| return fileError(env, allocator, err, path);
    const object = try specialObject(env.root(), allocator, "File");
    try setFileObjectHandle(object, allocator, path, handle, parsed);
    return object;
}

/// Point the open-file object `object` (a `File` or `Tempfile`) at a newly
/// opened `handle`, positioned at the start.
fn setFileObjectHandle(object: *value.Object, allocator: std.mem.Allocator, path: []const u8, handle: std.Io.File, parsed: file.OpenMode) EvalError!void {
    try specialIvar(object, allocator, "path", .{ .string = path });
    try specialIvar(object, allocator, "fd", .{ .integer = handle.handle });
    try specialIvar(object, allocator, "pos", .{ .integer = 0 });
    try specialIvar(object, allocator, "readable", .{ .boolean = parsed.read });
    try specialIvar(object, allocator, "writable", .{ .boolean = parsed.write });
    try specialIvar(object, allocator, "append", .{ .boolean = parsed.append });
    try specialIvar(object, allocator, "closed", .{ .boolean = false });
}

/// Write `bytes` at the file's position (or its end, in append mode) and
/// advance the position past them.
fn fileWrite(object: *value.Object, bytes: []const u8, env: *Environment, allocator: std.mem.Allocator) EvalError!void {
    if ((try specialGet(object, "closed")).boolean) return raiseNamed(env, allocator, "IOError", "closed stream", null);
    if (!(try specialGet(object, "writable")).boolean) return raiseNamed(env, allocator, "IOError", "not opened for writing", null);
    const io = fileIo(env);
    const path = (try specialGet(object, "path")).string;
    const handle = file.fromHandle((try specialGet(object, "fd")).integer);
    // Append mode always writes at the end, wherever reads left `pos`.
    const offset: u64 = if ((try specialGet(object, "append")).boolean)
        handle.length(io) catch |err| return fileError(env, allocator, err, path)
    else
        @intCast((try specialGet(object, "pos")).integer);
    handle.writePositionalAll(io, bytes, offset) catch |err| return fileError(env, allocator, err, path);
    try specialIvar(object, allocator, "pos", .{ .integer = @intCast(offset + bytes.len) });
}

fn closeFileObject(env: *Environment, allocator: std.mem.Allocator, object: *value.Object) EvalError!void {
    if ((try specialGet(object, "closed")).boolean) return;
    file.fromHandle((try specialGet(object, "fd")).integer).close(fileIo(env));
    try specialIvar(object, allocator, "closed", .{ .boolean = true });
}

const FileClassMethod = enum {
    new,
    open,
    read,
    binread,
    readlines,
    foreach,
    write,
    binwrite,
    @"exist?",
    @"exists?",
    @"file?",
    @"directory?",
    @"symlink?",
    @"readable?",
    @"writable?",
    @"executable?",
    @"zero?",
    @"empty?",
    size,
    @"size?",
    stat,
    lstat,
    mtime,
    atime,
    ctime,
    ftype,
    rename,
    delete,
    unlink,
    truncate,
    chmod,
    chown,
    symlink,
    link,
    readlink,
    realpath,
    expand_path,
    absolute_path,
    @"absolute_path?",
    basename,
    dirname,
    extname,
    split,
    join,
    SEPARATOR,
    Separator,
    ALT_SEPARATOR,
    PATH_SEPARATOR,
    FNM_DOTMATCH,
};

/// Dispatch a `File` class method (`File.read`, `File.exist?`, ...). Returns
/// `null` for any other name, so introspection (`File.name`,
/// `File.superclass`, ...) falls through to the generic class builtins.
fn evalFileClassCall(n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(FileClassMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    return try fileClassCall(method, args, block, env, allocator, writer);
}

/// `File` class method `method` on already-evaluated `args` (shared with
/// `FileTest` and `Pathname`, which delegate here).
fn fileClassCall(method: FileClassMethod, args: []const Value, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const io = fileIo(env);

    switch (method) {
        .SEPARATOR, .Separator, .ALT_SEPARATOR, .PATH_SEPARATOR, .FNM_DOTMATCH => {
            try expectArity(args, 0, 0);
            return switch (method) {
                .FNM_DOTMATCH => .{ .integer = fnm_dotmatch },
                .ALT_SEPARATOR => .{ .nil = {} },
                .PATH_SEPARATOR => .{ .string = file.path_separator },
                else => .{ .string = file.separator },
            };
        },
        .new, .open => {
            try expectArity(args, 1, 3);
            const path = try filePathArg(args[0], env);
            const mode: []const u8 = if (args.len >= 2) switch (args[1]) {
                .string => |s| s,
                .nil => "r",
                else => return error.TypeMismatch,
            } else "r";
            const object = try openFileObject(env, allocator, path, mode);
            const b = block orelse return .{ .object = object };
            if (method == .new) return .{ .object = object };
            // `File.open(path) { |f| ... }` closes the file once the block
            // finishes (however it exits) and returns the block's value.
            defer closeFileObject(env, allocator, object) catch {};
            return try invokeClosureValues(b, &.{.{ .object = object }}, allocator, writer);
        },
        .read, .binread, .readlines, .foreach => {
            try expectArity(args, 1, 1);
            const path = try filePathArg(args[0], env);
            const contents = file.readFile(io, allocator, path) catch |err| return fileError(env, allocator, err, path);
            if (method == .read or method == .binread) return .{ .string = contents };
            const lines = try linesArray(allocator, contents);
            if (method == .readlines) return .{ .array = lines };
            const b = block orelse return error.NoBlockGiven;
            for (lines.items) |line| _ = try invokeClosureValues(b, &.{line}, allocator, writer);
            return .{ .nil = {} };
        },
        .write, .binwrite => {
            try expectArity(args, 2, 3);
            const path = try filePathArg(args[0], env);
            const data = try valueToS(args[1], allocator);
            const append = if (args.len == 3) try fileWriteAppends(args[2], allocator) else false;
            const written = file.writeFile(io, path, data, append) catch |err| return fileError(env, allocator, err, path);
            return .{ .integer = @intCast(written) };
        },
        .@"exist?", .@"exists?", .@"file?", .@"directory?", .@"symlink?" => {
            try expectArity(args, 1, 1);
            const path = try filePathArg(args[0], env);
            const kind = file.kindOf(io, path, method != .@"symlink?");
            return .{ .boolean = switch (method) {
                .@"file?" => kind == .file,
                .@"directory?" => kind == .directory,
                .@"symlink?" => kind == .sym_link,
                else => kind != null,
            } };
        },
        .@"readable?", .@"writable?", .@"executable?" => {
            try expectArity(args, 1, 1);
            const path = try filePathArg(args[0], env);
            const access: file.Access = switch (method) {
                .@"readable?" => .read,
                .@"writable?" => .write,
                else => .execute,
            };
            return .{ .boolean = file.accessible(io, path, access) };
        },
        .@"zero?", .@"empty?", .@"size?" => {
            try expectArity(args, 1, 1);
            const path = try filePathArg(args[0], env);
            const s = file.stat(io, path) catch return if (method == .@"size?") .{ .nil = {} } else .{ .boolean = false };
            if (method != .@"size?") return .{ .boolean = s.size == 0 };
            return if (s.size == 0) .{ .nil = {} } else .{ .integer = @intCast(s.size) };
        },
        .size, .stat, .lstat, .mtime, .atime, .ctime, .ftype => {
            try expectArity(args, 1, 1);
            const path = try filePathArg(args[0], env);
            // `lstat` and `ftype` describe a symlink itself, not its target.
            const s = (if (method == .lstat or method == .ftype) file.lstat(io, path) else file.stat(io, path)) catch |err|
                return fileError(env, allocator, err, path);
            return switch (method) {
                .size => .{ .integer = @intCast(s.size) },
                .mtime => .{ .integer = file.epochSeconds(s.mtime) },
                .atime => .{ .integer = file.epochSeconds(s.atime orelse s.mtime) },
                .ctime => .{ .integer = file.epochSeconds(s.ctime) },
                .ftype => .{ .string = file.ftypeName(s.kind) },
                else => try fileStatObject(env, allocator, s),
            };
        },
        .rename, .symlink, .link => {
            try expectArity(args, 2, 2);
            const from = try filePathArg(args[0], env);
            const to = try filePathArg(args[1], env);
            const result = switch (method) {
                .rename => file.rename(io, from, to),
                .symlink => file.symlink(io, from, to),
                else => file.link(io, from, to),
            };
            result catch |err| return fileError(env, allocator, err, from);
            return .{ .integer = 0 };
        },
        .delete, .unlink => {
            try expectArity(args, 1, null);
            for (args) |arg| {
                const path = try filePathArg(arg, env);
                file.delete(io, path) catch |err| return fileError(env, allocator, err, path);
            }
            return .{ .integer = @intCast(args.len) };
        },
        .truncate => {
            try expectArity(args, 2, 2);
            const path = try filePathArg(args[0], env);
            const length = try expectInteger(args[1]);
            if (length < 0) return raiseNamed(env, allocator, "Errno::EINVAL", "Invalid argument", path);
            file.truncate(io, path, @intCast(length)) catch |err| return fileError(env, allocator, err, path);
            return .{ .integer = 0 };
        },
        .chmod => {
            try expectArity(args, 1, null);
            const mode = try expectInteger(args[0]);
            if (mode < 0 or mode > 0o7777) return error.ArgumentError;
            for (args[1..]) |arg| {
                const path = try filePathArg(arg, env);
                file.chmod(io, path, @intCast(mode)) catch |err| return fileError(env, allocator, err, path);
            }
            return .{ .integer = @intCast(args.len - 1) };
        },
        .chown => {
            try expectArity(args, 2, null);
            // `nil` or `-1` leaves the owner/group unchanged.
            var ids: [2]?u32 = undefined;
            for (args[0..2], &ids) |arg, *id| id.* = switch (arg) {
                .nil => null,
                .integer => |i| if (i == -1) null else std.math.cast(u32, i) orelse return error.ArgumentError,
                else => return error.TypeMismatch,
            };
            for (args[2..]) |arg| {
                const path = try filePathArg(arg, env);
                file.chown(io, path, ids[0], ids[1]) catch |err| return fileError(env, allocator, err, path);
            }
            return .{ .integer = @intCast(args.len - 2) };
        },
        .readlink, .realpath => {
            try expectArity(args, 1, 1);
            const path = try filePathArg(args[0], env);
            const result = (if (method == .readlink) file.readLink(io, allocator, path) else file.realPath(io, allocator, path)) catch |err|
                return fileError(env, allocator, err, path);
            return .{ .string = result };
        },
        .expand_path, .absolute_path => {
            try expectArity(args, 1, 2);
            const path = try filePathArg(args[0], env);
            const dir: ?[]const u8 = if (args.len == 2 and args[1] != .nil) try filePathArg(args[1], env) else null;
            const cwd = file.currentPath(io, allocator) catch |err| return fileError(env, allocator, err, ".");
            if (method == .absolute_path) {
                return .{ .string = file.absolutePath(allocator, path, dir, cwd) catch return error.OutOfMemory };
            }
            const expanded = file.expandPath(allocator, path, dir, cwd, env.root().home_dir) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.NoHomeDirectory => raiseNamed(env, allocator, "ArgumentError", "couldn't find HOME environment -- expanding", path),
            };
            return .{ .string = expanded };
        },
        .@"absolute_path?" => {
            try expectArity(args, 1, 1);
            return .{ .boolean = file.isAbsolute(try filePathArg(args[0], env)) };
        },
        .basename => {
            try expectArity(args, 1, 2);
            const suffix: ?[]const u8 = if (args.len == 2) switch (args[1]) {
                .string => |s| s,
                else => return error.TypeMismatch,
            } else null;
            return .{ .string = file.basename(try filePathArg(args[0], env), suffix) };
        },
        .dirname, .extname, .split => {
            try expectArity(args, 1, 1);
            const path = try filePathArg(args[0], env);
            if (method == .dirname) return .{ .string = file.dirname(path) };
            if (method == .extname) return .{ .string = file.extname(path) };
            const pair = array.create(allocator) catch return error.OutOfMemory;
            pair.append(allocator, .{ .string = file.dirname(path) }) catch return error.OutOfMemory;
            pair.append(allocator, .{ .string = file.basename(path, null) }) catch return error.OutOfMemory;
            return .{ .array = pair };
        },
        .join => {
            var parts: std.ArrayList([]const u8) = .empty;
            defer parts.deinit(allocator);
            for (args) |arg| try collectJoinParts(&parts, arg, allocator);
            return .{ .string = file.join(allocator, parts.items) catch return error.OutOfMemory };
        },
    }
}

const FileMethod = enum {
    path,
    to_path,
    inspect,
    close,
    @"closed?",
    read,
    write,
    print,
    puts,
    @"<<",
    gets,
    readline,
    readlines,
    each_line,
    each,
    rewind,
    pos,
    tell,
    @"pos=",
    seek,
    @"eof?",
    eof,
    size,
    mtime,
    atime,
    ctime,
    stat,
    flush,
    fsync,
    truncate,
    chmod,
    fileno,
};

/// Read the line starting at byte `offset` (keeping its `"\n"`), or `null`
/// at end of file. Reads in small chunks so a `gets` loop doesn't reread
/// the rest of the file on every call.
fn readLineAt(handle: std.Io.File, io: std.Io, offset: u64, allocator: std.mem.Allocator) !?[]const u8 {
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(allocator);
    var chunk: [256]u8 = undefined;
    var at = offset;
    while (true) {
        const n = try handle.readPositionalAll(io, &chunk, at);
        if (std.mem.indexOfScalar(u8, chunk[0..n], '\n')) |i| {
            try line.appendSlice(allocator, chunk[0 .. i + 1]);
            break;
        }
        try line.appendSlice(allocator, chunk[0..n]);
        if (n < chunk.len) break;
        at += n;
    }
    if (line.items.len == 0) return null;
    return try line.toOwnedSlice(allocator);
}

/// Dispatch an `IO` instance method on an open `File` object. Returns `null`
/// for any other name so generic object builtins (`class`, `is_a?`, ...)
/// still apply.
fn evalFileObjectCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(FileMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const io = fileIo(env);
    const path = (try specialGet(object, "path")).string;
    const closed = (try specialGet(object, "closed")).boolean;

    // Methods that remain valid on a closed file.
    switch (method) {
        .path, .to_path => {
            try expectArity(args, 0, 0);
            return .{ .string = path };
        },
        .@"closed?" => {
            try expectArity(args, 0, 0);
            return .{ .boolean = closed };
        },
        .close => {
            try expectArity(args, 0, 0);
            try closeFileObject(env, allocator, object);
            return .{ .nil = {} };
        },
        .inspect => {
            try expectArity(args, 0, 0);
            const suffix = if (closed) " (closed)" else "";
            return .{ .string = std.fmt.allocPrint(allocator, "#<File:{s}{s}>", .{ path, suffix }) catch return error.OutOfMemory };
        },
        else => {},
    }
    if (closed) return raiseNamed(env, allocator, "IOError", "closed stream", null);

    const handle = file.fromHandle((try specialGet(object, "fd")).integer);
    const pos: u64 = @intCast((try specialGet(object, "pos")).integer);
    const readable = (try specialGet(object, "readable")).boolean;
    const writable = (try specialGet(object, "writable")).boolean;

    switch (method) {
        .read, .gets, .readline, .readlines, .each_line, .each, .@"eof?", .eof => {
            if (!readable) return raiseNamed(env, allocator, "IOError", "not opened for reading", null);
        },
        else => {},
    }

    switch (method) {
        .path, .to_path, .@"closed?", .close, .inspect => unreachable,
        .read => {
            try expectArity(args, 0, 1);
            const limit: ?u64 = if (args.len == 1 and args[0] != .nil) blk: {
                const l = try expectInteger(args[0]);
                if (l < 0) return error.ArgumentError;
                break :blk @intCast(l);
            } else null;
            const length = handle.length(io) catch |err| return fileError(env, allocator, err, path);
            const remaining = length -| pos;
            // `read(n)` at end of file is `nil`; a bare `read` is `""`.
            if (limit) |l| if (l > 0 and remaining == 0) return .{ .nil = {} };
            const want: usize = @intCast(if (limit) |l| @min(l, remaining) else remaining);
            const buf = allocator.alloc(u8, want) catch return error.OutOfMemory;
            const got = handle.readPositionalAll(io, buf, pos) catch |err| return fileError(env, allocator, err, path);
            try specialIvar(object, allocator, "pos", .{ .integer = @intCast(pos + got) });
            return .{ .string = buf[0..got] };
        },
        .write, .print, .puts, .@"<<" => {
            if (method == .@"<<") try expectArity(args, 1, 1);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(allocator);
            if (method == .puts) {
                if (args.len == 0) out.append(allocator, '\n') catch return error.OutOfMemory;
                for (args) |arg| try appendPutsLine(&out, arg, allocator);
            } else {
                for (args) |arg| out.appendSlice(allocator, try valueToS(arg, allocator)) catch return error.OutOfMemory;
            }
            try fileWrite(object, out.items, env, allocator);
            return switch (method) {
                .write => .{ .integer = @intCast(out.items.len) },
                .@"<<" => .{ .object = object },
                else => .{ .nil = {} },
            };
        },
        .gets, .readline => {
            try expectArity(args, 0, 0);
            const line = readLineAt(handle, io, pos, allocator) catch |err| return fileError(env, allocator, err, path);
            const l = line orelse return if (method == .gets) .{ .nil = {} } else raiseNamed(env, allocator, "EOFError", "end of file reached", null);
            try specialIvar(object, allocator, "pos", .{ .integer = @intCast(pos + l.len) });
            return .{ .string = l };
        },
        .readlines, .each_line, .each => {
            try expectArity(args, 0, 0);
            const b = if (method == .readlines) null else block orelse return error.NoBlockGiven;
            const lines = array.create(allocator) catch return error.OutOfMemory;
            var at = pos;
            while (readLineAt(handle, io, at, allocator) catch |err| return fileError(env, allocator, err, path)) |line| {
                at += line.len;
                try specialIvar(object, allocator, "pos", .{ .integer = @intCast(at) });
                if (b) |closure| {
                    _ = try invokeClosureValues(closure, &.{.{ .string = line }}, allocator, writer);
                } else {
                    lines.append(allocator, .{ .string = line }) catch return error.OutOfMemory;
                }
            }
            return if (b == null) .{ .array = lines } else .{ .object = object };
        },
        .rewind => {
            try expectArity(args, 0, 0);
            try specialIvar(object, allocator, "pos", .{ .integer = 0 });
            return .{ .integer = 0 };
        },
        .pos, .tell => {
            try expectArity(args, 0, 0);
            return .{ .integer = @intCast(pos) };
        },
        .@"pos=", .seek => {
            try expectArity(args, 1, if (method == .seek) 2 else 1);
            const offset = try expectInteger(args[0]);
            // `seek`'s whence: `IO::SEEK_SET`/`:SET` (0, default),
            // `IO::SEEK_CUR`/`:CUR` (1), or `IO::SEEK_END`/`:END` (2).
            const whence: i64 = if (args.len == 2) switch (args[1]) {
                .integer => |i| i,
                .symbol => |s| if (std.mem.eql(u8, s, "SET")) 0 else if (std.mem.eql(u8, s, "CUR")) 1 else if (std.mem.eql(u8, s, "END")) 2 else return error.ArgumentError,
                else => return error.TypeMismatch,
            } else 0;
            const base: i64 = switch (whence) {
                0 => 0,
                1 => @intCast(pos),
                2 => @intCast(handle.length(io) catch |err| return fileError(env, allocator, err, path)),
                else => return error.ArgumentError,
            };
            const target = base + offset;
            if (target < 0) return raiseNamed(env, allocator, "Errno::EINVAL", "Invalid argument", path);
            try specialIvar(object, allocator, "pos", .{ .integer = target });
            return if (method == .seek) .{ .integer = 0 } else args[0];
        },
        .@"eof?", .eof => {
            try expectArity(args, 0, 0);
            const length = handle.length(io) catch |err| return fileError(env, allocator, err, path);
            return .{ .boolean = pos >= length };
        },
        .size => {
            try expectArity(args, 0, 0);
            const length = handle.length(io) catch |err| return fileError(env, allocator, err, path);
            return .{ .integer = @intCast(length) };
        },
        .mtime, .atime, .ctime, .stat => {
            try expectArity(args, 0, 0);
            const s = handle.stat(io) catch |err| return fileError(env, allocator, err, path);
            return switch (method) {
                .mtime => .{ .integer = file.epochSeconds(s.mtime) },
                .atime => .{ .integer = file.epochSeconds(s.atime orelse s.mtime) },
                .ctime => .{ .integer = file.epochSeconds(s.ctime) },
                else => try fileStatObject(env, allocator, s),
            };
        },
        .flush => {
            // Writes go straight to the OS; there is no userspace buffer.
            try expectArity(args, 0, 0);
            return .{ .object = object };
        },
        .fsync => {
            try expectArity(args, 0, 0);
            handle.sync(io) catch |err| return fileError(env, allocator, err, path);
            return .{ .integer = 0 };
        },
        .truncate => {
            try expectArity(args, 1, 1);
            const length = try expectInteger(args[0]);
            if (length < 0) return raiseNamed(env, allocator, "Errno::EINVAL", "Invalid argument", path);
            if (!writable) return raiseNamed(env, allocator, "IOError", "not opened for writing", null);
            handle.setLength(io, @intCast(length)) catch |err| return fileError(env, allocator, err, path);
            return .{ .integer = 0 };
        },
        .chmod => {
            try expectArity(args, 1, 1);
            const mode = try expectInteger(args[0]);
            if (mode < 0 or mode > 0o7777) return error.ArgumentError;
            handle.setPermissions(io, .fromMode(@intCast(mode))) catch |err| return fileError(env, allocator, err, path);
            return .{ .integer = 0 };
        },
        .fileno => {
            try expectArity(args, 0, 0);
            return try specialGet(object, "fd");
        },
    }
}

const FileStatMethod = enum { size, mode, ftype, mtime, atime, ctime, ino, nlink, @"file?", @"directory?", @"symlink?", @"zero?", @"size?" };

/// Dispatch a `File::Stat` accessor or predicate on a snapshot built by
/// `fileStatObject`.
fn evalFileStatCall(object: *value.Object, n: *ast.CallNode) EvalError!?Value {
    const method = std.meta.stringToEnum(FileStatMethod, n.method) orelse return null;
    if (n.args.len != 0) return error.ArgumentError;
    const ftype = (try specialGet(object, "ftype")).string;
    const size = try specialGet(object, "size");
    return switch (method) {
        .@"file?" => .{ .boolean = std.mem.eql(u8, ftype, "file") },
        .@"directory?" => .{ .boolean = std.mem.eql(u8, ftype, "directory") },
        .@"symlink?" => .{ .boolean = std.mem.eql(u8, ftype, "link") },
        .@"zero?" => .{ .boolean = size.integer == 0 },
        .@"size?" => if (size.integer == 0) .{ .nil = {} } else size,
        else => try specialGet(object, @tagName(method)),
    };
}

/// Dispatch a method on a `File`, `File::Stat`, `Tempfile`, or `Pathname`
/// object; `null` for any other object or method name.
fn evalFileLikeObjectCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (isBuiltinClass(env, object.class, "File")) return evalFileObjectCall(object, n, block, env, allocator, writer);
    if (isBuiltinClass(env, object.class, "File::Stat")) return evalFileStatCall(object, n);
    if (isBuiltinClass(env, object.class, "Tempfile")) return evalTempfileCall(object, n, block, env, allocator, writer);
    if (isBuiltinClass(env, object.class, "Pathname")) return evalPathnameCall(object, n, block, env, allocator, writer);
    return null;
}

//------------------------------------------------------------------------------
// Dir, FileTest, FileUtils, Pathname, and Tempfile
//
// More lazily-created builtin pseudo-classes alongside `File` (see
// `getBuiltinClass`): `Dir` and the `FileTest`/`FileUtils` modules only
// have class methods; a `Pathname` is a special object holding its `path`
// string; a `Tempfile` is an open-file object with the same ivars as a
// `File` (so it shares `evalFileObjectCall`) that can also delete itself.
// Globbing and tree operations live in `dir.zig`.
//------------------------------------------------------------------------------

/// `File::FNM_DOTMATCH`, the one `Dir.glob` flag honored: let wildcards
/// match hidden (dot) files.
const fnm_dotmatch: i64 = 4;

/// Dispatch a class method on one of the builtin file-system classes
/// (`File`, `Dir`, `FileTest`, `FileUtils`, `Pathname`, `Tempfile`); `null`
/// for any other class or method name.
fn evalFileLikeClassCall(class_obj: *value.Class, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (isBuiltinClass(env, class_obj, "File")) return evalFileClassCall(n, block, env, allocator, writer);
    if (isBuiltinClass(env, class_obj, "Dir")) return evalDirClassCall(n, block, env, allocator, writer);
    if (isBuiltinClass(env, class_obj, "FileTest")) return evalFileTestCall(n, env, allocator, writer);
    if (isBuiltinClass(env, class_obj, "FileUtils")) return evalFileUtilsCall(n, block, env, allocator, writer);
    if (isBuiltinClass(env, class_obj, "Pathname")) return evalPathnameClassCall(n, block, env, allocator, writer);
    if (isBuiltinClass(env, class_obj, "Tempfile")) return evalTempfileClassCall(n, block, env, allocator, writer);
    return null;
}

fn stringArrayValue(allocator: std.mem.Allocator, items: []const []const u8) EvalError!Value {
    const list = array.create(allocator) catch return error.OutOfMemory;
    for (items) |item| list.append(allocator, .{ .string = item }) catch return error.OutOfMemory;
    return .{ .array = list };
}

fn currentDirPath(env: *Environment, allocator: std.mem.Allocator) EvalError![]const u8 {
    return file.currentPath(fileIo(env), allocator) catch |err| fileError(env, allocator, err, ".");
}

/// `Dir.tmpdir`: `$TMPDIR` when the embedder provided it, else `/tmp`.
fn tmpDir(env: *Environment) []const u8 {
    return env.root().tmp_dir orelse "/tmp";
}

fn homeDir(env: *Environment, allocator: std.mem.Allocator) EvalError![]const u8 {
    return env.root().home_dir orelse raiseNamed(env, allocator, "ArgumentError", "couldn't find HOME environment", null);
}

/// A permission-bits argument (`0755`).
fn modeArg(val: Value) EvalError!u32 {
    const mode = try expectInteger(val);
    if (mode < 0 or mode > 0o7777) return error.ArgumentError;
    return @intCast(mode);
}

/// The `(prefix, suffix)` of a temporary name from `Tempfile.new`'s or
/// `Dir.mktmpdir`'s first argument: `nil` (use `default_prefix`), a prefix
/// string, or a `[prefix, suffix]` array.
fn tempNameParts(val: Value, default_prefix: []const u8) EvalError!struct { []const u8, []const u8 } {
    return switch (val) {
        .nil => .{ default_prefix, "" },
        .string => |s| .{ s, "" },
        .array => |list| blk: {
            if (list.items.len != 2 or list.items[0] != .string or list.items[1] != .string) return error.ArgumentError;
            break :blk .{ list.items[0].string, list.items[1].string };
        },
        else => error.TypeMismatch,
    };
}

/// Change directory to `path`. With a block, run it there (passing `path`)
/// and change back afterward however it exits, returning its value
/// (`Dir.chdir`/`FileUtils.cd`); without one, return `0`.
fn chdirCall(path: []const u8, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const io = fileIo(env);
    const b = block orelse {
        dirs.changeDir(io, path) catch |err| return fileError(env, allocator, err, path);
        return .{ .integer = 0 };
    };
    const saved = try currentDirPath(env, allocator);
    dirs.changeDir(io, path) catch |err| return fileError(env, allocator, err, path);
    defer dirs.changeDir(io, saved) catch {};
    return invokeClosureValues(b, &.{.{ .string = path }}, allocator, writer);
}

/// Append the paths matching the glob `pattern` (a string, a `Pathname`, or
/// an array of either) to `list`.
fn appendGlobMatches(list: *value.Array, pattern: Value, options: dirs.MatchOptions, env: *Environment, allocator: std.mem.Allocator) EvalError!void {
    if (pattern == .array) {
        for (pattern.array.items) |item| try appendGlobMatches(list, item, options, env, allocator);
        return;
    }
    const text = try filePathArg(pattern, env);
    const matches = dirs.glob(fileIo(env), allocator, text, options) catch |err| return fileError(env, allocator, err, text);
    for (matches) |match| list.append(allocator, .{ .string = match }) catch return error.OutOfMemory;
}

fn globOptions(flags: ?Value) EvalError!dirs.MatchOptions {
    const f = flags orelse return .{};
    return .{ .dotmatch = (try expectInteger(f)) & fnm_dotmatch != 0 };
}

const DirClassMethod = enum {
    pwd,
    getwd,
    chdir,
    home,
    tmpdir,
    entries,
    children,
    each_child,
    foreach,
    glob,
    @"[]",
    mkdir,
    rmdir,
    delete,
    unlink,
    @"exist?",
    @"empty?",
    mktmpdir,
};

/// Dispatch a `Dir` class method; `null` for any other name.
fn evalDirClassCall(n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(DirClassMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const io = fileIo(env);

    switch (method) {
        .pwd, .getwd => {
            try expectArity(args, 0, 0);
            return .{ .string = try currentDirPath(env, allocator) };
        },
        .home => {
            try expectArity(args, 0, 0);
            return .{ .string = try homeDir(env, allocator) };
        },
        .tmpdir => {
            try expectArity(args, 0, 0);
            return .{ .string = tmpDir(env) };
        },
        .chdir => {
            try expectArity(args, 0, 1);
            const path = if (args.len == 1) try filePathArg(args[0], env) else try homeDir(env, allocator);
            return try chdirCall(path, block, env, allocator, writer);
        },
        .entries, .children, .each_child, .foreach => {
            try expectArity(args, 1, 1);
            const path = try filePathArg(args[0], env);
            // `entries`/`foreach` include `.` and `..`; `children`/`each_child` don't.
            const with_dots = method == .entries or method == .foreach;
            const names = (if (with_dots) dirs.entries(io, allocator, path) else dirs.children(io, allocator, path)) catch |err|
                return fileError(env, allocator, err, path);
            if (method == .entries or method == .children) return try stringArrayValue(allocator, names);
            const b = block orelse return error.NoBlockGiven;
            for (names) |name| _ = try invokeClosureValues(b, &.{.{ .string = name }}, allocator, writer);
            return .{ .nil = {} };
        },
        .glob, .@"[]" => {
            try expectArity(args, 1, if (method == .glob) 2 else null);
            // `Dir.glob(pattern, flags)` takes one pattern (or array);
            // `Dir[*patterns]` takes any number.
            const patterns = if (method == .glob) args[0..1] else args;
            const options = try globOptions(if (method == .glob and args.len == 2) args[1] else null);
            const list = array.create(allocator) catch return error.OutOfMemory;
            for (patterns) |pattern| try appendGlobMatches(list, pattern, options, env, allocator);
            const b = (if (method == .glob) block else null) orelse return .{ .array = list };
            for (list.items) |path| _ = try invokeClosureValues(b, &.{path}, allocator, writer);
            return .{ .nil = {} };
        },
        .mkdir => {
            try expectArity(args, 1, 2);
            const path = try filePathArg(args[0], env);
            const mode: ?u32 = if (args.len == 2) try modeArg(args[1]) else null;
            dirs.makeDir(io, path, mode) catch |err| return fileError(env, allocator, err, path);
            return .{ .integer = 0 };
        },
        .rmdir, .delete, .unlink => {
            try expectArity(args, 1, 1);
            const path = try filePathArg(args[0], env);
            dirs.removeDir(io, path) catch |err| return fileError(env, allocator, err, path);
            return .{ .integer = 0 };
        },
        .@"exist?" => {
            try expectArity(args, 1, 1);
            return .{ .boolean = file.kindOf(io, try filePathArg(args[0], env), true) == .directory };
        },
        .@"empty?" => {
            try expectArity(args, 1, 1);
            return .{ .boolean = dirs.isEmpty(io, try filePathArg(args[0], env)) catch false };
        },
        .mktmpdir => {
            try expectArity(args, 0, 2);
            const prefix, const suffix = try tempNameParts(if (args.len >= 1) args[0] else .{ .nil = {} }, "d");
            const parent = if (args.len == 2 and args[1] != .nil) try filePathArg(args[1], env) else tmpDir(env);
            const path = dirs.createTempDir(io, allocator, parent, prefix, suffix) catch |err| return fileError(env, allocator, err, parent);
            // With a block, the directory and everything in it is removed
            // once the block finishes.
            const b = block orelse return .{ .string = path };
            defer dirs.removeTree(io, path) catch {};
            return try invokeClosureValues(b, &.{.{ .string = path }}, allocator, writer);
        },
    }
}

const FileTestMethod = enum {
    @"exist?",
    @"file?",
    @"directory?",
    @"symlink?",
    @"readable?",
    @"writable?",
    @"executable?",
    @"zero?",
    @"empty?",
    size,
    @"size?",
};

/// Dispatch a `FileTest` module function: each is the `File` class method
/// of the same name.
fn evalFileTestCall(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(FileTestMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const file_method = std.meta.stringToEnum(FileClassMethod, @tagName(method)).?;
    return try fileClassCall(file_method, args, null, env, allocator, writer);
}

const FileUtilsMethod = enum {
    pwd,
    cd,
    chdir,
    mkdir,
    mkdir_p,
    makedirs,
    mkpath,
    rmdir,
    rm,
    remove,
    rm_f,
    safe_unlink,
    rm_r,
    rm_rf,
    rmtree,
    remove_dir,
    remove_entry,
    touch,
    cp,
    copy,
    cp_r,
    mv,
    move,
    ln,
    link,
    ln_s,
    symlink,
    ln_sf,
    copy_file,
    compare_file,
    @"identical?",
    cmp,
};

/// The options hash some `FileUtils` methods take last (`{force: true}`,
/// `{mode: 0700}`); other keys (`verbose:`, `noop:`, ...) are ignored.
const FileUtilsOptions = struct {
    force: bool = false,
    mode: ?u32 = null,
};

/// Split a trailing options hash off `args`.
fn fileUtilsOptions(args: []const Value, allocator: std.mem.Allocator) EvalError!struct { []const Value, FileUtilsOptions } {
    if (args.len == 0 or args[args.len - 1] != .hash) return .{ args, .{} };
    const table = args[args.len - 1].hash;
    var options: FileUtilsOptions = .{};
    if (hash.get(table, allocator, .{ .symbol = "force" }) catch return error.OutOfMemory) |force| options.force = force.isTruthy();
    if (hash.get(table, allocator, .{ .symbol = "mode" }) catch return error.OutOfMemory) |mode| options.mode = try modeArg(mode);
    return .{ args[0 .. args.len - 1], options };
}

/// A `FileUtils` path-list argument: one path, or an array of them.
fn pathListArg(val: Value, env: *Environment, allocator: std.mem.Allocator) EvalError![]const []const u8 {
    const items: []const Value = if (val == .array) val.array.items else &.{val};
    const paths = allocator.alloc([]const u8, items.len) catch return error.OutOfMemory;
    for (items, paths) |item, *path| path.* = try filePathArg(item, env);
    return paths;
}

/// Where `source` lands when copied, moved, or linked to `dest`: inside
/// `dest` when that's an existing directory, otherwise `dest` itself.
fn destinationFor(io: std.Io, allocator: std.mem.Allocator, source: []const u8, dest: []const u8) EvalError![]const u8 {
    if (file.kindOf(io, dest, true) != .directory) return dest;
    return file.join(allocator, &.{ dest, file.basename(source, null) }) catch error.OutOfMemory;
}

/// Dispatch a `FileUtils` module function; `null` for any other name.
fn evalFileUtilsCall(n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(FileUtilsMethod, n.method) orelse return null;
    const all_args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(all_args);
    const args, const options = try fileUtilsOptions(all_args, allocator);
    const io = fileIo(env);

    switch (method) {
        .pwd => {
            try expectArity(args, 0, 0);
            return .{ .string = try currentDirPath(env, allocator) };
        },
        .cd, .chdir => {
            try expectArity(args, 1, 1);
            return try chdirCall(try filePathArg(args[0], env), block, env, allocator, writer);
        },
        .mkdir, .mkdir_p, .makedirs, .mkpath, .rmdir, .rm, .remove, .rm_f, .safe_unlink, .rm_r, .rm_rf, .rmtree, .remove_dir, .remove_entry, .touch => {
            try expectArity(args, 1, 1);
            const paths = try pathListArg(args[0], env, allocator);
            // `force` ignores every failure, including a missing path.
            const force = options.force or switch (method) {
                .rm_f, .safe_unlink, .rm_rf, .rmtree => true,
                else => false,
            };
            for (paths) |path| {
                const result = switch (method) {
                    .mkdir => dirs.makeDir(io, path, options.mode),
                    .mkdir_p, .makedirs, .mkpath => dirs.makePath(io, path),
                    .rmdir => dirs.removeDir(io, path),
                    .rm, .remove, .rm_f, .safe_unlink => file.delete(io, path),
                    .touch => dirs.touch(io, path),
                    else => dirs.removeTreeExisting(io, path),
                };
                result catch |err| {
                    if (force and err != error.OutOfMemory) continue;
                    return fileError(env, allocator, err, path);
                };
            }
            return try stringArrayValue(allocator, paths);
        },
        .cp, .copy, .cp_r, .mv, .move, .ln, .link, .ln_s, .symlink, .ln_sf => {
            try expectArity(args, 2, 2);
            const sources = try pathListArg(args[0], env, allocator);
            const dest = try filePathArg(args[1], env);
            if (sources.len > 1 and file.kindOf(io, dest, true) != .directory) {
                return raiseNamed(env, allocator, "Errno::ENOTDIR", "Not a directory", dest);
            }
            for (sources) |source| {
                const target = try destinationFor(io, allocator, source, dest);
                const result = switch (method) {
                    .cp, .copy => dirs.copyFile(io, source, target),
                    .cp_r => dirs.copyTree(io, allocator, source, target),
                    .mv, .move => dirs.move(io, allocator, source, target),
                    .ln, .link => file.link(io, source, target),
                    else => dirs.symlink(io, source, target, options.force or method == .ln_sf),
                };
                result catch |err| return fileError(env, allocator, err, source);
            }
            return .{ .nil = {} };
        },
        .copy_file => {
            try expectArity(args, 2, 2);
            const source = try filePathArg(args[0], env);
            dirs.copyFile(io, source, try filePathArg(args[1], env)) catch |err| return fileError(env, allocator, err, source);
            return .{ .nil = {} };
        },
        .compare_file, .@"identical?", .cmp => {
            try expectArity(args, 2, 2);
            const a = try filePathArg(args[0], env);
            const b = try filePathArg(args[1], env);
            return .{ .boolean = dirs.sameContents(io, allocator, a, b) catch |err| return fileError(env, allocator, err, a) };
        },
    }
}

/// A new `Pathname` object for `path`.
fn pathnameValue(env: *Environment, allocator: std.mem.Allocator, path: []const u8) EvalError!Value {
    const object = try specialObject(env.root(), allocator, "Pathname");
    try specialIvar(object, allocator, "path", .{ .string = path });
    return .{ .object = object };
}

/// `Pathname.new(path)` / `Kernel#Pathname(path)`, from a `String`,
/// `Pathname`, or open `File`.
fn pathnameFromArgs(args: []const Value, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    try expectArity(args, 1, 1);
    const path = try filePathArg(args[0], env);
    if (std.mem.indexOfScalar(u8, path, 0) != null) return raiseNamed(env, allocator, "ArgumentError", "pathname contains null byte", null);
    return pathnameValue(env, allocator, path);
}

/// The `path` of a builtin `Pathname` object, for printing without an
/// `Environment` (a user-defined class's ivars carry an `@` prefix, so a
/// user class named `Pathname` never matches).
fn pathnamePath(object: *value.Object) ?[]const u8 {
    if (!std.mem.eql(u8, object.class.name, "Pathname")) return null;
    const path = object.ivars.get("path") orelse return null;
    return if (path == .string) path.string else null;
}

fn pathnameEquals(env: *Environment, path: []const u8, other: Value) bool {
    if (other != .object or !isBuiltinClass(env, other.object.class, "Pathname")) return false;
    const other_path = specialGet(other.object, "path") catch return false;
    return std.mem.eql(u8, path, other_path.string);
}

/// The binary operators a `Pathname` supports (`+`, `/`, `==`, `!=`);
/// `null` for the rest.
fn evalPathnameBinary(op: ast.BinOp, object: *value.Object, right: Value, env: *Environment, allocator: std.mem.Allocator) EvalError!?Value {
    const path = (try specialGet(object, "path")).string;
    return switch (op) {
        .add, .div => try pathnameValue(env, allocator, file.plus(allocator, path, try filePathArg(right, env)) catch return error.OutOfMemory),
        .eq => .{ .boolean = pathnameEquals(env, path, right) },
        .neq => .{ .boolean = !pathnameEquals(env, path, right) },
        else => null,
    };
}

const PathnameClassMethod = enum { new, pwd, getwd, glob };

fn evalPathnameClassCall(n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(PathnameClassMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .new => return try pathnameFromArgs(args, env, allocator),
        .pwd, .getwd => {
            try expectArity(args, 0, 0);
            return try pathnameValue(env, allocator, try currentDirPath(env, allocator));
        },
        .glob => {
            try expectArity(args, 1, 2);
            const list = array.create(allocator) catch return error.OutOfMemory;
            try appendGlobMatches(list, args[0], try globOptions(if (args.len == 2) args[1] else null), env, allocator);
            return try pathnameList(list, block, env, allocator, writer);
        },
    }
}

/// Turn a list of path strings into `Pathname`s in place. With a block,
/// yield each one and return `nil`; otherwise return the list.
fn pathnameList(list: *value.Array, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    for (list.items) |*item| item.* = try pathnameValue(env, allocator, item.string);
    const b = block orelse return .{ .array = list };
    for (list.items) |item| _ = try invokeClosureValues(b, &.{item}, allocator, writer);
    return .{ .nil = {} };
}

const PathnameMethod = enum {
    to_s,
    to_path,
    inspect,
    @"==",
    @"===",
    @"eql?",
    @"+",
    @"/",
    join,
    @"absolute?",
    @"relative?",
    @"root?",
    basename,
    dirname,
    parent,
    extname,
    split,
    cleanpath,
    sub_ext,
    each_filename,
    expand_path,
    realpath,
    readlink,
    children,
    entries,
    each_child,
    glob,
    mkdir,
    mkpath,
    rmdir,
    rmtree,
    @"empty?",
    // Delegated to the `File` class method of the same name, with the
    // path as the first argument.
    @"exist?",
    @"file?",
    @"directory?",
    @"symlink?",
    @"readable?",
    @"writable?",
    @"executable?",
    @"zero?",
    size,
    @"size?",
    read,
    binread,
    readlines,
    write,
    binwrite,
    open,
    delete,
    unlink,
    rename,
    truncate,
    stat,
    lstat,
    mtime,
    atime,
    ctime,
    ftype,
    // Delegated to `File` under a different name or argument order.
    each_line,
    chmod,
};

/// Dispatch a `Pathname` instance method; `null` for any other name, so
/// generic object builtins (`class`, `is_a?`, ...) still apply.
fn evalPathnameCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(PathnameMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const io = fileIo(env);
    const path = (try specialGet(object, "path")).string;
    const self_value: Value = .{ .object = object };

    switch (method) {
        .to_s, .to_path => {
            try expectArity(args, 0, 0);
            return .{ .string = path };
        },
        .inspect => {
            try expectArity(args, 0, 0);
            return .{ .string = std.fmt.allocPrint(allocator, "#<Pathname:{s}>", .{path}) catch return error.OutOfMemory };
        },
        .@"==", .@"===", .@"eql?" => {
            try expectArity(args, 1, 1);
            return .{ .boolean = pathnameEquals(env, path, args[0]) };
        },
        .@"+", .@"/", .join => {
            if (method != .join) try expectArity(args, 1, 1);
            var result = path;
            for (args) |arg| result = file.plus(allocator, result, try filePathArg(arg, env)) catch return error.OutOfMemory;
            return try pathnameValue(env, allocator, result);
        },
        .@"absolute?", .@"relative?" => {
            try expectArity(args, 0, 0);
            return .{ .boolean = file.isAbsolute(path) == (method == .@"absolute?") };
        },
        .@"root?" => {
            try expectArity(args, 0, 0);
            return .{ .boolean = path.len > 0 and std.mem.trimStart(u8, path, "/").len == 0 };
        },
        .basename => {
            try expectArity(args, 0, 1);
            const suffix: ?[]const u8 = if (args.len == 1) switch (args[0]) {
                .string => |s| s,
                else => return error.TypeMismatch,
            } else null;
            return try pathnameValue(env, allocator, file.basename(path, suffix));
        },
        .dirname => {
            try expectArity(args, 0, 0);
            return try pathnameValue(env, allocator, file.dirname(path));
        },
        .parent => {
            try expectArity(args, 0, 0);
            return try pathnameValue(env, allocator, file.plus(allocator, path, "..") catch return error.OutOfMemory);
        },
        .extname => {
            try expectArity(args, 0, 0);
            return .{ .string = file.extname(path) };
        },
        .split => {
            try expectArity(args, 0, 0);
            const pair = array.create(allocator) catch return error.OutOfMemory;
            pair.append(allocator, try pathnameValue(env, allocator, file.dirname(path))) catch return error.OutOfMemory;
            pair.append(allocator, try pathnameValue(env, allocator, file.basename(path, null))) catch return error.OutOfMemory;
            return .{ .array = pair };
        },
        .cleanpath => {
            try expectArity(args, 0, 0);
            return try pathnameValue(env, allocator, file.cleanPath(allocator, path) catch return error.OutOfMemory);
        },
        .sub_ext => {
            try expectArity(args, 1, 1);
            const replacement = switch (args[0]) {
                .string => |s| s,
                else => return error.TypeMismatch,
            };
            const stem = path[0 .. path.len - file.extname(path).len];
            return try pathnameValue(env, allocator, std.mem.concat(allocator, u8, &.{ stem, replacement }) catch return error.OutOfMemory);
        },
        .each_filename => {
            try expectArity(args, 0, 0);
            const b = block orelse return error.NoBlockGiven;
            var it = std.mem.tokenizeScalar(u8, path, '/');
            while (it.next()) |component| _ = try invokeClosureValues(b, &.{.{ .string = component }}, allocator, writer);
            return .{ .nil = {} };
        },
        .children, .entries, .each_child => {
            // `children(with_directory = true)`: with the flag, each child
            // is joined onto this path; `entries` are bare names.
            try expectArity(args, 0, if (method == .entries) 0 else 1);
            const with_directory = method != .entries and (args.len == 0 or args[0].isTruthy());
            const names = (if (method == .entries) dirs.entries(io, allocator, path) else dirs.children(io, allocator, path)) catch |err|
                return fileError(env, allocator, err, path);
            const list = array.create(allocator) catch return error.OutOfMemory;
            for (names) |name| {
                const child = if (with_directory) file.plus(allocator, path, name) catch return error.OutOfMemory else name;
                list.append(allocator, .{ .string = child }) catch return error.OutOfMemory;
            }
            const result = try pathnameList(list, if (method == .each_child) block else null, env, allocator, writer);
            return if (method == .each_child) .{ .array = list } else result;
        },
        .glob => {
            try expectArity(args, 1, 2);
            const pattern = file.plus(allocator, path, try filePathArg(args[0], env)) catch return error.OutOfMemory;
            const list = array.create(allocator) catch return error.OutOfMemory;
            try appendGlobMatches(list, .{ .string = pattern }, try globOptions(if (args.len == 2) args[1] else null), env, allocator);
            return try pathnameList(list, block, env, allocator, writer);
        },
        .mkdir => {
            try expectArity(args, 0, 1);
            const mode: ?u32 = if (args.len == 1) try modeArg(args[0]) else null;
            dirs.makeDir(io, path, mode) catch |err| return fileError(env, allocator, err, path);
            return .{ .integer = 0 };
        },
        .mkpath, .rmtree => {
            try expectArity(args, 0, 0);
            const result = if (method == .mkpath) dirs.makePath(io, path) else dirs.removeTree(io, path);
            result catch |err| return fileError(env, allocator, err, path);
            return self_value;
        },
        .rmdir => {
            try expectArity(args, 0, 0);
            dirs.removeDir(io, path) catch |err| return fileError(env, allocator, err, path);
            return .{ .integer = 0 };
        },
        .@"empty?" => {
            // An empty directory, or a zero-length file.
            try expectArity(args, 0, 0);
            if (file.kindOf(io, path, true) == .directory) return .{ .boolean = dirs.isEmpty(io, path) catch false };
            return try fileClassCall(.@"empty?", &.{.{ .string = path }}, null, env, allocator, writer);
        },
        .expand_path, .realpath, .readlink => {
            const file_args = std.mem.concat(allocator, Value, &.{ &.{.{ .string = path }}, args }) catch return error.OutOfMemory;
            const file_method = std.meta.stringToEnum(FileClassMethod, @tagName(method)).?;
            const result = try fileClassCall(file_method, file_args, null, env, allocator, writer);
            return try pathnameValue(env, allocator, result.string);
        },
        .chmod => {
            try expectArity(args, 1, 1);
            return try fileClassCall(.chmod, &.{ args[0], .{ .string = path } }, null, env, allocator, writer);
        },
        else => {
            const file_args = std.mem.concat(allocator, Value, &.{ &.{.{ .string = path }}, args }) catch return error.OutOfMemory;
            const file_method: FileClassMethod = if (method == .each_line) .foreach else std.meta.stringToEnum(FileClassMethod, @tagName(method)).?;
            return try fileClassCall(file_method, file_args, block, env, allocator, writer);
        },
    }
}

const TempfileClassMethod = enum { new, open, create };

/// `Tempfile.new(basename = "", tmpdir = Dir.tmpdir)` creates and opens (for
/// reading and writing) a fresh owner-only file; `basename` is a prefix or
/// a `[prefix, suffix]` pair. `Tempfile.open` with a block yields it and
/// closes it afterward; `Tempfile.create` yields a plain `File` and deletes
/// it afterward.
fn evalTempfileClassCall(n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(TempfileClassMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    try expectArity(args, 0, 2);
    const io = fileIo(env);
    const prefix, const suffix = try tempNameParts(if (args.len >= 1) args[0] else .{ .nil = {} }, "");
    const parent = if (args.len == 2 and args[1] != .nil) try filePathArg(args[1], env) else tmpDir(env);
    const created = dirs.createTempFile(io, allocator, parent, prefix, suffix) catch |err| return fileError(env, allocator, err, parent);
    const object = try specialObject(env.root(), allocator, if (method == .create) "File" else "Tempfile");
    const read_write: file.OpenMode = .{ .read = true, .write = true, .append = false, .create = true, .truncate = false };
    try setFileObjectHandle(object, allocator, created.path, created.handle, read_write);

    const b = block orelse return .{ .object = object };
    switch (method) {
        .new => return .{ .object = object },
        .open => {
            defer closeFileObject(env, allocator, object) catch {};
            return try invokeClosureValues(b, &.{.{ .object = object }}, allocator, writer);
        },
        .create => {
            defer {
                closeFileObject(env, allocator, object) catch {};
                file.delete(io, created.path) catch {};
            }
            return try invokeClosureValues(b, &.{.{ .object = object }}, allocator, writer);
        },
    }
}

const TempfileMethod = enum { path, inspect, unlink, delete, close, @"close!", open, size, length };

/// Dispatch a `Tempfile` instance method: its own (`unlink`, `close!`,
/// `open`, ...) here, everything else as on a `File`.
fn evalTempfileCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(TempfileMethod, n.method) orelse return evalFileObjectCall(object, n, block, env, allocator, writer);
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const io = fileIo(env);
    const path = (try specialGet(object, "path")).string;
    const closed = (try specialGet(object, "closed")).boolean;
    const unlinked = if (object.ivars.get("unlinked")) |v| v.boolean else false;

    switch (method) {
        .path => {
            // Ruby reports no path once the file has been unlinked.
            try expectArity(args, 0, 0);
            return if (unlinked) .{ .nil = {} } else .{ .string = path };
        },
        .inspect => {
            try expectArity(args, 0, 0);
            const suffix = if (closed) " (closed)" else "";
            return .{ .string = std.fmt.allocPrint(allocator, "#<Tempfile:{s}{s}>", .{ path, suffix }) catch return error.OutOfMemory };
        },
        .unlink, .delete => {
            try expectArity(args, 0, 0);
            try unlinkTempfile(object, path, env, allocator);
            return .{ .nil = {} };
        },
        .close, .@"close!" => {
            // `close(true)` and `close!` also delete the file.
            try expectArity(args, 0, if (method == .close) 1 else 0);
            try closeFileObject(env, allocator, object);
            if (method == .@"close!" or (args.len == 1 and args[0].isTruthy())) try unlinkTempfile(object, path, env, allocator);
            return .{ .nil = {} };
        },
        .open => {
            // Reopen (closing first if needed) for reading and writing, at
            // the start of the file.
            try expectArity(args, 0, 0);
            try closeFileObject(env, allocator, object);
            const read_write = file.parseMode("r+") catch unreachable;
            const handle = file.open(io, path, read_write) catch |err| return fileError(env, allocator, err, path);
            try setFileObjectHandle(object, allocator, path, handle, read_write);
            return .{ .object = object };
        },
        .size, .length => {
            try expectArity(args, 0, 0);
            if (!closed) {
                const length = file.fromHandle((try specialGet(object, "fd")).integer).length(io) catch |err| return fileError(env, allocator, err, path);
                return .{ .integer = @intCast(length) };
            }
            const s = file.stat(io, path) catch |err| return fileError(env, allocator, err, path);
            return .{ .integer = @intCast(s.size) };
        },
    }
}

fn unlinkTempfile(object: *value.Object, path: []const u8, env: *Environment, allocator: std.mem.Allocator) EvalError!void {
    if (object.ivars.get("unlinked")) |v| if (v.boolean) return;
    file.delete(fileIo(env), path) catch |err| if (err != error.FileNotFound) return fileError(env, allocator, err, path);
    try specialIvar(object, allocator, "unlinked", .{ .boolean = true });
}

//------------------------------------------------------------------------------
// Sockets: BasicSocket, IPSocket, TCPSocket, TCPServer, UDPSocket, Socket
//
// More lazily-created builtin pseudo-classes (see `getBuiltinClass`), in
// Ruby's hierarchy: `BasicSocket < IO`, `IPSocket < BasicSocket`,
// `TCPSocket`/`UDPSocket < IPSocket`, `TCPServer < TCPSocket`, and
// `Socket < BasicSocket`. A socket is a special object whose ivars hold its
// OS handle (`fd`), whether it's `closed`, and the peer it's connected to.
// A stream socket (`TCPSocket`, or a `Socket` from `Socket.tcp`) also
// buffers bytes read past a line end in `rbuf` and records in `eof` that
// the peer has closed its end. The evaluator is single-threaded, so every
// read, `accept`, and `recv` blocks until it can complete. The socket calls
// themselves live in `socket.zig`.
//------------------------------------------------------------------------------

/// How many bytes one blocking read of a stream socket asks for.
const socket_read_chunk = 4096;

/// Raise the Ruby exception (`Errno::ECONNREFUSED`, `SocketError`, ...) for
/// a networking failure during `syscall` (`"connect(2)"`, ...) on `host`
/// and `port`.
fn socketError(env: *Environment, allocator: std.mem.Allocator, err: anyerror, syscall: []const u8, host: []const u8, port: u16) EvalError {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const errno = sockets.errnoFor(err);
    if (std.mem.eql(u8, errno.class_name, "SocketError")) return raiseNamed(env, allocator, errno.class_name, errno.message, null);
    const detail = std.fmt.allocPrint(allocator, "{s} for \"{s}\" port {d}", .{ syscall, host, port }) catch return error.OutOfMemory;
    return raiseNamed(env, allocator, errno.class_name, errno.message, detail);
}

/// Raise for a failed read or write on an already-open socket.
fn socketIoError(env: *Environment, allocator: std.mem.Allocator, err: anyerror) EvalError {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const errno = sockets.errnoFor(err);
    return raiseNamed(env, allocator, errno.class_name, errno.message, null);
}

/// A port argument: an Integer or a numeric String (`"8080"`).
fn portArg(val: Value) EvalError!u16 {
    const port: i64 = switch (val) {
        .integer => |i| i,
        .string => |s| std.fmt.parseInt(i64, s, 10) catch return error.ArgumentError,
        else => return error.TypeMismatch,
    };
    return std.math.cast(u16, port) orelse error.ArgumentError;
}

/// A host argument: a String, or `nil` for `default`.
fn hostArg(val: Value, default: []const u8) EvalError![]const u8 {
    return switch (val) {
        .string => |s| s,
        .nil => default,
        else => error.TypeMismatch,
    };
}

/// An address-family argument (`Socket::AF_INET`, `:INET6`, `"AF_INET"`).
fn familyArg(val: Value) EvalError!sockets.Family {
    switch (val) {
        .integer => |i| return sockets.Family.fromConstant(i) orelse error.ArgumentError,
        .string, .symbol => {
            const name = if (val == .string) val.string else val.symbol;
            const bare = if (std.mem.startsWith(u8, name, "AF_")) name[3..] else name;
            if (std.mem.eql(u8, bare, "INET")) return .ip4;
            if (std.mem.eql(u8, bare, "INET6")) return .ip6;
            return error.ArgumentError;
        },
        else => return error.TypeMismatch,
    }
}

fn resolveHost(env: *Environment, allocator: std.mem.Allocator, host: []const u8, port: u16, family: ?sockets.Family) EvalError!sockets.IpAddress {
    return sockets.resolve(fileIo(env), host, port, family) catch |err| socketError(env, allocator, err, "getaddrinfo(3)", host, port);
}

/// `[family, port, host, host]`, the shape of Ruby's `IPSocket#addr` and
/// `#peeraddr` (and `recvfrom`'s sender) with reverse lookup disabled.
fn addressArray(allocator: std.mem.Allocator, address: sockets.IpAddress) EvalError!Value {
    const host = sockets.hostString(allocator, address) catch return error.OutOfMemory;
    const list = array.create(allocator) catch return error.OutOfMemory;
    const items = [_]Value{
        .{ .string = sockets.familyOf(address).rubyName() },
        .{ .integer = address.getPort() },
        .{ .string = host },
        .{ .string = host },
    };
    for (items) |item| list.append(allocator, item) catch return error.OutOfMemory;
    return .{ .array = list };
}

/// Store `address` in `object`'s `peer_*` ivars, which back `peeraddr`.
fn setSocketPeer(object: *value.Object, allocator: std.mem.Allocator, address: sockets.IpAddress) EvalError!void {
    const host = sockets.hostString(allocator, address) catch return error.OutOfMemory;
    try specialIvar(object, allocator, "peer_host", .{ .string = host });
    try specialIvar(object, allocator, "peer_port", .{ .integer = address.getPort() });
    try specialIvar(object, allocator, "peer_family", .{ .string = sockets.familyOf(address).rubyName() });
}

fn socketPeer(object: *value.Object) ?sockets.IpAddress {
    const host = object.ivars.get("peer_host") orelse return null;
    const port: u16 = @intCast((object.ivars.get("peer_port") orelse return null).integer);
    return sockets.literalAddress(host.string, port, null);
}

/// A new socket object of builtin class `class_name` around `handle`
/// (`null` for a `UDPSocket` not yet bound to a port).
fn socketObject(env: *Environment, allocator: std.mem.Allocator, class_name: []const u8, handle: ?sockets.Handle) EvalError!*value.Object {
    const object = try specialObject(env.root(), allocator, class_name);
    try specialIvar(object, allocator, "fd", if (handle) |h| .{ .integer = h } else .{ .nil = {} });
    try specialIvar(object, allocator, "closed", .{ .boolean = false });
    try specialIvar(object, allocator, "rbuf", .{ .string = "" });
    try specialIvar(object, allocator, "eof", .{ .boolean = false });
    return object;
}

/// Connect a new stream socket of class `class_name` (`TCPSocket` or
/// `Socket`) to `host`/`port`.
fn connectSocketObject(env: *Environment, allocator: std.mem.Allocator, class_name: []const u8, host: []const u8, port: u16) EvalError!*value.Object {
    const address = try resolveHost(env, allocator, host, port, null);
    const socket = sockets.connect(fileIo(env), address) catch |err| return socketError(env, allocator, err, "connect(2)", host, port);
    const object = try socketObject(env, allocator, class_name, socket.handle);
    try setSocketPeer(object, allocator, address);
    return object;
}

fn socketHandle(object: *value.Object) ?sockets.Handle {
    const fd = object.ivars.get("fd") orelse return null;
    return if (fd == .integer) @intCast(fd.integer) else null;
}

fn closeSocketObject(env: *Environment, allocator: std.mem.Allocator, object: *value.Object) EvalError!void {
    if ((try specialGet(object, "closed")).boolean) return;
    if (socketHandle(object)) |handle| sockets.close(fileIo(env), handle);
    try specialIvar(object, allocator, "closed", .{ .boolean = true });
}

/// Run `block` with `object`, closing the socket once it finishes (however
/// it exits) and returning the block's value — the block form of
/// `TCPSocket.open`/`TCPServer.open`/`UDPSocket.open`/`Socket.tcp`.
fn withSocketBlock(object: *value.Object, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const b = block orelse return .{ .object = object };
    defer closeSocketObject(env, allocator, object) catch {};
    return invokeClosureValues(b, &.{.{ .object = object }}, allocator, writer);
}

/// Whether `object` is a connected stream socket: a `TCPSocket` or a
/// `Socket` (from `Socket.tcp`).
fn isStreamSocket(env: *Environment, object: *value.Object) bool {
    return isBuiltinClass(env, object.class, "TCPSocket") or isBuiltinClass(env, object.class, "Socket");
}

/// Block for one more chunk from the peer into the stream socket's read
/// buffer; returns `false` (and records `eof`) once the peer has closed.
fn fillSocketBuffer(object: *value.Object, env: *Environment, allocator: std.mem.Allocator) EvalError!bool {
    if ((try specialGet(object, "eof")).boolean) return false;
    var chunk: [socket_read_chunk]u8 = undefined;
    const n = sockets.read(fileIo(env), socketHandle(object).?, &chunk) catch |err| return socketIoError(env, allocator, err);
    if (n == 0) {
        try specialIvar(object, allocator, "eof", .{ .boolean = true });
        return false;
    }
    const rbuf = (try specialGet(object, "rbuf")).string;
    const joined = std.mem.concat(allocator, u8, &.{ rbuf, chunk[0..n] }) catch return error.OutOfMemory;
    try specialIvar(object, allocator, "rbuf", .{ .string = joined });
    return true;
}

/// Remove and return the first `len` buffered bytes.
fn takeSocketBuffer(object: *value.Object, allocator: std.mem.Allocator, len: usize) EvalError![]const u8 {
    const rbuf = (try specialGet(object, "rbuf")).string;
    const k = @min(len, rbuf.len);
    try specialIvar(object, allocator, "rbuf", .{ .string = rbuf[k..] });
    return rbuf[0..k];
}

/// The next line from a stream socket (keeping its `"\n"`), or `null` once
/// the peer has closed and nothing is left.
fn socketReadLine(object: *value.Object, env: *Environment, allocator: std.mem.Allocator) EvalError!?[]const u8 {
    while (true) {
        const rbuf = (try specialGet(object, "rbuf")).string;
        if (std.mem.indexOfScalar(u8, rbuf, '\n')) |i| return try takeSocketBuffer(object, allocator, i + 1);
        if (!try fillSocketBuffer(object, env, allocator)) break;
    }
    const rest = (try specialGet(object, "rbuf")).string;
    if (rest.len == 0) return null;
    return try takeSocketBuffer(object, allocator, rest.len);
}

fn socketWrite(object: *value.Object, bytes: []const u8, env: *Environment, allocator: std.mem.Allocator) EvalError!void {
    if ((try specialGet(object, "closed")).boolean) return raiseNamed(env, allocator, "IOError", "closed stream", null);
    sockets.writeAll(fileIo(env), socketHandle(object).?, bytes) catch |err| return socketIoError(env, allocator, err);
}

/// A non-negative byte count argument (`read(n)`, `recv(maxlen)`).
fn lengthArg(val: Value) EvalError!usize {
    const length = try expectInteger(val);
    if (length < 0) return error.ArgumentError;
    return @intCast(length);
}

fn socketInspect(object: *value.Object, allocator: std.mem.Allocator) EvalError!Value {
    const class_name = object.class.name;
    if ((try specialGet(object, "closed")).boolean or socketHandle(object) == null) {
        return .{ .string = std.fmt.allocPrint(allocator, "#<{s}:(closed)>", .{class_name}) catch return error.OutOfMemory };
    }
    const handle = socketHandle(object).?;
    const local = sockets.localAddress(handle) catch
        return .{ .string = std.fmt.allocPrint(allocator, "#<{s}:fd {d}>", .{ class_name, handle }) catch return error.OutOfMemory };
    const host = sockets.hostString(allocator, local) catch return error.OutOfMemory;
    return .{ .string = std.fmt.allocPrint(allocator, "#<{s}:fd {d}, {s}, {s}, {d}>", .{ class_name, handle, sockets.familyOf(local).rubyName(), host, local.getPort() }) catch return error.OutOfMemory };
}

const SocketClassMethod = enum {
    tcp,
    gethostname,
    getaddress,
    AF_INET,
    AF_INET6,
    PF_INET,
    PF_INET6,
    SOCK_STREAM,
    SOCK_DGRAM,
    IPPROTO_TCP,
    IPPROTO_UDP,
};

/// Dispatch a class method on one of the builtin socket classes
/// (`TCPSocket.new`, `TCPServer.open`, `Socket.tcp`, `Socket::AF_INET`, ...);
/// `null` for any other class or method name.
fn evalSocketClassCall(class_obj: *value.Class, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const is_socket = isBuiltinClass(env, class_obj, "Socket");
    const is_new = std.mem.eql(u8, n.method, "new") or std.mem.eql(u8, n.method, "open");
    const class_name: []const u8 = if (isBuiltinClass(env, class_obj, "TCPSocket"))
        "TCPSocket"
    else if (isBuiltinClass(env, class_obj, "TCPServer"))
        "TCPServer"
    else if (isBuiltinClass(env, class_obj, "UDPSocket"))
        "UDPSocket"
    else if (is_socket)
        "Socket"
    else
        return null;
    if (is_socket) {
        const method = std.meta.stringToEnum(SocketClassMethod, n.method) orelse return null;
        return try evalSocketModuleCall(method, n, block, env, allocator, writer);
    }
    if (!is_new) return null;
    const open_block = if (std.mem.eql(u8, n.method, "open")) block else null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const io = fileIo(env);

    if (std.mem.eql(u8, class_name, "TCPSocket")) {
        // `TCPSocket.new(host, port)`; local host/port arguments are ignored.
        try expectArity(args, 2, 4);
        const object = try connectSocketObject(env, allocator, "TCPSocket", try hostArg(args[0], "localhost"), try portArg(args[1]));
        return try withSocketBlock(object, open_block, env, allocator, writer);
    }
    if (std.mem.eql(u8, class_name, "TCPServer")) {
        // `TCPServer.new([host,] port)`: port `0` picks a free port.
        try expectArity(args, 1, 2);
        const host = if (args.len == 2) try hostArg(args[0], "") else "";
        const port = try portArg(args[args.len - 1]);
        const address = try resolveHost(env, allocator, host, port, null);
        const socket = sockets.listen(io, address, 128) catch |err| return socketError(env, allocator, err, "bind(2)", host, port);
        const object = try socketObject(env, allocator, "TCPServer", socket.handle);
        return try withSocketBlock(object, open_block, env, allocator, writer);
    }
    // `UDPSocket.new(family = Socket::AF_INET)`: the socket is created when
    // it is bound, connected, or first sends.
    try expectArity(args, 0, 1);
    const family = if (args.len == 1) try familyArg(args[0]) else .ip4;
    const object = try socketObject(env, allocator, "UDPSocket", null);
    try specialIvar(object, allocator, "family", .{ .integer = if (family == .ip4) sockets.af_inet else sockets.af_inet6 });
    return try withSocketBlock(object, open_block, env, allocator, writer);
}

fn evalSocketModuleCall(method: SocketClassMethod, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .AF_INET, .PF_INET, .AF_INET6, .PF_INET6, .SOCK_STREAM, .SOCK_DGRAM, .IPPROTO_TCP, .IPPROTO_UDP => {
            try expectArity(args, 0, 0);
            return .{ .integer = switch (method) {
                .AF_INET, .PF_INET => sockets.af_inet,
                .AF_INET6, .PF_INET6 => sockets.af_inet6,
                .SOCK_STREAM => sockets.sock_stream,
                .SOCK_DGRAM => sockets.sock_dgram,
                .IPPROTO_TCP => sockets.ipproto_tcp,
                else => sockets.ipproto_udp,
            } };
        },
        .tcp => {
            // `Socket.tcp(host, port) { |sock| ... }`
            try expectArity(args, 2, 4);
            const object = try connectSocketObject(env, allocator, "Socket", try hostArg(args[0], "localhost"), try portArg(args[1]));
            return try withSocketBlock(object, block, env, allocator, writer);
        },
        .gethostname => {
            try expectArity(args, 0, 0);
            var buffer: [sockets.host_name_max]u8 = undefined;
            const name = sockets.hostname(&buffer) catch |err| return socketIoError(env, allocator, err);
            return .{ .string = allocator.dupe(u8, name) catch return error.OutOfMemory };
        },
        .getaddress => {
            // `IPSocket.getaddress(host)`-style: the numeric address of `host`.
            try expectArity(args, 1, 1);
            const host = try hostArg(args[0], "localhost");
            const address = try resolveHost(env, allocator, host, 0, null);
            return .{ .string = sockets.hostString(allocator, address) catch return error.OutOfMemory };
        },
    }
}

const SocketMethod = enum {
    // Every socket.
    close,
    @"closed?",
    inspect,
    fileno,
    to_i,
    addr,
    // Stream sockets (`TCPSocket`, `Socket`).
    read,
    readpartial,
    recv,
    gets,
    readline,
    readlines,
    each_line,
    each,
    write,
    print,
    puts,
    @"<<",
    send,
    @"eof?",
    eof,
    close_read,
    close_write,
    shutdown,
    peeraddr,
    flush,
    sync,
    @"sync=",
    // `TCPServer`.
    accept,
    listen,
    // `UDPSocket`.
    bind,
    connect,
    recvfrom,
};

/// Dispatch an instance method on a `TCPSocket`, `TCPServer`, `UDPSocket`,
/// or `Socket`; `null` for any other object or method name, so generic
/// object builtins (`class`, `is_a?`, ...) still apply.
fn evalSocketObjectCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const is_server = isBuiltinClass(env, object.class, "TCPServer");
    const is_udp = isBuiltinClass(env, object.class, "UDPSocket");
    if (!is_server and !is_udp and !isStreamSocket(env, object)) return null;
    const method = std.meta.stringToEnum(SocketMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const io = fileIo(env);
    const closed = (try specialGet(object, "closed")).boolean;

    // Methods that remain valid on a closed socket.
    switch (method) {
        .@"closed?" => {
            try expectArity(args, 0, 0);
            return .{ .boolean = closed };
        },
        .close => {
            try expectArity(args, 0, 0);
            try closeSocketObject(env, allocator, object);
            return .{ .nil = {} };
        },
        .inspect => {
            try expectArity(args, 0, 0);
            return try socketInspect(object, allocator);
        },
        else => {},
    }
    if (closed) return raiseNamed(env, allocator, "IOError", "closed stream", null);

    if (is_server) return try evalServerCall(object, method, args, env, allocator);
    if (is_udp) return try evalUdpCall(object, method, args, env, allocator);

    const handle = socketHandle(object).?;
    switch (method) {
        .fileno, .to_i => {
            try expectArity(args, 0, 0);
            return .{ .integer = handle };
        },
        .addr => {
            try expectArity(args, 0, 1);
            const local = sockets.localAddress(handle) catch |err| return socketIoError(env, allocator, err);
            return try addressArray(allocator, local);
        },
        .peeraddr => {
            try expectArity(args, 0, 1);
            const peer = socketPeer(object) orelse return socketIoError(env, allocator, error.SocketUnconnected);
            return try addressArray(allocator, peer);
        },
        .read => {
            // `read` reads until the peer closes; `read(n)` until `n` bytes
            // (or the peer closes), and is `nil` at end of stream.
            try expectArity(args, 0, 1);
            const limit: ?usize = if (args.len == 1 and args[0] != .nil) try lengthArg(args[0]) else null;
            while (true) {
                const buffered = (try specialGet(object, "rbuf")).string.len;
                if (limit) |l| if (buffered >= l) break;
                if (!try fillSocketBuffer(object, env, allocator)) break;
            }
            const rbuf = (try specialGet(object, "rbuf")).string;
            if (limit) |l| if (l > 0 and rbuf.len == 0) return .{ .nil = {} };
            return .{ .string = try takeSocketBuffer(object, allocator, limit orelse rbuf.len) };
        },
        .readpartial, .recv => {
            // Up to `maxlen` bytes, blocking only when nothing is buffered.
            // At end of stream `recv` is `""` and `readpartial` raises.
            try expectArity(args, 1, 2);
            const maxlen = try lengthArg(args[0]);
            if ((try specialGet(object, "rbuf")).string.len == 0) _ = try fillSocketBuffer(object, env, allocator);
            const chunk = try takeSocketBuffer(object, allocator, maxlen);
            if (chunk.len == 0 and maxlen > 0 and method == .readpartial) return raiseNamed(env, allocator, "EOFError", "end of file reached", null);
            return .{ .string = chunk };
        },
        .gets, .readline => {
            try expectArity(args, 0, 0);
            const line = try socketReadLine(object, env, allocator);
            const l = line orelse return if (method == .gets) .{ .nil = {} } else raiseNamed(env, allocator, "EOFError", "end of file reached", null);
            return .{ .string = l };
        },
        .readlines, .each_line, .each => {
            try expectArity(args, 0, 0);
            const b = if (method == .readlines) null else block orelse return error.NoBlockGiven;
            const lines = array.create(allocator) catch return error.OutOfMemory;
            while (try socketReadLine(object, env, allocator)) |line| {
                if (b) |closure| {
                    _ = try invokeClosureValues(closure, &.{.{ .string = line }}, allocator, writer);
                } else {
                    lines.append(allocator, .{ .string = line }) catch return error.OutOfMemory;
                }
            }
            return if (b == null) .{ .array = lines } else .{ .object = object };
        },
        .write, .print, .puts, .@"<<", .send => {
            if (method == .@"<<") try expectArity(args, 1, 1);
            // `send(mesg, flags)`; flags are accepted and ignored.
            if (method == .send) try expectArity(args, 1, 2);
            const parts = if (method == .send) args[0..1] else args;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(allocator);
            if (method == .puts) {
                if (parts.len == 0) out.append(allocator, '\n') catch return error.OutOfMemory;
                for (parts) |arg| try appendPutsLine(&out, arg, allocator);
            } else {
                for (parts) |arg| out.appendSlice(allocator, try valueToS(arg, allocator)) catch return error.OutOfMemory;
            }
            try socketWrite(object, out.items, env, allocator);
            return switch (method) {
                .write, .send => .{ .integer = @intCast(out.items.len) },
                .@"<<" => .{ .object = object },
                else => .{ .nil = {} },
            };
        },
        .@"eof?", .eof => {
            // Blocks until data arrives or the peer closes.
            try expectArity(args, 0, 0);
            if ((try specialGet(object, "rbuf")).string.len > 0) return .{ .boolean = false };
            return .{ .boolean = !try fillSocketBuffer(object, env, allocator) };
        },
        .close_read, .close_write, .shutdown => {
            // `shutdown(how = :RDWR)`, with `how` a symbol or `0`/`1`/`2`.
            try expectArity(args, 0, if (method == .shutdown) 1 else 0);
            const how: std.Io.net.ShutdownHow = switch (method) {
                .close_read => .recv,
                .close_write => .send,
                else => if (args.len == 0) .both else switch (args[0]) {
                    .integer => |i| switch (i) {
                        0 => .recv,
                        1 => .send,
                        2 => .both,
                        else => return error.ArgumentError,
                    },
                    .symbol, .string => blk: {
                        const s = if (args[0] == .symbol) args[0].symbol else args[0].string;
                        const bare = if (std.mem.startsWith(u8, s, "SHUT_")) s[5..] else s;
                        if (std.mem.eql(u8, bare, "RD")) break :blk .recv;
                        if (std.mem.eql(u8, bare, "WR")) break :blk .send;
                        if (std.mem.eql(u8, bare, "RDWR")) break :blk .both;
                        return error.ArgumentError;
                    },
                    else => return error.TypeMismatch,
                },
            };
            sockets.shutdown(io, handle, how) catch |err| return socketIoError(env, allocator, err);
            return if (method == .shutdown) .{ .integer = 0 } else .{ .nil = {} };
        },
        .flush => {
            // Writes are unbuffered.
            try expectArity(args, 0, 0);
            return .{ .object = object };
        },
        .sync => {
            try expectArity(args, 0, 0);
            return .{ .boolean = true };
        },
        .@"sync=" => {
            try expectArity(args, 1, 1);
            return args[0];
        },
        else => return null,
    }
}

/// A `TCPServer` instance method.
fn evalServerCall(object: *value.Object, method: SocketMethod, args: []const Value, env: *Environment, allocator: std.mem.Allocator) EvalError!?Value {
    const handle = socketHandle(object).?;
    switch (method) {
        .fileno, .to_i => {
            try expectArity(args, 0, 0);
            return .{ .integer = handle };
        },
        .addr => {
            try expectArity(args, 0, 1);
            const local = sockets.localAddress(handle) catch |err| return socketIoError(env, allocator, err);
            return try addressArray(allocator, local);
        },
        .accept => {
            // Blocks until a client connects; returns a `TCPSocket`.
            try expectArity(args, 0, 0);
            const socket = sockets.accept(fileIo(env), handle) catch |err| return socketIoError(env, allocator, err);
            const client = try socketObject(env, allocator, "TCPSocket", socket.handle);
            try setSocketPeer(client, allocator, socket.address);
            return .{ .object = client };
        },
        .listen => {
            // The backlog is fixed when the server is created.
            try expectArity(args, 1, 1);
            _ = try expectInteger(args[0]);
            return .{ .integer = 0 };
        },
        else => return null,
    }
}

/// The handle of a `UDPSocket`, first binding it to an ephemeral port on
/// the wildcard address when it has no socket yet (as the OS does for an
/// unbound socket's first `send`).
fn udpHandle(object: *value.Object, env: *Environment, allocator: std.mem.Allocator) EvalError!sockets.Handle {
    if (socketHandle(object)) |handle| return handle;
    const family = sockets.Family.fromConstant((try specialGet(object, "family")).integer).?;
    const socket = sockets.bindUdp(fileIo(env), sockets.unspecified(family, 0)) catch |err| return socketIoError(env, allocator, err);
    try specialIvar(object, allocator, "fd", .{ .integer = socket.handle });
    return socket.handle;
}

/// A `UDPSocket` instance method.
fn evalUdpCall(object: *value.Object, method: SocketMethod, args: []const Value, env: *Environment, allocator: std.mem.Allocator) EvalError!?Value {
    const io = fileIo(env);
    const family = sockets.Family.fromConstant((try specialGet(object, "family")).integer).?;
    switch (method) {
        .fileno, .to_i => {
            try expectArity(args, 0, 0);
            return .{ .integer = try udpHandle(object, env, allocator) };
        },
        .bind => {
            // `bind(host, port)`: port `0` picks a free port.
            try expectArity(args, 2, 2);
            if (socketHandle(object) != null) return raiseNamed(env, allocator, "Errno::EINVAL", "Invalid argument", "bind(2)");
            const host = try hostArg(args[0], "");
            const port = try portArg(args[1]);
            const address = try resolveHost(env, allocator, host, port, family);
            const socket = sockets.bindUdp(io, address) catch |err| return socketError(env, allocator, err, "bind(2)", host, port);
            try specialIvar(object, allocator, "fd", .{ .integer = socket.handle });
            return .{ .integer = 0 };
        },
        .connect => {
            // `connect(host, port)` sets the default destination for `send`
            // and makes `peeraddr` available.
            try expectArity(args, 2, 2);
            const host = try hostArg(args[0], "localhost");
            const port = try portArg(args[1]);
            const address = try resolveHost(env, allocator, host, port, family);
            _ = try udpHandle(object, env, allocator);
            try setSocketPeer(object, allocator, address);
            return .{ .integer = 0 };
        },
        .send => {
            // `send(mesg, flags)` to the connected peer, or
            // `send(mesg, flags, host, port)`.
            try expectArity(args, 2, 4);
            if (args.len == 3) return error.ArgumentError;
            const data = try valueToS(args[0], allocator);
            _ = try expectInteger(args[1]);
            var host: []const u8 = undefined;
            var port: u16 = undefined;
            const dest = if (args.len == 4) blk: {
                host = try hostArg(args[2], "localhost");
                port = try portArg(args[3]);
                break :blk try resolveHost(env, allocator, host, port, family);
            } else socketPeer(object) orelse return raiseNamed(env, allocator, "Errno::EDESTADDRREQ", "Destination address required", null);
            if (args.len != 4) {
                host = (try specialGet(object, "peer_host")).string;
                port = dest.getPort();
            }
            const handle = try udpHandle(object, env, allocator);
            sockets.sendTo(io, handle, dest, data) catch |err| return socketError(env, allocator, err, "sendto(2)", host, port);
            return .{ .integer = @intCast(data.len) };
        },
        .recv, .recvfrom => {
            // One datagram, truncated to `maxlen` bytes; `recvfrom` also
            // returns the sender as `[family, port, host, host]`.
            try expectArity(args, 1, 2);
            const maxlen = try lengthArg(args[0]);
            const handle = try udpHandle(object, env, allocator);
            const buffer = allocator.alloc(u8, @max(maxlen, 1)) catch return error.OutOfMemory;
            const datagram = sockets.receive(io, handle, buffer) catch |err| return socketIoError(env, allocator, err);
            const data: Value = .{ .string = datagram.data[0..@min(datagram.data.len, maxlen)] };
            if (method == .recv) return data;
            const pair = array.create(allocator) catch return error.OutOfMemory;
            pair.append(allocator, data) catch return error.OutOfMemory;
            pair.append(allocator, try addressArray(allocator, datagram.from)) catch return error.OutOfMemory;
            return .{ .array = pair };
        },
        .addr => {
            try expectArity(args, 0, 1);
            const handle = socketHandle(object) orelse return try addressArray(allocator, sockets.unspecified(family, 0));
            const local = sockets.localAddress(handle) catch |err| return socketIoError(env, allocator, err);
            return try addressArray(allocator, local);
        },
        .peeraddr => {
            try expectArity(args, 0, 1);
            const peer = socketPeer(object) orelse return socketIoError(env, allocator, error.SocketUnconnected);
            return try addressArray(allocator, peer);
        },
        else => return null,
    }
}

//------------------------------------------------------------------------------
// URI: the URI module and URI::Generic, URI::HTTP, URI::HTTPS
//
// More builtin pseudo-classes: the `URI` module, and `URI::Generic <
// Object`, `URI::HTTP < URI::Generic`, `URI::HTTPS < URI::HTTP`. A URI is a
// special object whose ivars hold its components (`scheme`, `userinfo`,
// `host`, `port`, `path`, `query`, `fragment`, `opaque`: each a String, an
// Integer port, or `nil`). Its class is picked from the scheme when it's
// built and `to_s` is re-rendered from the components, so the setters show
// up in it. Parsing, formatting, resolution, and escaping live in
// `uri.zig`.
//------------------------------------------------------------------------------

fn optionalString(s: ?[]const u8) Value {
    return if (s) |v| .{ .string = v } else .{ .nil = {} };
}

fn ivarString(object: *value.Object, name: []const u8) ?[]const u8 {
    const v = object.ivars.get(name) orelse return null;
    return if (v == .string) v.string else null;
}

/// The kind of URI `object` is, or `null` when it isn't one. Compared by
/// class name (like `pathnamePath`) so `puts`/`p` can render a URI without
/// an environment.
fn uriKindOf(object: *value.Object) ?uris.Kind {
    const kind = uris.Kind.fromClassName(object.class.name) orelse return null;
    return if (object.ivars.get("scheme") != null) kind else null;
}

fn uriFromObject(object: *value.Object) uris.Uri {
    const port = object.ivars.get("port") orelse Value{ .nil = {} };
    return .{
        .scheme = ivarString(object, "scheme"),
        .userinfo = ivarString(object, "userinfo"),
        .host = ivarString(object, "host"),
        .port = if (port == .integer) @intCast(port.integer) else null,
        .path = ivarString(object, "path"),
        .query = ivarString(object, "query"),
        .fragment = ivarString(object, "fragment"),
        .@"opaque" = ivarString(object, "opaque"),
    };
}

/// `object`'s `to_s`, or `null` when it isn't a URI.
fn uriObjectString(object: *value.Object, allocator: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    const kind = uriKindOf(object) orelse return null;
    return try uris.toString(allocator, uriFromObject(object), kind.defaultPort());
}

/// A new URI object for `u`, of the class its scheme selects.
fn uriObject(env: *Environment, allocator: std.mem.Allocator, u: uris.Uri) EvalError!Value {
    const object = try specialObject(env.root(), allocator, uris.kindOf(u.scheme).className());
    try specialIvar(object, allocator, "scheme", optionalString(u.scheme));
    try specialIvar(object, allocator, "userinfo", optionalString(u.userinfo));
    try specialIvar(object, allocator, "host", optionalString(u.host));
    try specialIvar(object, allocator, "port", if (u.port) |p| .{ .integer = p } else .{ .nil = {} });
    try specialIvar(object, allocator, "path", optionalString(u.path));
    try specialIvar(object, allocator, "query", optionalString(u.query));
    try specialIvar(object, allocator, "fragment", optionalString(u.fragment));
    try specialIvar(object, allocator, "opaque", optionalString(u.@"opaque"));
    return .{ .object = object };
}

fn parseUri(env: *Environment, allocator: std.mem.Allocator, text: []const u8) EvalError!uris.Uri {
    return uris.parse(allocator, text) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidUri => raiseNamed(env, allocator, "URI::InvalidURIError", std.fmt.allocPrint(allocator, "bad URI (is not URI?): \"{s}\"", .{text}) catch return error.OutOfMemory, null),
    };
}

/// A URI argument: a URI object, or a String to parse.
fn uriArg(val: Value, env: *Environment, allocator: std.mem.Allocator) EvalError!uris.Uri {
    return switch (val) {
        .string => |s| try parseUri(env, allocator, s),
        .object => |o| if (uriKindOf(o) != null) uriFromObject(o) else error.TypeMismatch,
        else => error.TypeMismatch,
    };
}

/// `base.merge(ref)`: `ref` resolved against the absolute URI `base`.
fn mergeUris(env: *Environment, allocator: std.mem.Allocator, base: uris.Uri, ref: uris.Uri) EvalError!Value {
    const target = uris.resolve(allocator, base, ref) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RelativeBase => return raiseNamed(env, allocator, "URI::BadURIError", "both URI are relative", null),
    };
    return try uriObject(env, allocator, target);
}

/// The URI with its scheme and host downcased and an empty HTTP path
/// made `/`, the form `==` compares.
fn normalizedUri(allocator: std.mem.Allocator, u: uris.Uri) error{OutOfMemory}!uris.Uri {
    var result = u;
    if (u.host) |h| result.host = try std.ascii.allocLowerString(allocator, h);
    if (u.host != null and uris.kindOf(u.scheme) != .generic and u.path != null and u.path.?.len == 0) result.path = "/";
    return result;
}

fn uriEquals(allocator: std.mem.Allocator, object: *value.Object, other: Value) EvalError!bool {
    if (other != .object or uriKindOf(other.object) == null) return false;
    const left = try normalizedUri(allocator, uriFromObject(object));
    const right = try normalizedUri(allocator, uriFromObject(other.object));
    const a = try uris.toString(allocator, left, null);
    const b = try uris.toString(allocator, right, null);
    return std.mem.eql(u8, a, b);
}

/// `uri + ref`, `uri == other`, and `uri != other`.
fn evalUriBinary(op: ast.BinOp, object: *value.Object, right: Value, env: *Environment, allocator: std.mem.Allocator) EvalError!?Value {
    return switch (op) {
        .add => try mergeUris(env, allocator, uriFromObject(object), try uriArg(right, env, allocator)),
        .eq => .{ .boolean = try uriEquals(allocator, object, right) },
        .neq => .{ .boolean = !try uriEquals(allocator, object, right) },
        else => null,
    };
}

fn invalidEncoding(env: *Environment, allocator: std.mem.Allocator, text: []const u8) EvalError {
    return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "invalid %-encoding ({s})", .{text}) catch return error.OutOfMemory, null);
}

fn stringArg(val: Value) EvalError![]const u8 {
    return switch (val) {
        .string => |s| s,
        else => error.TypeMismatch,
    };
}

/// The `key=value` pairs of `URI.encode_www_form`'s argument: a Hash or an
/// Array of `[key, value]` pairs, where an Array value repeats the key and
/// a `nil` value leaves the `=value` off.
fn wwwFormPairs(val: Value, allocator: std.mem.Allocator) EvalError![]uris.Pair {
    var pairs: std.ArrayList(uris.Pair) = .empty;
    const Adder = struct {
        fn add(list: *std.ArrayList(uris.Pair), a: std.mem.Allocator, key: Value, v: Value) EvalError!void {
            const k = try valueToS(key, a);
            switch (v) {
                .array => |items| for (items.items) |item| try add(list, a, key, item),
                .nil => list.append(a, .{ .key = k, .value = null }) catch return error.OutOfMemory,
                else => list.append(a, .{ .key = k, .value = try valueToS(v, a) }) catch return error.OutOfMemory,
            }
        }
    };
    switch (val) {
        .hash => |table| {
            var it = table.entries.iterator();
            while (it.next()) |entry| try Adder.add(&pairs, allocator, hash.decodeKey(entry.key_ptr.*), entry.value_ptr.*);
        },
        .array => |list| for (list.items) |item| {
            if (item != .array or item.array.items.len == 0) return error.TypeMismatch;
            const pair = item.array.items;
            try Adder.add(&pairs, allocator, pair[0], if (pair.len > 1) pair[1] else .{ .nil = {} });
        },
        else => return error.TypeMismatch,
    }
    return pairs.toOwnedSlice(allocator) catch error.OutOfMemory;
}

fn encodeWwwForm(val: Value, allocator: std.mem.Allocator) EvalError![]const u8 {
    return uris.encodeWwwForm(allocator, try wwwFormPairs(val, allocator)) catch error.OutOfMemory;
}

const UriModuleMethod = enum {
    parse,
    join,
    encode_www_form_component,
    decode_www_form_component,
    encode_uri_component,
    decode_uri_component,
    encode_www_form,
    decode_www_form,
    encode,
    escape,
    decode,
    unescape,
};

/// The classes reachable as `URI::<name>`.
const uri_constants = [_][]const u8{ "URI::Generic", "URI::HTTP", "URI::HTTPS", "URI::Error", "URI::InvalidURIError", "URI::InvalidComponentError", "URI::BadURIError" };

/// The superclass of a `URI::`/`Net::` builtin class, when it isn't
/// `Object` (see `getBuiltinClass`).
fn networkSuperclassName(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "URI::HTTP")) return "URI::Generic";
    if (std.mem.eql(u8, name, "URI::HTTPS")) return "URI::HTTP";
    for (uri_constants[4..]) |error_name| if (std.mem.eql(u8, name, error_name)) return "URI::Error";
    if (http.responseSuperclass(name)) |super| return super;
    for (http.request_classes) |rc| if (std.mem.eql(u8, name, rc.name)) return "Net::HTTPRequest";
    if (std.mem.eql(u8, name, "Net::HTTPRequest")) return "Net::HTTPGenericRequest";
    return null;
}

/// Dispatch a class method on `URI` or on a URI class (`URI.parse`,
/// `URI::HTTP.build`, `URI::InvalidURIError`, ...); `null` for any other
/// class or method name.
fn evalUriClassCall(class_obj: *value.Class, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (uris.Kind.fromClassName(class_obj.name)) |kind| {
        if (!isBuiltinClass(env, class_obj, kind.className())) return null;
        return try evalUriKindClassCall(kind, n, env, allocator, writer);
    }
    if (!isBuiltinClass(env, class_obj, "URI")) return null;
    for (uri_constants) |name| {
        if (n.args.len == 0 and std.mem.eql(u8, n.method, name["URI::".len..])) return .{ .class = try getBuiltinClass(env.root(), allocator, name) };
    }
    const method = std.meta.stringToEnum(UriModuleMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .parse => {
            try expectArity(args, 1, 1);
            return try uriObject(env, allocator, try parseUri(env, allocator, try stringArg(args[0])));
        },
        .join => {
            // `URI.join(base, *refs)`: each ref resolved against the result
            // so far.
            try expectArity(args, 1, null);
            var result = try uriArg(args[0], env, allocator);
            for (args[1..]) |arg| {
                const merged = try mergeUris(env, allocator, result, try uriArg(arg, env, allocator));
                result = uriFromObject(merged.object);
            }
            return try uriObject(env, allocator, result);
        },
        .encode_www_form_component, .encode_uri_component, .encode, .escape => {
            try expectArity(args, 1, 2);
            const encoding: uris.Encoding = switch (method) {
                .encode_www_form_component => .www_form,
                .encode_uri_component => .uri_component,
                else => .uri,
            };
            return .{ .string = uris.encode(allocator, try valueToS(args[0], allocator), encoding) catch return error.OutOfMemory };
        },
        .decode_www_form_component, .decode_uri_component, .decode, .unescape => {
            try expectArity(args, 1, 2);
            const text = try stringArg(args[0]);
            const decoding: uris.Decoding = switch (method) {
                .decode_www_form_component => .www_form,
                .decode_uri_component => .uri_component,
                else => .uri,
            };
            const decoded = uris.decode(allocator, text, decoding) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidEncoding => return invalidEncoding(env, allocator, text),
            };
            return .{ .string = decoded };
        },
        .encode_www_form => {
            try expectArity(args, 1, 1);
            return .{ .string = try encodeWwwForm(args[0], allocator) };
        },
        .decode_www_form => {
            // An Array of `[key, value]` pairs.
            try expectArity(args, 1, 1);
            const text = try stringArg(args[0]);
            const pairs = uris.decodeWwwForm(allocator, text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidEncoding => return invalidEncoding(env, allocator, text),
            };
            const list = array.create(allocator) catch return error.OutOfMemory;
            for (pairs) |pair| {
                const two = array.copy(allocator, &.{ .{ .string = pair.key }, .{ .string = pair.value.? } }) catch return error.OutOfMemory;
                list.append(allocator, .{ .array = two }) catch return error.OutOfMemory;
            }
            return .{ .array = list };
        },
    }
}

/// `URI::HTTP.build(host: ..., path: ..., ...)` and `URI::HTTPS.default_port`.
fn evalUriKindClassCall(kind: uris.Kind, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (std.mem.eql(u8, n.method, "default_port")) {
        if (n.args.len != 0) return error.ArgumentError;
        return if (kind.defaultPort()) |p| .{ .integer = p } else .{ .nil = {} };
    }
    if (!std.mem.eql(u8, n.method, "build")) return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    try expectArity(args, 1, 1);
    const table = switch (args[0]) {
        .hash => |t| t,
        else => return error.TypeMismatch,
    };
    var u: uris.Uri = .{ .scheme = switch (kind) {
        .generic => null,
        .http => "http",
        .https => "https",
    } };
    var it = table.entries.iterator();
    while (it.next()) |entry| {
        const key = hash.decodeKey(entry.key_ptr.*);
        const name = switch (key) {
            .symbol, .string => |s| s,
            else => return error.TypeMismatch,
        };
        const v = entry.value_ptr.*;
        if (std.mem.eql(u8, name, "port")) {
            u.port = if (v == .nil) null else try portArg(v);
            continue;
        }
        const s: ?[]const u8 = if (v == .nil) null else try stringArg(v);
        const Component = enum { scheme, userinfo, host, path, query, fragment };
        switch (std.meta.stringToEnum(Component, name) orelse
            return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "unknown URI component: {s}", .{name}) catch return error.OutOfMemory, null)) {
            .scheme => u.scheme = s,
            .userinfo => u.userinfo = s,
            .host => u.host = s,
            .path => u.path = s orelse "",
            .query => u.query = s,
            .fragment => u.fragment = s,
        }
    }
    if (u.port == null) u.port = kind.defaultPort();
    const object = try uriObject(env, allocator, u);
    // `build` keeps the receiver's class even for a scheme it wouldn't pick.
    object.object.class = try getBuiltinClass(env.root(), allocator, kind.className());
    return object;
}

const UriMethod = enum {
    scheme,
    userinfo,
    user,
    password,
    host,
    hostname,
    port,
    path,
    query,
    fragment,
    @"opaque",
    request_uri,
    default_port,
    @"absolute?",
    absolute,
    @"relative?",
    @"hierarchical?",
    to_s,
    inspect,
    @"==",
    merge,
    @"+",
    normalize,
    @"scheme=",
    @"userinfo=",
    @"host=",
    @"hostname=",
    @"port=",
    @"path=",
    @"query=",
    @"fragment=",
};

/// Dispatch an instance method on a URI object; `null` for any other
/// object or method name.
fn evalUriObjectCall(object: *value.Object, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const kind = uriKindOf(object) orelse return null;
    if (!isBuiltinClass(env, object.class, kind.className())) return null;
    const method = std.meta.stringToEnum(UriMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const u = uriFromObject(object);
    const is_setter = n.method[n.method.len - 1] == '=' and method != .@"==";
    const arity: usize = switch (method) {
        .merge, .@"+", .@"==" => 1,
        else => @intFromBool(is_setter),
    };
    try expectArity(args, arity, arity);
    if (is_setter) {
        const component = n.method[0 .. n.method.len - 1];
        const new_value: Value = switch (method) {
            .@"port=" => if (args[0] == .nil) .{ .nil = {} } else .{ .integer = try portArg(args[0]) },
            .@"scheme=" => if (args[0] == .nil) .{ .nil = {} } else .{ .string = std.ascii.allocLowerString(allocator, try stringArg(args[0])) catch return error.OutOfMemory },
            .@"hostname=" => blk: {
                // An IPv6 address gets the brackets `host` keeps.
                const h = try stringArg(args[0]);
                const needs_brackets = std.mem.indexOfScalar(u8, h, ':') != null and !std.mem.startsWith(u8, h, "[");
                break :blk .{ .string = if (needs_brackets) std.fmt.allocPrint(allocator, "[{s}]", .{h}) catch return error.OutOfMemory else h };
            },
            .@"path=" => .{ .string = if (args[0] == .nil) "" else try stringArg(args[0]) },
            else => if (args[0] == .nil) .{ .nil = {} } else .{ .string = try stringArg(args[0]) },
        };
        try specialIvar(object, allocator, if (method == .@"hostname=") "host" else component, new_value);
        return args[0];
    }
    switch (method) {
        .scheme, .userinfo, .host, .path, .query, .fragment, .@"opaque" => return object.ivars.get(n.method).?,
        .port => return object.ivars.get("port").?,
        .user, .password => {
            const info = u.userinfo orelse return .{ .nil = {} };
            const colon = std.mem.indexOfScalar(u8, info, ':');
            if (method == .user) return .{ .string = info[0 .. colon orelse info.len] };
            return if (colon) |i| .{ .string = info[i + 1 ..] } else .{ .nil = {} };
        },
        .hostname => return optionalString(u.hostname()),
        .request_uri => {
            if (kind == .generic) return null;
            return .{ .string = uris.requestUri(allocator, u) catch return error.OutOfMemory };
        },
        .default_port => return if (kind.defaultPort()) |p| .{ .integer = p } else .{ .nil = {} },
        .@"absolute?", .absolute => return .{ .boolean = u.isAbsolute() },
        .@"relative?" => return .{ .boolean = !u.isAbsolute() },
        .@"hierarchical?" => return .{ .boolean = u.path != null },
        .to_s => return .{ .string = uris.toString(allocator, u, kind.defaultPort()) catch return error.OutOfMemory },
        .inspect => {
            const text = uris.toString(allocator, u, kind.defaultPort()) catch return error.OutOfMemory;
            return .{ .string = std.fmt.allocPrint(allocator, "#<{s} {s}>", .{ kind.className(), text }) catch return error.OutOfMemory };
        },
        .@"==" => return .{ .boolean = try uriEquals(allocator, object, args[0]) },
        .merge, .@"+" => return try mergeUris(env, allocator, u, try uriArg(args[0], env, allocator)),
        .normalize => {
            const result = try uriObject(env, allocator, normalizedUri(allocator, u) catch return error.OutOfMemory);
            result.object.class = object.class;
            return result;
        },
        else => unreachable,
    }
}

//------------------------------------------------------------------------------
// Net::HTTP
//
// `Net` is a builtin module holding `Net::HTTP` (a client for one host and
// port), the request classes `Net::HTTP::Get`/`Post`/`Put`/`Delete`/
// `Patch`/`Head`/`Options` (under `Net::HTTPRequest <
// Net::HTTPGenericRequest`), and the response classes `Net::HTTPOK`,
// `Net::HTTPNotFound`, ... (under their status families and
// `Net::HTTPResponse`). Requests and responses keep their headers in a
// `headers` ivar: a Hash of lowercased names to Arrays of values, which is
// what `to_hash` returns. Each request opens its own connection (see
// `http.zig`), so `start`/`finish` only track whether the session is open,
// and the timeouts are stored but not enforced.
//------------------------------------------------------------------------------

/// Where a request goes.
const HttpTarget = struct { use_ssl: bool, host: []const u8, port: u16 };

/// The exception classes reachable as `Net::<name>`, besides the response
/// classes.
const net_constants = [_][]const u8{
    "Net::HTTP",        "Net::HTTPGenericRequest", "Net::HTTPRequest",         "Net::HTTPBadResponse",
    "Net::HTTPError",   "Net::HTTPRetriableError", "Net::HTTPClientException", "Net::HTTPFatalError",
    "Net::OpenTimeout", "Net::ReadTimeout",
};

fn isRequestObject(env: *Environment, object: *value.Object) ?http.RequestClass {
    for (http.request_classes) |rc| if (isBuiltinClass(env, object.class, rc.name)) return rc;
    return null;
}

fn isResponseObject(env: *Environment, object: *value.Object) bool {
    return http.responseSuperclass(object.class.name) != null and isBuiltinClass(env, object.class, object.class.name);
}

/// Add `val` to header `name` (matched case-insensitively) in `table`,
/// replacing any values it had when `replace`.
fn addHeaderField(table: *value.Hash, allocator: std.mem.Allocator, name: []const u8, val: []const u8, replace: bool) EvalError!void {
    const key: Value = .{ .string = std.ascii.allocLowerString(allocator, name) catch return error.OutOfMemory };
    if (!replace) {
        if (hash.get(table, allocator, key) catch |err| return mapHashError(err)) |existing| {
            existing.array.append(allocator, .{ .string = val }) catch return error.OutOfMemory;
            return;
        }
    }
    const values = array.copy(allocator, &.{.{ .string = val }}) catch return error.OutOfMemory;
    _ = hash.set(table, allocator, key, .{ .array = values }) catch |err| return mapHashError(err);
}

/// Header `name`'s values joined by `", "` (Ruby's `[]`), or `null`.
fn headerValue(table: *value.Hash, allocator: std.mem.Allocator, name: []const u8) EvalError!?[]const u8 {
    const key: Value = .{ .string = std.ascii.allocLowerString(allocator, name) catch return error.OutOfMemory };
    const values = (hash.get(table, allocator, key) catch |err| return mapHashError(err)) orelse return null;
    const joined = array.join(allocator, values.array.items, ", ") catch return error.OutOfMemory;
    return joined.string;
}

fn headerTable(object: *value.Object) EvalError!*value.Hash {
    return (try specialGet(object, "headers")).hash;
}

/// `content-type` becomes `Content-Type`, as Ruby sends header names.
fn capitalizeHeaderName(allocator: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    const out = try allocator.dupe(u8, name);
    var start = true;
    for (out) |*c| {
        c.* = if (start) std.ascii.toUpper(c.*) else c.*;
        start = c.* == '-';
    }
    return out;
}

/// Set every header in the Hash `headers` (String or Symbol names) on
/// `table`, replacing what was there.
fn setHeaders(table: *value.Hash, allocator: std.mem.Allocator, headers: Value) EvalError!void {
    switch (headers) {
        .nil => {},
        .hash => |given| {
            var it = given.entries.iterator();
            while (it.next()) |entry| {
                const name = try valueToS(hash.decodeKey(entry.key_ptr.*), allocator);
                try addHeaderField(table, allocator, name, try valueToS(entry.value_ptr.*, allocator), true);
            }
        },
        else => return error.TypeMismatch,
    }
}

/// A new `Net::HTTP::Get`-style request for `target_arg`, a path String or
/// a URI (whose host also becomes the `Host` header).
fn requestObject(env: *Environment, allocator: std.mem.Allocator, rc: http.RequestClass, target_arg: Value, headers: Value) EvalError!Value {
    var path: []const u8 = undefined;
    var host_header: ?[]const u8 = null;
    switch (target_arg) {
        .string => |s| path = s,
        .object => |o| {
            const kind = uriKindOf(o) orelse return error.TypeMismatch;
            const u = uriFromObject(o);
            if (kind == .generic or u.host == null) return raiseNamed(env, allocator, "ArgumentError", "not an HTTP URI", null);
            path = uris.requestUri(allocator, u) catch return error.OutOfMemory;
            host_header = if (u.port == null or u.port == kind.defaultPort())
                u.host.?
            else
                std.fmt.allocPrint(allocator, "{s}:{d}", .{ u.host.?, u.port.? }) catch return error.OutOfMemory;
        },
        else => return error.TypeMismatch,
    }
    if (path.len == 0) return raiseNamed(env, allocator, "ArgumentError", "HTTP request path is empty", null);
    if (path[0] != '/') return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "HTTP request path must start with \"/\": {s}", .{path}) catch return error.OutOfMemory, null);

    const object = try specialObject(env.root(), allocator, rc.name);
    try specialIvar(object, allocator, "method", .{ .string = @tagName(rc.method) });
    try specialIvar(object, allocator, "path", .{ .string = path });
    try specialIvar(object, allocator, "body", .{ .nil = {} });
    try specialIvar(object, allocator, "uri", if (target_arg == .object) target_arg else .{ .nil = {} });
    const table = hash.create(allocator) catch return error.OutOfMemory;
    // Ruby's defaults; the client decodes a gzip or deflate reply.
    try addHeaderField(table, allocator, "accept-encoding", "gzip;q=1.0,deflate;q=0.6,identity;q=0.3", true);
    try addHeaderField(table, allocator, "accept", "*/*", true);
    try addHeaderField(table, allocator, "user-agent", "Ruby", true);
    if (host_header) |h| try addHeaderField(table, allocator, "host", h, true);
    try setHeaders(table, allocator, headers);
    try specialIvar(object, allocator, "headers", .{ .hash = table });
    return .{ .object = object };
}

/// Raise the Ruby exception for a failed request to `target`.
fn httpError(env: *Environment, allocator: std.mem.Allocator, err: http.Error, target: HttpTarget) EvalError {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidHeader => return raiseNamed(env, allocator, "ArgumentError", "header field names and values cannot include CR/LF", null),
        error.InvalidUrl => return raiseNamed(env, allocator, "ArgumentError", "invalid HTTP request path", null),
        else => {},
    }
    const name = @errorName(err);
    if (std.mem.startsWith(u8, name, "Tls") or std.mem.startsWith(u8, name, "Certificate")) {
        return raiseNamed(env, allocator, "OpenSSL::SSL::SSLError", name, null);
    }
    const errno = sockets.errnoFor(err);
    // `errnoFor` falls back to the bare error name for anything that isn't
    // a network failure.
    if (std.mem.eql(u8, errno.message, name)) return raiseNamed(env, allocator, "Net::HTTPBadResponse", name, null);
    const reason = if (std.mem.eql(u8, errno.class_name, "SocketError"))
        errno.message
    else
        std.fmt.allocPrint(allocator, "{s} - connect(2) for \"{s}\" port {d}", .{ errno.message, target.host, target.port }) catch return error.OutOfMemory;
    const message = std.fmt.allocPrint(allocator, "Failed to open TCP connection to {s}:{d} ({s})", .{ target.host, target.port, reason }) catch return error.OutOfMemory;
    return raiseNamed(env, allocator, errno.class_name, message, null);
}

/// Send the request object `request` to `target`, with `body_override`
/// (the `body` argument of `request`/`post`/...) in place of its own body,
/// and return the response object.
fn sendRequest(env: *Environment, allocator: std.mem.Allocator, target: HttpTarget, request: *value.Object, body_override: ?[]const u8) EvalError!Value {
    const rc = isRequestObject(env, request).?;
    const path = (try specialGet(request, "path")).string;
    const body = body_override orelse ivarString(request, "body");
    const table = try headerTable(request);
    if (body != null and rc.has_body and (try headerValue(table, allocator, "content-type")) == null) {
        try addHeaderField(table, allocator, "content-type", "application/x-www-form-urlencoded", true);
    }

    var headers: std.ArrayList(http.Header) = .empty;
    var it = table.entries.iterator();
    while (it.next()) |entry| {
        const name = hash.decodeKey(entry.key_ptr.*).string;
        const joined = array.join(allocator, entry.value_ptr.array.items, ", ") catch return error.OutOfMemory;
        headers.append(allocator, .{ .name = capitalizeHeaderName(allocator, name) catch return error.OutOfMemory, .value = joined.string }) catch return error.OutOfMemory;
    }

    const bracketed = std.mem.indexOfScalar(u8, target.host, ':') != null and target.host[0] != '[';
    const url = std.fmt.allocPrint(allocator, "{s}://{s}{s}{s}:{d}{s}", .{
        if (target.use_ssl) "https" else "http",
        if (bracketed) "[" else "",
        target.host,
        if (bracketed) "]" else "",
        target.port,
        path,
    }) catch return error.OutOfMemory;
    const response = http.perform(allocator, fileIo(env), .{
        .method = rc.method,
        .url = url,
        .headers = headers.items,
        .body = body,
    }) catch |err| return httpError(env, allocator, err, target);
    return try responseObject(env, allocator, response, rc.method);
}

fn responseObject(env: *Environment, allocator: std.mem.Allocator, response: http.Response, method: http.Method) EvalError!Value {
    const object = try specialObject(env.root(), allocator, http.responseClass(response.code).name);
    try specialIvar(object, allocator, "code", .{ .string = std.fmt.allocPrint(allocator, "{d}", .{response.code}) catch return error.OutOfMemory });
    try specialIvar(object, allocator, "message", .{ .string = response.message });
    try specialIvar(object, allocator, "http_version", .{ .string = response.http_version });
    try specialIvar(object, allocator, "body", if (method == .HEAD) .{ .nil = {} } else .{ .string = response.body });
    const table = hash.create(allocator) catch return error.OutOfMemory;
    for (response.headers) |header| {
        // A decoded body no longer matches its encoding or length.
        if (response.decoded and (std.ascii.eqlIgnoreCase(header.name, "content-encoding") or std.ascii.eqlIgnoreCase(header.name, "content-length"))) continue;
        try addHeaderField(table, allocator, header.name, header.value, false);
    }
    try specialIvar(object, allocator, "headers", .{ .hash = table });
    return .{ .object = object };
}

fn netHttpObject(env: *Environment, allocator: std.mem.Allocator, target: HttpTarget) EvalError!*value.Object {
    const object = try specialObject(env.root(), allocator, "Net::HTTP");
    try specialIvar(object, allocator, "address", .{ .string = target.host });
    try specialIvar(object, allocator, "port", .{ .integer = target.port });
    try specialIvar(object, allocator, "use_ssl", .{ .boolean = target.use_ssl });
    try specialIvar(object, allocator, "started", .{ .boolean = false });
    try specialIvar(object, allocator, "open_timeout", .{ .integer = 60 });
    try specialIvar(object, allocator, "read_timeout", .{ .integer = 60 });
    try specialIvar(object, allocator, "write_timeout", .{ .integer = 60 });
    return object;
}

fn netHttpTarget(object: *value.Object) EvalError!HttpTarget {
    return .{
        .use_ssl = (try specialGet(object, "use_ssl")).boolean,
        .host = (try specialGet(object, "address")).string,
        .port = @intCast((try specialGet(object, "port")).integer),
    };
}

/// Where a URI points, as `Net::HTTP.get(uri)` connects: HTTPS for an
/// `https` scheme, at the URI's port.
fn uriTarget(env: *Environment, allocator: std.mem.Allocator, u: uris.Uri) EvalError!HttpTarget {
    const kind = uris.kindOf(u.scheme);
    const host = u.hostname() orelse return raiseNamed(env, allocator, "ArgumentError", "URI has no host", null);
    if (kind == .generic) return raiseNamed(env, allocator, "ArgumentError", "not an HTTP URI", null);
    return .{ .use_ssl = kind == .https, .host = host, .port = u.port orelse kind.defaultPort().? };
}

/// Run `block` with `object` as an open session, closing it afterward
/// however the block exits; without a block, just open it.
fn withHttpSession(object: *value.Object, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if ((try specialGet(object, "started")).boolean) return raiseNamed(env, allocator, "IOError", "HTTP session already opened", null);
    try specialIvar(object, allocator, "started", .{ .boolean = true });
    const b = block orelse return .{ .object = object };
    defer specialIvar(object, allocator, "started", .{ .boolean = false }) catch {};
    return invokeClosureValues(b, &.{.{ .object = object }}, allocator, writer);
}

/// The target, path, and optional headers of a `Net::HTTP.get`-style call:
/// `(uri[, headers])` or `(host, path[, port])`.
const ClassRequest = struct { target: HttpTarget, path: []const u8, headers: Value };

fn classRequestArgs(args: []const Value, env: *Environment, allocator: std.mem.Allocator) EvalError!ClassRequest {
    try expectArity(args, 1, 3);
    if (args[0] == .object) {
        try expectArity(args, 1, 2);
        const u = try uriArg(args[0], env, allocator);
        return .{
            .target = try uriTarget(env, allocator, u),
            .path = uris.requestUri(allocator, u) catch return error.OutOfMemory,
            .headers = if (args.len == 2) args[1] else .{ .nil = {} },
        };
    }
    try expectArity(args, 2, 3);
    return .{
        .target = .{ .use_ssl = false, .host = try stringArg(args[0]), .port = if (args.len == 3 and args[2] != .nil) try portArg(args[2]) else 80 },
        .path = try stringArg(args[1]),
        .headers = .{ .nil = {} },
    };
}

/// Build and send one request of class `rc` to `target`.
fn performRequest(env: *Environment, allocator: std.mem.Allocator, target: HttpTarget, rc: http.RequestClass, path: Value, body: ?Value, headers: Value) EvalError!Value {
    const request = try requestObject(env, allocator, rc, path, headers);
    const body_bytes: ?[]const u8 = if (body) |b| (if (b == .nil) null else try valueToS(b, allocator)) else null;
    return try sendRequest(env, allocator, target, request.object, body_bytes);
}

const NetHttpClassMethod = enum {
    new,
    start,
    get,
    get_response,
    get_print,
    post,
    post_form,
    put,
    default_port,
    http_default_port,
    https_default_port,
};

/// Dispatch a class method on `Net`, `Net::HTTP`, or a request class
/// (`Net::HTTP.get`, `Net::HTTP::Post.new`, `Net::HTTPSuccess`, ...);
/// `null` for any other class or method name.
fn evalNetClassCall(class_obj: *value.Class, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const root = env.root();
    if (isBuiltinClass(env, class_obj, "Net")) {
        if (n.args.len != 0) return null;
        const full_name = for (net_constants) |name| {
            if (std.mem.eql(u8, n.method, name["Net::".len..])) break name;
        } else http.responseClassNamed(n.method) orelse return null;
        return .{ .class = try getBuiltinClass(root, allocator, full_name) };
    }
    for (http.request_classes) |rc| {
        if (!isBuiltinClass(env, class_obj, rc.name)) continue;
        if (!std.mem.eql(u8, n.method, "new")) return null;
        // `Net::HTTP::Get.new(path_or_uri, headers = nil)`
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        try expectArity(args, 1, 2);
        return try requestObject(env, allocator, rc, args[0], if (args.len == 2) args[1] else .{ .nil = {} });
    }
    if (!isBuiltinClass(env, class_obj, "Net::HTTP")) return null;
    if (n.args.len == 0) if (http.requestClass(n.method, null)) |rc| return .{ .class = try getBuiltinClass(root, allocator, rc.name) };
    const method = std.meta.stringToEnum(NetHttpClassMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .default_port, .http_default_port, .https_default_port => {
            try expectArity(args, 0, 0);
            return .{ .integer = if (method == .https_default_port) 443 else 80 };
        },
        .new, .start => {
            // `Net::HTTP.new(address, port = 80)`; `start` also takes an
            // options Hash (`use_ssl:`, `open_timeout:`, `read_timeout:`)
            // and, with a block, closes the session after it.
            try expectArity(args, 1, 3);
            const options: ?*value.Hash = if (method == .start and args[args.len - 1] == .hash) args[args.len - 1].hash else null;
            const positional = args[0 .. args.len - @intFromBool(options != null)];
            try expectArity(positional, 1, 2);
            var use_ssl = false;
            if (options) |table| {
                if (hash.get(table, allocator, .{ .symbol = "use_ssl" }) catch |err| return mapHashError(err)) |v| use_ssl = v.isTruthy();
            }
            const port: u16 = if (positional.len == 2 and positional[1] != .nil) try portArg(positional[1]) else if (use_ssl) 443 else 80;
            const object = try netHttpObject(env, allocator, .{ .use_ssl = use_ssl, .host = try stringArg(positional[0]), .port = port });
            if (options) |table| {
                for ([_][]const u8{ "open_timeout", "read_timeout", "write_timeout" }) |name| {
                    if (hash.get(table, allocator, .{ .symbol = name }) catch |err| return mapHashError(err)) |v| try specialIvar(object, allocator, name, v);
                }
            }
            if (method == .new) return .{ .object = object };
            return try withHttpSession(object, block, env, allocator, writer);
        },
        .get, .get_response, .get_print => {
            const req = try classRequestArgs(args, env, allocator);
            const response = try performRequest(env, allocator, req.target, http.requestClass("Get", null).?, .{ .string = req.path }, null, req.headers);
            const body = (try specialGet(response.object, "body")).string;
            switch (method) {
                .get => return .{ .string = body },
                .get_print => {
                    writer.writeAll(body) catch return error.WriteFailed;
                    return .{ .nil = {} };
                },
                else => {
                    if (block) |b| _ = try invokeClosureValues(b, &.{response}, allocator, writer);
                    return response;
                },
            }
        },
        .post, .put, .post_form => {
            // `Net::HTTP.post(uri, data, headers = nil)`,
            // `Net::HTTP.post_form(uri, params)`
            try expectArity(args, 2, if (method == .post_form) 2 else 3);
            const u = try uriArg(args[0], env, allocator);
            const target = try uriTarget(env, allocator, u);
            const path: Value = .{ .string = uris.requestUri(allocator, u) catch return error.OutOfMemory };
            const body: Value = if (method == .post_form) .{ .string = try encodeWwwForm(args[1], allocator) } else args[1];
            const rc = http.requestClass(if (method == .put) "Put" else "Post", null).?;
            return try performRequest(env, allocator, target, rc, path, body, if (args.len == 3) args[2] else .{ .nil = {} });
        },
    }
}

const NetHttpMethod = enum {
    address,
    port,
    @"use_ssl?",
    @"use_ssl=",
    start,
    @"started?",
    @"active?",
    finish,
    open_timeout,
    read_timeout,
    write_timeout,
    @"open_timeout=",
    @"read_timeout=",
    @"write_timeout=",
    get,
    head,
    delete,
    options,
    post,
    put,
    patch,
    request,
    request_get,
    request_head,
    request_post,
    request_put,
    send_request,
    inspect,
};

/// Dispatch an instance method on a `Net::HTTP` session; `null` for any
/// other object or method name.
fn evalNetHttpObjectCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (!isBuiltinClass(env, object.class, "Net::HTTP")) return null;
    const method = std.meta.stringToEnum(NetHttpMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const target = try netHttpTarget(object);
    switch (method) {
        .address, .port, .open_timeout, .read_timeout, .write_timeout => {
            try expectArity(args, 0, 0);
            return try specialGet(object, n.method);
        },
        .@"use_ssl?" => {
            try expectArity(args, 0, 0);
            return try specialGet(object, "use_ssl");
        },
        .@"started?", .@"active?" => {
            try expectArity(args, 0, 0);
            return try specialGet(object, "started");
        },
        .@"use_ssl=", .@"open_timeout=", .@"read_timeout=", .@"write_timeout=" => {
            try expectArity(args, 1, 1);
            const name = n.method[0 .. n.method.len - 1];
            try specialIvar(object, allocator, name, if (method == .@"use_ssl=") .{ .boolean = args[0].isTruthy() } else args[0]);
            return args[0];
        },
        .start => {
            try expectArity(args, 0, 0);
            return try withHttpSession(object, block, env, allocator, writer);
        },
        .finish => {
            try expectArity(args, 0, 0);
            if (!(try specialGet(object, "started")).boolean) return raiseNamed(env, allocator, "IOError", "HTTP session not yet started", null);
            try specialIvar(object, allocator, "started", .{ .boolean = false });
            return .{ .nil = {} };
        },
        .inspect => {
            try expectArity(args, 0, 0);
            return .{ .string = try netHttpInspect(object, allocator) };
        },
        .get, .head, .delete, .options, .request_get, .request_head => {
            // `get(path, headers = nil)`; a block gets the body.
            try expectArity(args, 1, 2);
            const rc = http.requestClass(switch (method) {
                .get, .request_get => "Get",
                .head, .request_head => "Head",
                .delete => "Delete",
                else => "Options",
            }, null).?;
            const response = try performRequest(env, allocator, target, rc, args[0], null, if (args.len == 2) args[1] else .{ .nil = {} });
            return try yieldResponse(response, block, method == .get or method == .request_get, allocator, writer);
        },
        .post, .put, .patch, .request_post, .request_put => {
            // `post(path, data, headers = nil)`
            try expectArity(args, 2, 3);
            const rc = http.requestClass(switch (method) {
                .post, .request_post => "Post",
                .put, .request_put => "Put",
                else => "Patch",
            }, null).?;
            const response = try performRequest(env, allocator, target, rc, args[0], args[1], if (args.len == 3) args[2] else .{ .nil = {} });
            return try yieldResponse(response, block, method == .post, allocator, writer);
        },
        .send_request => {
            // `send_request(name, path, data = nil, headers = nil)`
            try expectArity(args, 2, 4);
            const name = std.ascii.allocUpperString(allocator, try stringArg(args[0])) catch return error.OutOfMemory;
            const http_method = std.meta.stringToEnum(http.Method, name) orelse return raiseNamed(env, allocator, "ArgumentError", "unknown HTTP method", null);
            const rc = http.requestClass(null, http_method) orelse return raiseNamed(env, allocator, "ArgumentError", "unknown HTTP method", null);
            const body: ?Value = if (args.len >= 3) args[2] else null;
            return try performRequest(env, allocator, target, rc, args[1], body, if (args.len == 4) args[3] else .{ .nil = {} });
        },
        .request => {
            // `request(req, body = nil) { |response| ... }`
            try expectArity(args, 1, 2);
            if (args[0] != .object or isRequestObject(env, args[0].object) == null) return error.TypeMismatch;
            const body: ?[]const u8 = if (args.len == 2 and args[1] != .nil) try valueToS(args[1], allocator) else null;
            const response = try sendRequest(env, allocator, target, args[0].object, body);
            return try yieldResponse(response, block, false, allocator, writer);
        },
    }
}

/// Pass `response` to `block`: its body for `get`/`post`, which stream the
/// body to a block, or the response itself for `request` and the
/// `request_*` methods. Returns `response` either way.
fn yieldResponse(response: Value, block: ?*value.Closure, yields_body: bool, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const b = block orelse return response;
    const arg = if (yields_body) try specialGet(response.object, "body") else response;
    _ = try invokeClosureValues(b, &.{arg}, allocator, writer);
    return response;
}

const HttpMessageMethod = enum {
    // Requests and responses.
    @"[]",
    @"[]=",
    add_field,
    delete,
    @"key?",
    get_fields,
    each_header,
    each,
    each_name,
    each_key,
    to_hash,
    content_type,
    @"content_type=",
    set_content_type,
    content_length,
    body,
    inspect,
    // Requests.
    method,
    path,
    uri,
    @"body=",
    set_form_data,
    @"form_data=",
    basic_auth,
    @"request_body_permitted?",
    @"response_body_permitted?",
    // Responses.
    code,
    message,
    msg,
    http_version,
    entity,
    read_body,
    header,
    value,
};

/// Dispatch an instance method on a request (`Net::HTTP::Get`, ...) or a
/// response (`Net::HTTPOK`, ...); `null` for any other object or method.
fn evalHttpMessageCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const request_class = isRequestObject(env, object);
    if (request_class == null and !isResponseObject(env, object)) return null;
    const method = std.meta.stringToEnum(HttpMessageMethod, n.method) orelse return null;
    const is_request = request_class != null;
    // The enum lists shared methods, then request-only, then response-only.
    if (@intFromEnum(method) >= @intFromEnum(HttpMessageMethod.method) and @intFromEnum(method) < @intFromEnum(HttpMessageMethod.code) and !is_request) return null;
    if (@intFromEnum(method) >= @intFromEnum(HttpMessageMethod.code) and is_request) return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const table = try headerTable(object);
    switch (method) {
        .@"[]" => {
            try expectArity(args, 1, 1);
            return optionalString(try headerValue(table, allocator, try valueToS(args[0], allocator)));
        },
        .@"[]=", .add_field => {
            // `req["X-A"] = v` replaces (`nil` removes); `add_field` appends.
            try expectArity(args, 2, 2);
            const name = try valueToS(args[0], allocator);
            if (args[1] == .nil) {
                const key: Value = .{ .string = std.ascii.allocLowerString(allocator, name) catch return error.OutOfMemory };
                _ = hash.delete(table, allocator, key) catch |err| return mapHashError(err);
                return args[1];
            }
            const val = try valueToS(args[1], allocator);
            if (!http.validHeader(.{ .name = name, .value = val })) return raiseNamed(env, allocator, "ArgumentError", "header field names and values cannot include CR/LF", null);
            try addHeaderField(table, allocator, name, val, method == .@"[]=");
            return args[1];
        },
        .delete => {
            // The removed values, or `nil`.
            try expectArity(args, 1, 1);
            const key: Value = .{ .string = std.ascii.allocLowerString(allocator, try valueToS(args[0], allocator)) catch return error.OutOfMemory };
            return (hash.delete(table, allocator, key) catch |err| return mapHashError(err)) orelse .{ .nil = {} };
        },
        .@"key?" => {
            try expectArity(args, 1, 1);
            return .{ .boolean = (try headerValue(table, allocator, try valueToS(args[0], allocator))) != null };
        },
        .get_fields => {
            try expectArity(args, 1, 1);
            const key: Value = .{ .string = std.ascii.allocLowerString(allocator, try valueToS(args[0], allocator)) catch return error.OutOfMemory };
            const values = (hash.get(table, allocator, key) catch |err| return mapHashError(err)) orelse return .{ .nil = {} };
            return .{ .array = array.copy(allocator, values.array.items) catch return error.OutOfMemory };
        },
        .each_header, .each, .each_name, .each_key => {
            // `each_header { |name, value| }`, values joined by `", "`.
            try expectArity(args, 0, 0);
            const b = block orelse return error.NoBlockGiven;
            var it = table.entries.iterator();
            while (it.next()) |entry| {
                const name = hash.decodeKey(entry.key_ptr.*);
                if (method == .each_name or method == .each_key) {
                    _ = try invokeClosureValues(b, &.{name}, allocator, writer);
                } else {
                    const joined = array.join(allocator, entry.value_ptr.array.items, ", ") catch return error.OutOfMemory;
                    _ = try invokeClosureValues(b, &.{ name, joined }, allocator, writer);
                }
            }
            return .{ .object = object };
        },
        .to_hash => {
            try expectArity(args, 0, 0);
            const copy = hash.create(allocator) catch return error.OutOfMemory;
            var it = table.entries.iterator();
            while (it.next()) |entry| {
                const values = array.copy(allocator, entry.value_ptr.array.items) catch return error.OutOfMemory;
                _ = hash.set(copy, allocator, hash.decodeKey(entry.key_ptr.*), .{ .array = values }) catch |err| return mapHashError(err);
            }
            return .{ .hash = copy };
        },
        .content_type => {
            // The media type without parameters, downcased.
            try expectArity(args, 0, 0);
            const full = (try headerValue(table, allocator, "content-type")) orelse return .{ .nil = {} };
            const media = std.mem.trim(u8, full[0 .. std.mem.indexOfScalar(u8, full, ';') orelse full.len], " ");
            return .{ .string = std.ascii.allocLowerString(allocator, media) catch return error.OutOfMemory };
        },
        .@"content_type=", .set_content_type => {
            // `set_content_type(type, params = {})`
            try expectArity(args, 1, 2);
            var text: std.ArrayList(u8) = .empty;
            text.appendSlice(allocator, try stringArg(args[0])) catch return error.OutOfMemory;
            if (args.len == 2) switch (args[1]) {
                .hash => |params| {
                    var it = params.entries.iterator();
                    while (it.next()) |entry| {
                        text.print(allocator, "; {s}={s}", .{ try valueToS(hash.decodeKey(entry.key_ptr.*), allocator), try valueToS(entry.value_ptr.*, allocator) }) catch return error.OutOfMemory;
                    }
                },
                else => return error.TypeMismatch,
            };
            try addHeaderField(table, allocator, "content-type", text.items, true);
            return args[0];
        },
        .content_length => {
            try expectArity(args, 0, 0);
            const text = (try headerValue(table, allocator, "content-length")) orelse return .{ .nil = {} };
            return .{ .integer = std.fmt.parseInt(i64, std.mem.trim(u8, text, " "), 10) catch return .{ .nil = {} } };
        },
        .body, .entity, .read_body => {
            // `read_body { |chunk| }` gets the whole body as one chunk.
            try expectArity(args, 0, 0);
            const body = try specialGet(object, "body");
            if (method == .read_body) if (block) |b| {
                _ = try invokeClosureValues(b, &.{body}, allocator, writer);
            };
            return body;
        },
        .inspect => {
            try expectArity(args, 0, 0);
            return .{ .string = (try httpMessageInspect(object, allocator)).? };
        },
        .method, .path, .uri, .code, .message, .http_version => {
            try expectArity(args, 0, 0);
            return try specialGet(object, n.method);
        },
        .msg => {
            try expectArity(args, 0, 0);
            return try specialGet(object, "message");
        },
        .header => {
            try expectArity(args, 0, 0);
            return .{ .object = object };
        },
        .@"body=" => {
            try expectArity(args, 1, 1);
            try specialIvar(object, allocator, "body", if (args[0] == .nil) args[0] else .{ .string = try valueToS(args[0], allocator) });
            return args[0];
        },
        .set_form_data, .@"form_data=" => {
            // `set_form_data(params, sep = "&")`
            try expectArity(args, 1, 2);
            var body = try encodeWwwForm(args[0], allocator);
            if (args.len == 2) {
                const sep = try stringArg(args[1]);
                body = std.mem.replaceOwned(u8, allocator, body, "&", sep) catch return error.OutOfMemory;
            }
            try specialIvar(object, allocator, "body", .{ .string = body });
            try addHeaderField(table, allocator, "content-type", "application/x-www-form-urlencoded", true);
            return args[0];
        },
        .basic_auth => {
            try expectArity(args, 2, 2);
            const credentials = std.fmt.allocPrint(allocator, "{s}:{s}", .{ try valueToS(args[0], allocator), try valueToS(args[1], allocator) }) catch return error.OutOfMemory;
            const encoder = std.base64.standard.Encoder;
            const encoded = allocator.alloc(u8, encoder.calcSize(credentials.len)) catch return error.OutOfMemory;
            const auth = std.fmt.allocPrint(allocator, "Basic {s}", .{encoder.encode(encoded, credentials)}) catch return error.OutOfMemory;
            try addHeaderField(table, allocator, "authorization", auth, true);
            return .{ .nil = {} };
        },
        .@"request_body_permitted?" => {
            try expectArity(args, 0, 0);
            return .{ .boolean = request_class.?.has_body };
        },
        .@"response_body_permitted?" => {
            try expectArity(args, 0, 0);
            return .{ .boolean = request_class.?.method != .HEAD };
        },
        .value => {
            // `nil` for a 2xx response; otherwise raise the family's error.
            try expectArity(args, 0, 0);
            const code = (try specialGet(object, "code")).string;
            const error_class: []const u8 = switch (code[0]) {
                '2' => return .{ .nil = {} },
                '3' => "Net::HTTPRetriableError",
                '4' => "Net::HTTPClientException",
                '5' => "Net::HTTPFatalError",
                else => "Net::HTTPError",
            };
            const message = std.fmt.allocPrint(allocator, "{s} \"{s}\"", .{ code, (try specialGet(object, "message")).string }) catch return error.OutOfMemory;
            return raiseNamed(env, allocator, error_class, message, null);
        },
    }
}

fn netHttpInspect(object: *value.Object, allocator: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(allocator, "#<Net::HTTP {s}:{d} open={}>", .{
        ivarString(object, "address") orelse "",
        (object.ivars.get("port") orelse Value{ .integer = 0 }).integer,
        (object.ivars.get("started") orelse Value{ .boolean = false }).boolean,
    });
}

/// `inspect` for a request, a response, or a `Net::HTTP` session (by class
/// name, like `uriKindOf`); `null` for any other object.
fn httpMessageInspect(object: *value.Object, allocator: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    const name = object.class.name;
    if (std.mem.eql(u8, name, "Net::HTTP") and object.ivars.get("address") != null) return try netHttpInspect(object, allocator);
    if (object.ivars.get("headers") == null) return null;
    for (http.request_classes) |rc| {
        if (std.mem.eql(u8, name, rc.name)) return try std.fmt.allocPrint(allocator, "#<{s} {s}>", .{ name, @tagName(rc.method) });
    }
    if (http.responseSuperclass(name) == null) return null;
    return try std.fmt.allocPrint(allocator, "#<{s} {s} {s} readbody=true>", .{ name, ivarString(object, "code") orelse "", ivarString(object, "message") orelse "" });
}

//------------------------------------------------------------------------------
// Time
//
// `Time` is a builtin pseudo-class whose instances are special objects with
// the instant in `sec` and `nsec` ivars, how it's placed in `placement`
// (`"utc"`, `"local"`, or `"fixed"`), and the UTC offset (`offset`, in
// seconds), zone name (`zone`, `nil` at a fixed offset), and `isdst` it's
// seen at. The last three are worked out whenever the instant or placement
// changes, so `puts`/`p` can render a time without an environment (see
// `timeOf`). Calendar math, zones, and formatting live in `time.zig`.
//------------------------------------------------------------------------------

/// `object` as a `times.Moment`, or `null` when it isn't a time. Checked by
/// class name (like `uriKindOf`) so `puts`/`p` can render one.
fn timeOf(object: *value.Object) ?times.Moment {
    if (!std.mem.eql(u8, object.class.name, "Time")) return null;
    const sec = object.ivars.get("sec") orelse return null;
    const nsec = object.ivars.get("nsec") orelse return null;
    const offset = object.ivars.get("offset") orelse return null;
    const placement = ivarString(object, "placement") orelse return null;
    if (sec != .integer or nsec != .integer or offset != .integer) return null;
    return .{
        .sec = sec.integer,
        .nsec = @intCast(nsec.integer),
        .offset = @intCast(offset.integer),
        .zone = ivarString(object, "zone"),
        .utc = std.mem.eql(u8, placement, "utc"),
    };
}

fn isTimeObject(env: *Environment, object: *value.Object) bool {
    return timeOf(object) != null and isBuiltinClass(env, object.class, "Time");
}

fn timePlacement(object: *value.Object, m: times.Moment) times.Placement {
    const tag = ivarString(object, "placement").?;
    if (std.mem.eql(u8, tag, "utc")) return .utc;
    if (std.mem.eql(u8, tag, "local")) return .local;
    return .{ .fixed = m.offset };
}

/// The local zone (see `Environment.time_zone`), loaded on first use.
fn localZone(env: *Environment, allocator: std.mem.Allocator) times.Zone {
    const root = env.root();
    if (root.local_zone == null) root.local_zone = times.loadZone(allocator, fileIo(env), root.time_zone);
    return root.local_zone.?;
}

/// Nanoseconds since the epoch.
fn timeNanos(m: times.Moment) i128 {
    return @as(i128, m.sec) * times.ns_per_s + m.nsec;
}

/// Point `object` at the instant `nanos`, placed at `placement`.
fn setTime(object: *value.Object, env: *Environment, allocator: std.mem.Allocator, nanos: i128, placement: times.Placement) EvalError!void {
    const sec = std.math.cast(i64, @divFloor(nanos, times.ns_per_s)) orelse return raiseNamed(env, allocator, "RangeError", "time out of range", null);
    const local: times.Local = switch (placement) {
        .utc => .{ .offset = 0, .abbr = "UTC", .isdst = false },
        .fixed => |offset| .{ .offset = offset, .abbr = "", .isdst = false },
        .local => localZone(env, allocator).lookup(sec),
    };
    try specialIvar(object, allocator, "sec", .{ .integer = sec });
    try specialIvar(object, allocator, "nsec", .{ .integer = @intCast(@mod(nanos, times.ns_per_s)) });
    try specialIvar(object, allocator, "placement", .{ .string = @tagName(placement) });
    try specialIvar(object, allocator, "offset", .{ .integer = local.offset });
    try specialIvar(object, allocator, "zone", if (placement == .fixed) .{ .nil = {} } else .{ .string = local.abbr });
    try specialIvar(object, allocator, "isdst", .{ .boolean = local.isdst });
}

fn timeObject(env: *Environment, allocator: std.mem.Allocator, nanos: i128, placement: times.Placement) EvalError!Value {
    const object = try specialObject(env.root(), allocator, "Time");
    try setTime(object, env, allocator, nanos, placement);
    return .{ .object = object };
}

/// The instant `local` (wall-clock seconds) names at `placement`, in
/// nanoseconds.
fn wallClockNanos(env: *Environment, allocator: std.mem.Allocator, local: i64, placement: times.Placement) i128 {
    const sec = switch (placement) {
        .utc => local,
        .fixed => |offset| local - offset,
        .local => localZone(env, allocator).localToUtc(local),
    };
    return @as(i128, sec) * times.ns_per_s;
}

/// A number of seconds (an Integer or a Float) in nanoseconds.
fn secondsNanos(env: *Environment, allocator: std.mem.Allocator, val: Value, scale: i128) EvalError!i128 {
    switch (val) {
        .integer => |i| return @as(i128, i) * scale,
        .float => |f| {
            const scaled = f * @as(f64, @floatFromInt(scale));
            if (!std.math.isFinite(scaled) or @abs(scaled) > 1e36) return raiseNamed(env, allocator, "FloatDomainError", try valueToS(val, allocator), null);
            return @intFromFloat(@round(scaled));
        },
        else => return error.TypeMismatch,
    }
}

/// A zone argument (`"+09:00"`, `"UTC"`, an offset in seconds, or `nil`
/// for the local zone).
fn timePlacementArg(env: *Environment, allocator: std.mem.Allocator, val: Value) EvalError!times.Placement {
    switch (val) {
        .nil => return .local,
        .integer => |i| {
            if (@abs(i) >= 86400) return raiseNamed(env, allocator, "ArgumentError", "utc_offset out of range", null);
            return .{ .fixed = @intCast(i) };
        },
        .string => |s| return times.parseUtcOffset(s) orelse raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "\"+HH:MM\", \"-HH:MM\", \"UTC\" or \"A\"..\"I\",\"K\"..\"Z\" expected for utc_offset: {s}", .{s}) catch return error.OutOfMemory, null),
        else => return error.TypeMismatch,
    }
}

/// Split a trailing `in: zone` keyword argument off `args`.
fn splitInKeyword(env: *Environment, allocator: std.mem.Allocator, args: []const Value) EvalError!struct { args: []const Value, zone: ?Value } {
    if (args.len == 0 or args[args.len - 1] != .hash) return .{ .args = args, .zone = null };
    const table = args[args.len - 1].hash;
    const zone = (hash.get(table, allocator, .{ .symbol = "in" }) catch |err| return mapHashError(err)) orelse
        return raiseNamed(env, allocator, "ArgumentError", "unknown keyword", null);
    if (table.entries.count() != 1) return raiseNamed(env, allocator, "ArgumentError", "unknown keyword", null);
    return .{ .args = args[0 .. args.len - 1], .zone = zone };
}

fn timeOutOfRange(env: *Environment, allocator: std.mem.Allocator) EvalError {
    return raiseNamed(env, allocator, "ArgumentError", "argument out of range", null);
}

/// An Integer (or numeric String) calendar field, checked against
/// `min`..`max`.
fn timeFieldArg(env: *Environment, allocator: std.mem.Allocator, val: Value, min: i64, max: i64) EvalError!i64 {
    const n: i64 = switch (val) {
        .integer => |i| i,
        .string => |s| std.fmt.parseInt(i64, s, 10) catch return timeOutOfRange(env, allocator),
        else => return error.TypeMismatch,
    };
    if (n < min or n > max) return timeOutOfRange(env, allocator);
    return n;
}

/// The time `year, month, day, hour, min, sec` names at `placement`,
/// plus `extra_nanos`. Each field after the year is optional (`args` may be
/// shorter), and `sec` may be a Float.
fn timeFromFields(env: *Environment, allocator: std.mem.Allocator, args: []const Value, placement: times.Placement, extra_nanos: i128) EvalError!Value {
    const year = try timeFieldArg(env, allocator, args[0], -1_000_000_000, 1_000_000_000);
    const month: i64 = if (args.len > 1) switch (args[1]) {
        .string => |s| times.monthFromName(s) orelse try timeFieldArg(env, allocator, args[1], 1, 12),
        .nil => 1,
        else => try timeFieldArg(env, allocator, args[1], 1, 12),
    } else 1;
    const day = if (args.len > 2 and args[2] != .nil) try timeFieldArg(env, allocator, args[2], 1, 31) else 1;
    const hour = if (args.len > 3 and args[3] != .nil) try timeFieldArg(env, allocator, args[3], 0, 24) else 0;
    const min = if (args.len > 4 and args[4] != .nil) try timeFieldArg(env, allocator, args[4], 0, 59) else 0;
    const sec_nanos: i128 = if (args.len > 5 and args[5] != .nil) switch (args[5]) {
        .float => try secondsNanos(env, allocator, args[5], times.ns_per_s),
        else => try timeFieldArg(env, allocator, args[5], 0, 60) * times.ns_per_s,
    } else 0;
    if (sec_nanos < 0 or sec_nanos >= 61 * times.ns_per_s) return timeOutOfRange(env, allocator);
    if (hour == 24 and (min != 0 or sec_nanos != 0)) return timeOutOfRange(env, allocator);
    const local = times.localSeconds(year, @intCast(month), @intCast(day), hour, min, 0);
    return try timeObject(env, allocator, wallClockNanos(env, allocator, local, placement) + sec_nanos + extra_nanos, placement);
}

/// `Time.new("2026-09-30 21:09:04 +03:00")`.
fn timeFromString(env: *Environment, allocator: std.mem.Allocator, text: []const u8, zone: ?Value) EvalError!Value {
    const parsed = times.parseTimeString(text) orelse
        return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "can't parse: \"{s}\"", .{text}) catch return error.OutOfMemory, null);
    const placement = if (parsed.zone) |z| try timePlacementArg(env, allocator, .{ .string = z }) else try timePlacementArg(env, allocator, zone orelse .{ .nil = {} });
    const fields = [_]Value{
        .{ .integer = parsed.year }, .{ .integer = parsed.month }, .{ .integer = parsed.day },
        .{ .integer = parsed.hour }, .{ .integer = parsed.min },   .{ .integer = parsed.sec },
    };
    return try timeFromFields(env, allocator, &fields, placement, parsed.nsec);
}

fn timeNow(env: *Environment, allocator: std.mem.Allocator, placement: times.Placement) EvalError!Value {
    const now = std.Io.Clock.real.now(fileIo(env));
    return try timeObject(env, allocator, now.nanoseconds, placement);
}

const TimeClassMethod = enum { now, new, at, utc, gm, local, mktime };

/// Dispatch a class method on `Time`; `null` for any other class or method.
fn evalTimeClassCall(class_obj: *value.Class, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (!isBuiltinClass(env, class_obj, "Time")) return null;
    const method = std.meta.stringToEnum(TimeClassMethod, n.method) orelse return null;
    const all_args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(all_args);
    switch (method) {
        .now => {
            const split = try splitInKeyword(env, allocator, all_args);
            try expectArity(split.args, 0, 0);
            return try timeNow(env, allocator, try timePlacementArg(env, allocator, split.zone orelse .{ .nil = {} }));
        },
        .new => {
            // `Time.new(year, month, day, hour, min, sec, zone, in: zone)`,
            // `Time.new(string)`, or `Time.new` for now.
            const split = try splitInKeyword(env, allocator, all_args);
            const args = split.args;
            try expectArity(args, 0, 7);
            if (args.len == 0) return try timeNow(env, allocator, try timePlacementArg(env, allocator, split.zone orelse .{ .nil = {} }));
            if (args.len == 1 and args[0] == .string) {
                if (times.parseTimeString(args[0].string) != null or std.fmt.parseInt(i64, args[0].string, 10) catch null == null) {
                    return try timeFromString(env, allocator, args[0].string, split.zone);
                }
            }
            if (args.len == 7 and split.zone != null) return raiseNamed(env, allocator, "ArgumentError", "timezone argument given as positional and keyword arguments", null);
            const zone = if (args.len == 7) args[6] else split.zone orelse Value{ .nil = {} };
            return try timeFromFields(env, allocator, args[0..@min(args.len, 6)], try timePlacementArg(env, allocator, zone), 0);
        },
        .at => {
            // `Time.at(time_or_seconds, subsec = 0, unit = :microsecond, in: zone)`.
            const split = try splitInKeyword(env, allocator, all_args);
            const args = split.args;
            try expectArity(args, 1, 3);
            const placement = try timePlacementArg(env, allocator, split.zone orelse .{ .nil = {} });
            var nanos: i128 = switch (args[0]) {
                .object => |o| if (isTimeObject(env, o)) timeNanos(timeOf(o).?) else return error.TypeMismatch,
                else => try secondsNanos(env, allocator, args[0], times.ns_per_s),
            };
            if (args.len > 1) {
                const scale: i128 = if (args.len > 2) blk: {
                    const unit = switch (args[2]) {
                        .symbol => |s| s,
                        else => return error.TypeMismatch,
                    };
                    if (std.mem.eql(u8, unit, "millisecond")) break :blk 1_000_000;
                    if (std.mem.eql(u8, unit, "microsecond") or std.mem.eql(u8, unit, "usec")) break :blk 1_000;
                    if (std.mem.eql(u8, unit, "nanosecond") or std.mem.eql(u8, unit, "nsec")) break :blk 1;
                    return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "unexpected unit: {s}", .{unit}) catch return error.OutOfMemory, null);
                } else 1_000;
                nanos += try secondsNanos(env, allocator, args[1], scale);
            }
            return try timeObject(env, allocator, nanos, placement);
        },
        .utc, .gm, .local, .mktime => {
            // `Time.utc(year, month, day, hour, min, sec, usec)`.
            try expectArity(all_args, 1, 7);
            const usec_nanos: i128 = if (all_args.len == 7) try secondsNanos(env, allocator, all_args[6], 1_000) else 0;
            const placement: times.Placement = if (method == .utc or method == .gm) .utc else .local;
            return try timeFromFields(env, allocator, all_args[0..@min(all_args.len, 6)], placement, usec_nanos);
        },
    }
}

/// `time - other`: the seconds between two times as a Float, or the time
/// `other` seconds earlier.
fn timeMinus(env: *Environment, allocator: std.mem.Allocator, object: *value.Object, m: times.Moment, other: Value) EvalError!Value {
    if (other == .object and isTimeObject(env, other.object)) {
        const diff = timeNanos(m) - timeNanos(timeOf(other.object).?);
        return .{ .float = @as(f64, @floatFromInt(diff)) / @as(f64, @floatFromInt(times.ns_per_s)) };
    }
    return try timeObject(env, allocator, timeNanos(m) - try secondsNanos(env, allocator, other, times.ns_per_s), timePlacement(object, m));
}

fn timePlus(env: *Environment, allocator: std.mem.Allocator, object: *value.Object, m: times.Moment, other: Value) EvalError!Value {
    if (other == .object and isTimeObject(env, other.object)) return raiseNamed(env, allocator, "TypeError", "time + time?", null);
    return try timeObject(env, allocator, timeNanos(m) + try secondsNanos(env, allocator, other, times.ns_per_s), timePlacement(object, m));
}

/// `time <=> other`: `null` when `other` isn't a time.
fn timeCompare(env: *Environment, m: times.Moment, other: Value) ?std.math.Order {
    if (other != .object or !isTimeObject(env, other.object)) return null;
    return std.math.order(timeNanos(m), timeNanos(timeOf(other.object).?));
}

fn timeComparisonFailed(env: *Environment, allocator: std.mem.Allocator, other: Value) EvalError {
    var shown: std.Io.Writer.Allocating = .init(allocator);
    writeInspectValue(&shown.writer, other, allocator) catch return error.OutOfMemory;
    const message = std.fmt.allocPrint(allocator, "comparison of Time with {s} failed", .{shown.written()}) catch return error.OutOfMemory;
    return raiseNamed(env, allocator, "ArgumentError", message, null);
}

/// `time + seconds`, `time - other`, and the comparisons.
fn evalTimeBinary(op: ast.BinOp, object: *value.Object, right: Value, env: *Environment, allocator: std.mem.Allocator) EvalError!?Value {
    const m = timeOf(object).?;
    switch (op) {
        .add => return try timePlus(env, allocator, object, m, right),
        .sub => return try timeMinus(env, allocator, object, m, right),
        .eq, .neq => {
            const equal = timeCompare(env, m, right) == .eq;
            return .{ .boolean = if (op == .eq) equal else !equal };
        },
        .lt, .gt, .leq, .geq => {
            const order = timeCompare(env, m, right) orelse return timeComparisonFailed(env, allocator, right);
            return .{ .boolean = switch (op) {
                .lt => order == .lt,
                .gt => order == .gt,
                .leq => order != .gt,
                else => order != .lt,
            } };
        },
        else => return null,
    }
}

const TimeMethod = enum {
    year,
    month,
    mon,
    day,
    mday,
    hour,
    min,
    sec,
    usec,
    tv_usec,
    nsec,
    tv_nsec,
    wday,
    yday,
    zone,
    utc_offset,
    gmt_offset,
    gmtoff,
    @"utc?",
    @"gmt?",
    @"dst?",
    isdst,
    @"sunday?",
    @"monday?",
    @"tuesday?",
    @"wednesday?",
    @"thursday?",
    @"friday?",
    @"saturday?",
    to_i,
    tv_sec,
    to_f,
    to_s,
    inspect,
    to_a,
    to_time,
    to_date,
    to_datetime,
    strftime,
    iso8601,
    xmlschema,
    ctime,
    asctime,
    httpdate,
    rfc2822,
    rfc822,
    @"+",
    @"-",
    @"<=>",
    @"==",
    @"eql?",
    @"<",
    @">",
    @"<=",
    @">=",
    utc,
    gmtime,
    getutc,
    getgm,
    localtime,
    getlocal,
    round,
    floor,
    ceil,
};

/// Dispatch an instance method on a `Time`; `null` for any other object or
/// method name.
fn evalTimeObjectCall(object: *value.Object, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (!isTimeObject(env, object)) return null;
    const method = std.meta.stringToEnum(TimeMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const m = timeOf(object).?;
    const f = m.fields();
    switch (method) {
        .strftime, .@"+", .@"-", .@"<=>", .@"==", .@"eql?", .@"<", .@">", .@"<=", .@">=" => try expectArity(args, 1, 1),
        .iso8601, .xmlschema, .localtime, .getlocal, .round, .floor, .ceil => try expectArity(args, 0, 1),
        else => try expectArity(args, 0, 0),
    }
    switch (method) {
        .year => return .{ .integer = f.year },
        .month, .mon => return .{ .integer = f.month },
        .day, .mday => return .{ .integer = f.day },
        .hour => return .{ .integer = f.hour },
        .min => return .{ .integer = f.min },
        .sec => return .{ .integer = f.sec },
        .usec, .tv_usec => return .{ .integer = m.nsec / 1000 },
        .nsec, .tv_nsec => return .{ .integer = m.nsec },
        .wday => return .{ .integer = f.wday },
        .yday => return .{ .integer = f.yday },
        .zone => return object.ivars.get("zone").?,
        .utc_offset, .gmt_offset, .gmtoff => return .{ .integer = m.offset },
        .@"utc?", .@"gmt?" => return .{ .boolean = m.utc },
        .@"dst?", .isdst => return object.ivars.get("isdst").?,
        .@"sunday?", .@"monday?", .@"tuesday?", .@"wednesday?", .@"thursday?", .@"friday?", .@"saturday?" => {
            return .{ .boolean = @intFromEnum(method) - @intFromEnum(TimeMethod.@"sunday?") == f.wday };
        },
        .to_i, .tv_sec => return .{ .integer = m.sec },
        .to_f => return .{ .float = @as(f64, @floatFromInt(m.sec)) + @as(f64, @floatFromInt(m.nsec)) / 1e9 },
        .to_s, .inspect => return .{ .string = times.toString(allocator, m, method == .inspect) catch return error.OutOfMemory },
        .to_a => {
            // `[sec, min, hour, day, month, year, wday, yday, isdst, zone]`.
            const items = [_]Value{
                .{ .integer = f.sec },      .{ .integer = f.min },   .{ .integer = f.hour },
                .{ .integer = f.day },      .{ .integer = f.month }, .{ .integer = f.year },
                .{ .integer = f.wday },     .{ .integer = f.yday },  object.ivars.get("isdst").?,
                object.ivars.get("zone").?,
            };
            return .{ .array = array.copy(allocator, &items) catch return error.OutOfMemory };
        },
        .to_time => return .{ .object = object },
        .to_date => return try dateObject(env, allocator, .date, timeNanos(m), m.offset),
        .to_datetime => return try dateObject(env, allocator, .datetime, timeNanos(m), m.offset),
        .strftime => return .{ .string = times.strftime(allocator, try stringArg(args[0]), m) catch return error.OutOfMemory },
        .iso8601, .xmlschema => {
            const digits = if (args.len == 1) try expectInteger(args[0]) else 0;
            if (digits < 0) return raiseNamed(env, allocator, "ArgumentError", "negative fraction digits", null);
            return .{ .string = times.iso8601(allocator, m, @intCast(@min(digits, 9))) catch return error.OutOfMemory };
        },
        .ctime, .asctime => return .{ .string = times.strftime(allocator, "%a %b %e %H:%M:%S %Y", m) catch return error.OutOfMemory },
        .httpdate => {
            const utc: times.Moment = .{ .sec = m.sec, .nsec = m.nsec, .utc = true };
            return .{ .string = times.strftime(allocator, "%a, %d %b %Y %H:%M:%S GMT", utc) catch return error.OutOfMemory };
        },
        .rfc2822, .rfc822 => {
            const text = times.strftime(allocator, if (m.utc) "%a, %d %b %Y %H:%M:%S -0000" else "%a, %d %b %Y %H:%M:%S %z", m) catch return error.OutOfMemory;
            return .{ .string = text };
        },
        .@"+" => return try timePlus(env, allocator, object, m, args[0]),
        .@"-" => return try timeMinus(env, allocator, object, m, args[0]),
        .@"<=>" => {
            const order = timeCompare(env, m, args[0]) orelse return .{ .nil = {} };
            return .{ .integer = switch (order) {
                .lt => -1,
                .eq => 0,
                .gt => 1,
            } };
        },
        .@"==", .@"eql?" => return .{ .boolean = timeCompare(env, m, args[0]) == .eq },
        .@"<", .@">", .@"<=", .@">=" => {
            const op: ast.BinOp = switch (method) {
                .@"<" => .lt,
                .@">" => .gt,
                .@"<=" => .leq,
                else => .geq,
            };
            return try evalTimeBinary(op, object, args[0], env, allocator);
        },
        .utc, .gmtime => {
            try setTime(object, env, allocator, timeNanos(m), .utc);
            return .{ .object = object };
        },
        .getutc, .getgm => return try timeObject(env, allocator, timeNanos(m), .utc),
        .localtime => {
            const placement = try timePlacementArg(env, allocator, if (args.len == 1) args[0] else .{ .nil = {} });
            try setTime(object, env, allocator, timeNanos(m), placement);
            return .{ .object = object };
        },
        .getlocal => {
            const placement = try timePlacementArg(env, allocator, if (args.len == 1) args[0] else .{ .nil = {} });
            return try timeObject(env, allocator, timeNanos(m), placement);
        },
        .round, .floor, .ceil => {
            // To `digits` decimal places of a second.
            const digits = if (args.len == 1) try expectInteger(args[0]) else 0;
            if (digits < 0) return raiseNamed(env, allocator, "ArgumentError", "negative ndigits given", null);
            const unit = std.math.pow(i128, 10, 9 - @as(u7, @intCast(@min(digits, 9))));
            const nanos = timeNanos(m);
            const below = @divFloor(nanos, unit) * unit;
            const rem = nanos - below;
            const rounded = switch (method) {
                .floor => below,
                .ceil => if (rem == 0) below else below + unit,
                else => if (rem * 2 >= unit) below + unit else below,
            };
            return try timeObject(env, allocator, rounded, timePlacement(object, m));
        },
    }
}

//------------------------------------------------------------------------------
// Date and DateTime
//
// `Date` and its subclass `DateTime` are builtin pseudo-classes whose
// instances are special objects with the same `sec`/`nsec`/`offset` ivars
// a `Time` has: a `Date` is midnight at offset zero, and a `DateTime` an
// instant seen at `offset` seconds east of UTC. Parsing and validation live
// in `date.zig`; calendar math and `strftime` in `time.zig`.
//------------------------------------------------------------------------------

const DateKind = enum { date, datetime };

const DateValue = struct {
    kind: DateKind,
    sec: i64,
    nsec: u32,
    offset: i32,

    /// Nanoseconds since the epoch.
    fn nanos(d: DateValue) i128 {
        return @as(i128, d.sec) * times.ns_per_s + d.nsec;
    }

    fn localNanos(d: DateValue) i128 {
        return d.nanos() + @as(i128, d.offset) * times.ns_per_s;
    }

    /// Days since the epoch of the wall-clock date.
    fn localDays(d: DateValue) i64 {
        return @intCast(@divFloor(d.localNanos(), dates.ns_per_day));
    }

    fn civil(d: DateValue) times.Date {
        return times.civilFromDays(d.localDays());
    }

    /// Nanoseconds since the wall-clock midnight.
    fn dayNanos(d: DateValue) i128 {
        return @mod(d.localNanos(), dates.ns_per_day);
    }

    fn moment(d: DateValue, zone_buf: *[16]u8) times.Moment {
        return .{ .sec = d.sec, .nsec = d.nsec, .offset = d.offset, .zone = dates.offsetName(zone_buf, d.offset) };
    }

    fn className(d: DateValue) []const u8 {
        return if (d.kind == .date) "Date" else "DateTime";
    }
};

/// `object` as a `DateValue`, or `null` when it isn't a date. Checked by
/// class name (like `timeOf`) so `puts`/`p` can render one.
fn dateOf(object: *value.Object) ?DateValue {
    const kind: DateKind = if (std.mem.eql(u8, object.class.name, "Date"))
        .date
    else if (std.mem.eql(u8, object.class.name, "DateTime"))
        .datetime
    else
        return null;
    const sec = object.ivars.get("sec") orelse return null;
    const nsec = object.ivars.get("nsec") orelse return null;
    const offset = object.ivars.get("offset") orelse return null;
    if (sec != .integer or nsec != .integer or offset != .integer) return null;
    return .{ .kind = kind, .sec = sec.integer, .nsec = @intCast(nsec.integer), .offset = @intCast(offset.integer) };
}

fn isDateObject(env: *Environment, object: *value.Object) bool {
    const d = dateOf(object) orelse return false;
    return isBuiltinClass(env, object.class, d.className());
}

fn dateError(env: *Environment, allocator: std.mem.Allocator, message: []const u8) EvalError {
    return raiseNamed(env, allocator, "Date::Error", message, null);
}

/// The furthest a date may be from the epoch, in seconds (about a billion
/// years), keeping the calendar math well inside `i64`.
const max_date_seconds: i128 = 1_000_000_000 * 366 * dates.secs_per_day;

/// A new `DateTime` at the instant `utc_nanos` seen at `offset`, or a new
/// `Date` for the wall-clock day that instant falls on there.
fn dateObject(env: *Environment, allocator: std.mem.Allocator, kind: DateKind, utc_nanos: i128, offset: i32) EvalError!Value {
    var nanos = utc_nanos;
    var off = offset;
    if (kind == .date) {
        const local = utc_nanos + @as(i128, offset) * times.ns_per_s;
        nanos = @divFloor(local, dates.ns_per_day) * dates.ns_per_day;
        off = 0;
    }
    const sec = @divFloor(nanos, times.ns_per_s);
    if (@abs(sec) > max_date_seconds) return dateError(env, allocator, "invalid date");
    const object = try specialObject(env.root(), allocator, if (kind == .date) "Date" else "DateTime");
    try specialIvar(object, allocator, "sec", .{ .integer = @intCast(sec) });
    try specialIvar(object, allocator, "nsec", .{ .integer = @intCast(@mod(nanos, times.ns_per_s)) });
    try specialIvar(object, allocator, "offset", .{ .integer = off });
    return .{ .object = object };
}

fn dateDaysObject(env: *Environment, allocator: std.mem.Allocator, kind: DateKind, days: i64) EvalError!Value {
    return try dateObject(env, allocator, kind, @as(i128, days) * dates.ns_per_day, 0);
}

fn dateToString(allocator: std.mem.Allocator, d: DateValue) error{OutOfMemory}![]u8 {
    var zone: [16]u8 = undefined;
    return times.strftime(allocator, if (d.kind == .date) "%Y-%m-%d" else "%Y-%m-%dT%H:%M:%S%:z", d.moment(&zone));
}

fn dateInspect(allocator: std.mem.Allocator, d: DateValue) error{OutOfMemory}![]u8 {
    return dates.inspect(allocator, d.className(), try dateToString(allocator, d), d.sec, d.nsec, d.offset);
}

fn nowNanos(env: *Environment) i128 {
    return std.Io.Clock.real.now(fileIo(env)).nanoseconds;
}

/// The local zone's offset at the instant `utc_nanos`.
fn localOffsetAt(env: *Environment, allocator: std.mem.Allocator, utc_nanos: i128) i32 {
    const sec: i64 = @intCast(@divFloor(utc_nanos, times.ns_per_s));
    return localZone(env, allocator).lookup(sec).offset;
}

/// Days since the epoch of today in the local zone.
fn todayDays(env: *Environment, allocator: std.mem.Allocator) i64 {
    const now = nowNanos(env);
    return @intCast(@divFloor(now + @as(i128, localOffsetAt(env, allocator, now)) * times.ns_per_s, dates.ns_per_day));
}

/// The date or date-time `parsed` names, with missing fields filled in from
/// today; `Date::Error` when it names nothing valid.
fn dateFromParsed(env: *Environment, allocator: std.mem.Allocator, kind: DateKind, parsed: ?dates.Parsed) EvalError!Value {
    const p = parsed orelse return dateError(env, allocator, "invalid date");
    const resolved = dates.resolve(p, times.civilFromDays(todayDays(env, allocator))) orelse return dateError(env, allocator, "invalid date");
    return try dateObject(env, allocator, kind, resolved.utcNanos(), resolved.offset);
}

/// Days since the epoch of `year, month, day` (each optional, defaulting
/// to -4712-01-01 as in Ruby; negative months and days count from the end).
fn dateCivilArgs(env: *Environment, allocator: std.mem.Allocator, args: []const Value) EvalError!i64 {
    const year = if (args.len > 0) try expectInteger(args[0]) else -4712;
    const month = if (args.len > 1) try expectInteger(args[1]) else 1;
    const day = if (args.len > 2) try expectInteger(args[2]) else 1;
    return dates.civilDays(year, month, day) orelse dateError(env, allocator, "invalid date");
}

/// Nanoseconds since midnight for `hour, min, sec` (each optional; a
/// negative field counts back from the end of its range, and `sec` may be
/// a Float).
fn dateTimeOfDayArgs(env: *Environment, allocator: std.mem.Allocator, args: []const Value) EvalError!i128 {
    var hour = if (args.len > 0) try expectInteger(args[0]) else 0;
    var min = if (args.len > 1) try expectInteger(args[1]) else 0;
    if (hour < 0) hour += 24;
    if (min < 0) min += 60;
    var sec_nanos: i128 = if (args.len > 2) try secondsNanos(env, allocator, args[2], times.ns_per_s) else 0;
    if (sec_nanos < 0) sec_nanos += 60 * times.ns_per_s;
    if (hour < 0 or hour > 24 or min < 0 or min > 59 or sec_nanos < 0 or sec_nanos >= 60 * times.ns_per_s) return dateError(env, allocator, "invalid date");
    if (hour == 24 and (min != 0 or sec_nanos != 0)) return dateError(env, allocator, "invalid date");
    return @as(i128, hour * 3600 + min * 60) * times.ns_per_s + sec_nanos;
}

/// A `DateTime` offset argument: `"+09:00"`-style String, or a fraction of
/// a day (a Rational, Float, or Integer). Like Ruby, an offset that doesn't
/// parse or is a day or more is ignored, leaving UTC.
fn dateOffsetArg(val: Value) EvalError!i32 {
    const seconds: i128 = switch (val) {
        .string => |s| blk: {
            const offset = dates.parseOffset(s) orelse return 0;
            break :blk if (offset.len == s.len) offset.seconds else 0;
        },
        .integer => |i| @as(i128, i) * dates.secs_per_day,
        .float => |f| blk: {
            const scaled = f * @as(f64, @floatFromInt(dates.secs_per_day));
            if (!std.math.isFinite(scaled) or @abs(scaled) >= @as(f64, @floatFromInt(dates.secs_per_day))) return 0;
            break :blk @intFromFloat(@round(scaled));
        },
        .object => |o| blk: {
            const r = rationalOf(o) orelse return error.TypeMismatch;
            break :blk @divFloor(@as(i128, r.numerator) * dates.secs_per_day, r.denominator);
        },
        else => return error.TypeMismatch,
    };
    if (@abs(seconds) >= dates.secs_per_day) return 0;
    return @intCast(seconds);
}

/// An amount of days (an Integer, Float, or Rational) in nanoseconds.
fn dateDaysNanos(env: *Environment, allocator: std.mem.Allocator, val: Value) EvalError!i128 {
    return switch (val) {
        .integer, .float => try secondsNanos(env, allocator, val, dates.ns_per_day),
        .object => |o| if (rationalOf(o)) |r| @divFloor(@as(i128, r.numerator) * dates.ns_per_day, r.denominator) else error.TypeMismatch,
        else => error.TypeMismatch,
    };
}

/// `date >> months`: the same day (clamped to the month's end) and time,
/// `months` later.
fn dateAddMonths(env: *Environment, allocator: std.mem.Allocator, d: DateValue, months: i64) EvalError!Value {
    if (@abs(months) > 12 * 2_000_000_000) return dateError(env, allocator, "invalid date");
    const moved = dates.addMonths(d.civil(), months);
    const local = @as(i128, times.daysFromCivil(moved.year, moved.month, moved.day)) * dates.ns_per_day + d.dayNanos();
    return try dateObject(env, allocator, d.kind, local - @as(i128, d.offset) * times.ns_per_s, d.offset);
}

fn dateAddDays(env: *Environment, allocator: std.mem.Allocator, d: DateValue, days: i128) EvalError!Value {
    if (@abs(days) > max_date_seconds) return dateError(env, allocator, "invalid date");
    return try dateObject(env, allocator, d.kind, d.nanos() + days * dates.ns_per_day, d.offset);
}

/// `date - other`: the days between two dates as a Rational, or the date
/// `other` days earlier.
fn dateMinus(env: *Environment, allocator: std.mem.Allocator, d: DateValue, other: Value) EvalError!Value {
    if (other == .object and isDateObject(env, other.object)) {
        return try rationalValue(env, allocator, d.nanos() - dateOf(other.object).?.nanos(), dates.ns_per_day);
    }
    return try dateObject(env, allocator, d.kind, d.nanos() - try dateDaysNanos(env, allocator, other), d.offset);
}

/// `date <=> other`, where a number is an astronomical Julian Day (the
/// Julian Day, starting at noon UTC); `null` when `other` is neither.
fn dateCompare(env: *Environment, d: DateValue, other: Value) ?std.math.Order {
    // Twice the astronomical Julian Day, in nanoseconds.
    const doubled_ajd = 2 * d.nanos() + (2 * dates.epoch_jd - 1) * dates.ns_per_day;
    return switch (other) {
        .integer => |i| std.math.order(doubled_ajd, 2 * @as(i128, i) * dates.ns_per_day),
        .float => |f| std.math.order(@as(f64, @floatFromInt(doubled_ajd)) / @as(f64, @floatFromInt(2 * dates.ns_per_day)), f),
        .object => |o| if (isDateObject(env, o)) std.math.order(d.nanos(), dateOf(o).?.nanos()) else null,
        else => null,
    };
}

/// Like Ruby's `rb_cmperr`, an immediate value is shown in `inspect` form
/// and anything else by its class.
fn dateComparisonFailed(env: *Environment, allocator: std.mem.Allocator, d: DateValue, other: Value) EvalError {
    var shown: std.Io.Writer.Allocating = .init(allocator);
    switch (other) {
        .nil, .boolean, .integer, .float, .symbol => writeInspectValue(&shown.writer, other, allocator) catch return error.OutOfMemory,
        .object => |o| shown.writer.writeAll(o.class.name) catch return error.OutOfMemory,
        else => shown.writer.writeAll(other.typeName()) catch return error.OutOfMemory,
    }
    const message = std.fmt.allocPrint(allocator, "comparison of {s} with {s} failed", .{ d.className(), shown.written() }) catch return error.OutOfMemory;
    return raiseNamed(env, allocator, "ArgumentError", message, null);
}

/// `date + days`, `date - other`, and the comparisons.
fn evalDateBinary(op: ast.BinOp, object: *value.Object, right: Value, env: *Environment, allocator: std.mem.Allocator) EvalError!?Value {
    const d = dateOf(object).?;
    switch (op) {
        .add => return try dateObject(env, allocator, d.kind, d.nanos() + try dateDaysNanos(env, allocator, right), d.offset),
        .sub => return try dateMinus(env, allocator, d, right),
        .rshift => return try dateAddMonths(env, allocator, d, try expectInteger(right)),
        .lshift => return try dateAddMonths(env, allocator, d, -(try expectInteger(right))),
        .eq, .neq => {
            const equal = dateCompare(env, d, right) == .eq;
            return .{ .boolean = if (op == .eq) equal else !equal };
        },
        .lt, .gt, .leq, .geq => {
            const order = dateCompare(env, d, right) orelse return dateComparisonFailed(env, allocator, d, right);
            return .{ .boolean = switch (op) {
                .lt => order == .lt,
                .gt => order == .gt,
                .leq => order != .gt,
                else => order != .lt,
            } };
        },
        else => return null,
    }
}

fn monthNamesArray(allocator: std.mem.Allocator, abbreviated: bool) EvalError!Value {
    const list = array.create(allocator) catch return error.OutOfMemory;
    list.append(allocator, .{ .nil = {} }) catch return error.OutOfMemory;
    for (times.month_names) |name| list.append(allocator, .{ .string = if (abbreviated) name[0..3] else name }) catch return error.OutOfMemory;
    return .{ .array = list };
}

fn dayNamesArray(allocator: std.mem.Allocator, abbreviated: bool) EvalError!Value {
    const list = array.create(allocator) catch return error.OutOfMemory;
    for (times.day_names) |name| list.append(allocator, .{ .string = if (abbreviated) name[0..3] else name }) catch return error.OutOfMemory;
    return .{ .array = list };
}

const DateClassMethod = enum {
    new,
    civil,
    today,
    now,
    parse,
    strptime,
    iso8601,
    rfc3339,
    xmlschema,
    jd,
    ordinal,
    @"valid_date?",
    @"valid_civil?",
    @"valid_ordinal?",
    @"valid_jd?",
    @"leap?",
    @"gregorian_leap?",
    Error,
    MONTHNAMES,
    ABBR_MONTHNAMES,
    DAYNAMES,
    ABBR_DAYNAMES,
    ITALY,
};

/// Dispatch a class method on `Date` or `DateTime`; `null` for any other
/// class or method.
fn evalDateClassCall(class_obj: *value.Class, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    _ = block;
    const kind: DateKind = if (isBuiltinClass(env, class_obj, "Date"))
        .date
    else if (isBuiltinClass(env, class_obj, "DateTime"))
        .datetime
    else
        return null;
    const method = std.meta.stringToEnum(DateClassMethod, n.method) orelse return null;
    if (method == .now and kind == .date) return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .new, .civil => {
            // `Date.new(year, month, day, start)`,
            // `DateTime.new(year, month, day, hour, min, sec, offset, start)`.
            if (kind == .date) {
                try expectArity(args, 0, 4);
                return try dateDaysObject(env, allocator, .date, try dateCivilArgs(env, allocator, args[0..@min(args.len, 3)]));
            }
            try expectArity(args, 0, 8);
            const days = try dateCivilArgs(env, allocator, args[0..@min(args.len, 3)]);
            const time_of_day = try dateTimeOfDayArgs(env, allocator, args[@min(args.len, 3)..@min(args.len, 6)]);
            const offset = if (args.len > 6) try dateOffsetArg(args[6]) else 0;
            const local = @as(i128, days) * dates.ns_per_day + time_of_day;
            return try dateObject(env, allocator, .datetime, local - @as(i128, offset) * times.ns_per_s, offset);
        },
        .today => {
            try expectArity(args, 0, 1);
            return try dateDaysObject(env, allocator, kind, todayDays(env, allocator));
        },
        .now => {
            try expectArity(args, 0, 1);
            const now = nowNanos(env);
            return try dateObject(env, allocator, .datetime, now, localOffsetAt(env, allocator, now));
        },
        .parse => {
            // `Date.parse(string, comp = true)`.
            try expectArity(args, 1, 3);
            return try dateFromParsed(env, allocator, kind, dates.parse(try stringArg(args[0])));
        },
        .strptime => {
            try expectArity(args, 0, 3);
            const text = if (args.len > 0) try stringArg(args[0]) else "-4712-01-01";
            const format = if (args.len > 1) try stringArg(args[1]) else if (kind == .date) "%F" else "%FT%T%z";
            return try dateFromParsed(env, allocator, kind, dates.strptime(text, format));
        },
        .iso8601, .rfc3339, .xmlschema => {
            try expectArity(args, 1, 2);
            return try dateFromParsed(env, allocator, kind, dates.parseIso8601(try stringArg(args[0])));
        },
        .jd => {
            try expectArity(args, 0, 2);
            const jd = if (args.len > 0) try expectInteger(args[0]) else 0;
            return try dateDaysObject(env, allocator, kind, std.math.sub(i64, jd, dates.epoch_jd) catch return dateError(env, allocator, "invalid date"));
        },
        .ordinal => {
            try expectArity(args, 0, 3);
            const year = if (args.len > 0) try expectInteger(args[0]) else -4712;
            const yday = if (args.len > 1) try expectInteger(args[1]) else 1;
            return try dateDaysObject(env, allocator, kind, dates.ordinalDays(year, yday) orelse return dateError(env, allocator, "invalid date"));
        },
        .@"valid_date?", .@"valid_civil?" => {
            try expectArity(args, 3, 4);
            return .{ .boolean = dates.civilDays(try expectInteger(args[0]), try expectInteger(args[1]), try expectInteger(args[2])) != null };
        },
        .@"valid_ordinal?" => {
            try expectArity(args, 2, 3);
            return .{ .boolean = dates.ordinalDays(try expectInteger(args[0]), try expectInteger(args[1])) != null };
        },
        .@"valid_jd?" => {
            try expectArity(args, 1, 2);
            return .{ .boolean = args[0] == .integer };
        },
        .@"leap?", .@"gregorian_leap?" => {
            try expectArity(args, 1, 1);
            return .{ .boolean = times.isLeapYear(try expectInteger(args[0])) };
        },
        .Error, .MONTHNAMES, .ABBR_MONTHNAMES, .DAYNAMES, .ABBR_DAYNAMES, .ITALY => {
            try expectArity(args, 0, 0);
            return switch (method) {
                .Error => .{ .class = try getBuiltinClass(env.root(), allocator, "Date::Error") },
                .MONTHNAMES => try monthNamesArray(allocator, false),
                .ABBR_MONTHNAMES => try monthNamesArray(allocator, true),
                .DAYNAMES => try dayNamesArray(allocator, false),
                .ABBR_DAYNAMES => try dayNamesArray(allocator, true),
                else => .{ .integer = dates.italy_jd },
            };
        },
    }
}

const DateMethod = enum {
    year,
    month,
    mon,
    day,
    mday,
    wday,
    yday,
    jd,
    mjd,
    cwday,
    cweek,
    cwyear,
    @"leap?",
    @"sunday?",
    @"monday?",
    @"tuesday?",
    @"wednesday?",
    @"thursday?",
    @"friday?",
    @"saturday?",
    to_s,
    inspect,
    iso8601,
    xmlschema,
    rfc3339,
    strftime,
    httpdate,
    rfc2822,
    rfc822,
    ctime,
    asctime,
    to_date,
    to_datetime,
    to_time,
    @"+",
    @"-",
    @">>",
    @"<<",
    next_day,
    prev_day,
    next_month,
    prev_month,
    next_year,
    prev_year,
    next,
    succ,
    @"<=>",
    @"==",
    @"eql?",
    @"===",
    @"<",
    @">",
    @"<=",
    @">=",
    upto,
    downto,
    step,
    // `DateTime` only.
    hour,
    min,
    minute,
    sec,
    second,
    sec_fraction,
    second_fraction,
    offset,
    zone,
    new_offset,
};

/// Call `block` with each date from `d` to `limit`, `by` days apart; with
/// no block, collect them into an Array.
fn dateEach(env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer, object: *value.Object, d: DateValue, limit: Value, by: i64, block: ?*value.Closure) EvalError!Value {
    if (by == 0) return raiseNamed(env, allocator, "ArgumentError", "step can't be 0", null);
    if (limit != .object or !isDateObject(env, limit.object)) return error.TypeMismatch;
    const end = dateOf(limit.object).?.nanos();
    const list = if (block == null) array.create(allocator) catch return error.OutOfMemory else null;
    var current = d;
    while (if (by > 0) current.nanos() <= end else current.nanos() >= end) {
        const item = try dateAddDays(env, allocator, current, 0);
        if (block) |b| {
            _ = try invokeClosureValues(b, &.{item}, allocator, writer);
        } else {
            list.?.append(allocator, item) catch return error.OutOfMemory;
        }
        current = dateOf((try dateAddDays(env, allocator, current, by)).object).?;
    }
    return if (list) |l| .{ .array = l } else .{ .object = object };
}

/// Dispatch an instance method on a `Date` or `DateTime`; `null` for any
/// other object or method name.
fn evalDateObjectCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (!isDateObject(env, object)) return null;
    const method = std.meta.stringToEnum(DateMethod, n.method) orelse return null;
    const d = dateOf(object).?;
    if (d.kind == .date and @intFromEnum(method) >= @intFromEnum(DateMethod.hour)) return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .@"+", .@"-", .@">>", .@"<<", .@"<=>", .@"==", .@"eql?", .@"===", .@"<", .@">", .@"<=", .@">=", .upto, .downto => try expectArity(args, 1, 1),
        .step => try expectArity(args, 1, 2),
        .strftime, .iso8601, .xmlschema, .rfc3339, .next_day, .prev_day, .next_month, .prev_month, .next_year, .prev_year, .new_offset => try expectArity(args, 0, 1),
        else => try expectArity(args, 0, 0),
    }
    var zone: [16]u8 = undefined;
    const m = d.moment(&zone);
    const f = m.fields();
    switch (method) {
        .year => return .{ .integer = f.year },
        .month, .mon => return .{ .integer = f.month },
        .day, .mday => return .{ .integer = f.day },
        .wday => return .{ .integer = f.wday },
        .yday => return .{ .integer = f.yday },
        .jd => return .{ .integer = d.localDays() + dates.epoch_jd },
        .mjd => return .{ .integer = d.localDays() + dates.epoch_jd - 2400001 },
        .cwday => return .{ .integer = if (f.wday == 0) 7 else f.wday },
        .cweek => return .{ .integer = times.isoWeek(f).week },
        .cwyear => return .{ .integer = times.isoWeek(f).year },
        .@"leap?" => return .{ .boolean = times.isLeapYear(f.year) },
        .@"sunday?", .@"monday?", .@"tuesday?", .@"wednesday?", .@"thursday?", .@"friday?", .@"saturday?" => {
            return .{ .boolean = @intFromEnum(method) - @intFromEnum(DateMethod.@"sunday?") == f.wday };
        },
        .to_s => return .{ .string = dateToString(allocator, d) catch return error.OutOfMemory },
        .inspect => return .{ .string = dateInspect(allocator, d) catch return error.OutOfMemory },
        .iso8601, .xmlschema, .rfc3339 => {
            if (d.kind == .date and method != .rfc3339) return .{ .string = dateToString(allocator, d) catch return error.OutOfMemory };
            const digits = if (args.len == 1) try expectInteger(args[0]) else 0;
            if (digits < 0) return raiseNamed(env, allocator, "ArgumentError", "negative fraction digits", null);
            return .{ .string = times.iso8601(allocator, m, @intCast(@min(digits, 9))) catch return error.OutOfMemory };
        },
        .strftime => {
            const format = if (args.len == 1) try stringArg(args[0]) else if (d.kind == .date) "%F" else "%FT%T%:z";
            return .{ .string = times.strftime(allocator, format, m) catch return error.OutOfMemory };
        },
        .httpdate => {
            const utc: times.Moment = .{ .sec = d.sec, .nsec = d.nsec, .utc = true };
            return .{ .string = times.strftime(allocator, "%a, %d %b %Y %H:%M:%S GMT", utc) catch return error.OutOfMemory };
        },
        .rfc2822, .rfc822 => return .{ .string = times.strftime(allocator, "%a, %-d %b %Y %H:%M:%S %z", m) catch return error.OutOfMemory },
        .ctime, .asctime => return .{ .string = times.strftime(allocator, "%a %b %e %H:%M:%S %Y", m) catch return error.OutOfMemory },
        .to_date => return if (d.kind == .date) .{ .object = object } else try dateObject(env, allocator, .date, d.nanos(), d.offset),
        .to_datetime => return if (d.kind == .datetime) .{ .object = object } else try dateObject(env, allocator, .datetime, d.nanos(), 0),
        .to_time => {
            // A `Date` becomes local midnight; a `DateTime` keeps its offset.
            if (d.kind == .datetime) return try timeObject(env, allocator, d.nanos(), .{ .fixed = d.offset });
            return try timeObject(env, allocator, wallClockNanos(env, allocator, d.localDays() * dates.secs_per_day, .local), .local);
        },
        .@"+" => return try dateObject(env, allocator, d.kind, d.nanos() + try dateDaysNanos(env, allocator, args[0]), d.offset),
        .@"-" => return try dateMinus(env, allocator, d, args[0]),
        .@">>" => return try dateAddMonths(env, allocator, d, try expectInteger(args[0])),
        .@"<<" => return try dateAddMonths(env, allocator, d, -(try expectInteger(args[0]))),
        .next_day, .prev_day => {
            const days = if (args.len == 1) try expectInteger(args[0]) else 1;
            return try dateAddDays(env, allocator, d, if (method == .next_day) days else -@as(i128, days));
        },
        .next_month, .prev_month, .next_year, .prev_year => {
            const count = if (args.len == 1) try expectInteger(args[0]) else 1;
            if (@abs(count) > 2_000_000_000) return dateError(env, allocator, "invalid date");
            const months = switch (method) {
                .next_month => count,
                .prev_month => -count,
                .next_year => count * 12,
                else => -count * 12,
            };
            return try dateAddMonths(env, allocator, d, months);
        },
        .next, .succ => return try dateAddDays(env, allocator, d, 1),
        .@"<=>" => {
            const order = dateCompare(env, d, args[0]) orelse return .{ .nil = {} };
            return .{ .integer = switch (order) {
                .lt => -1,
                .eq => 0,
                .gt => 1,
            } };
        },
        .@"==" => return .{ .boolean = dateCompare(env, d, args[0]) == .eq },
        .@"eql?" => return .{ .boolean = dateCompare(env, d, args[0]) == .eq and dateOf(args[0].object).?.kind == d.kind },
        .@"===" => {
            // The same calendar day, whatever the time.
            if (args[0] != .object or !isDateObject(env, args[0].object)) return .{ .boolean = false };
            return .{ .boolean = dateOf(args[0].object).?.localDays() == d.localDays() };
        },
        .@"<", .@">", .@"<=", .@">=" => {
            const op: ast.BinOp = switch (method) {
                .@"<" => .lt,
                .@">" => .gt,
                .@"<=" => .leq,
                else => .geq,
            };
            return try evalDateBinary(op, object, args[0], env, allocator);
        },
        .upto => return try dateEach(env, allocator, writer, object, d, args[0], 1, block),
        .downto => return try dateEach(env, allocator, writer, object, d, args[0], -1, block),
        .step => return try dateEach(env, allocator, writer, object, d, args[0], if (args.len == 2) try expectInteger(args[1]) else 1, block),
        .hour => return .{ .integer = f.hour },
        .min, .minute => return .{ .integer = f.min },
        .sec, .second => return .{ .integer = f.sec },
        .sec_fraction, .second_fraction => return try rationalValue(env, allocator, d.nsec, times.ns_per_s),
        .offset => return try rationalValue(env, allocator, d.offset, dates.secs_per_day),
        .zone => return .{ .string = allocator.dupe(u8, dates.offsetName(&zone, d.offset)) catch return error.OutOfMemory },
        .new_offset => {
            const offset = if (args.len == 1) try dateOffsetArg(args[0]) else 0;
            return try dateObject(env, allocator, .datetime, d.nanos(), offset);
        },
    }
}

//------------------------------------------------------------------------------
// Process
//
// `Process` is a builtin module over the host process: its ids, `exit`,
// `fork`, `spawn`, `wait`, `kill`, and `clock_gettime`. A reaped child's
// status is a `Process::Status` special object holding its `pid` and raw
// wait `status`. The OS calls live in `process.zig`.
//------------------------------------------------------------------------------

/// `object` as a `processes.Status`, or `null` when it isn't a
/// `Process::Status`. Checked by class name so `puts`/`p` can render one.
fn processStatusOf(object: *value.Object) ?processes.Status {
    if (!std.mem.eql(u8, object.class.name, "Process::Status")) return null;
    const pid = object.ivars.get("pid") orelse return null;
    const status = object.ivars.get("status") orelse return null;
    if (pid != .integer or status != .integer) return null;
    return .{ .pid = pid.integer, .raw = @intCast(status.integer) };
}

fn processStatusObject(env: *Environment, allocator: std.mem.Allocator, status: processes.Status) EvalError!Value {
    const object = try specialObject(env.root(), allocator, "Process::Status");
    try specialIvar(object, allocator, "pid", .{ .integer = status.pid });
    try specialIvar(object, allocator, "status", .{ .integer = status.raw });
    return .{ .object = object };
}

/// Raise the `Errno` exception for a failed process call.
fn processError(env: *Environment, allocator: std.mem.Allocator, err: processes.Error, detail: ?[]const u8) EvalError {
    const class_name, const message = switch (err) {
        error.SystemResources => .{ "Errno::EAGAIN", "Resource temporarily unavailable" },
        error.NoChildProcesses => .{ "Errno::ECHILD", "No child processes" },
        error.NoSuchProcess => .{ "Errno::ESRCH", "No such process" },
        error.PermissionDenied => .{ "Errno::EPERM", "Operation not permitted" },
        error.InvalidArgument => .{ "Errno::EINVAL", "Invalid argument" },
        error.FileNotFound => .{ "Errno::ENOENT", "No such file or directory" },
        error.AccessDenied => .{ "Errno::EACCES", "Permission denied" },
        error.Unsupported => .{ "NotImplementedError", "Function not implemented on this platform" },
        error.Unexpected => .{ "SystemCallError", "unknown error" },
    };
    return raiseNamed(env, allocator, class_name, message, detail);
}

/// A signal argument: a number, or a name with or without `SIG`.
fn signalArg(env: *Environment, allocator: std.mem.Allocator, val: Value) EvalError!u8 {
    const name = switch (val) {
        .integer => |i| return std.math.cast(u8, i) orelse raiseNamed(env, allocator, "ArgumentError", "invalid signal number", null),
        .string, .symbol => |s| s,
        else => return error.TypeMismatch,
    };
    return processes.signalNumber(name) orelse raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "unsupported signal 'SIG{s}'", .{name}) catch return error.OutOfMemory, null);
}

/// The argv a `spawn` command string runs: split on whitespace like Ruby
/// does, or through `/bin/sh -c` when it uses any shell syntax.
fn commandArgv(allocator: std.mem.Allocator, command: []const u8) EvalError![]const []const u8 {
    if (std.mem.indexOfAny(u8, command, "*?{}[]<>()~&|\\$;'`\"\n#=%") != null) {
        const argv = allocator.alloc([]const u8, 3) catch return error.OutOfMemory;
        argv[0..3].* = .{ "/bin/sh", "-c", command };
        return argv;
    }
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, command, " \t");
    while (it.next()) |word| words.append(allocator, word) catch return error.OutOfMemory;
    if (words.items.len == 0) return error.ArgumentError;
    return words.toOwnedSlice(allocator) catch error.OutOfMemory;
}

/// The environment a spawned child gets: `ENV`, with `overrides` applied
/// (a `nil` value unsets the variable).
fn childEnviron(env: *Environment, allocator: std.mem.Allocator, overrides: ?*value.Hash) EvalError!std.process.Environ.Map {
    var map: std.process.Environ.Map = .init(allocator);
    const table = try envTable(env, allocator);
    var it = table.entries.iterator();
    while (it.next()) |entry| {
        const key = hash.decodeKey(entry.key_ptr.*);
        if (key != .string or entry.value_ptr.* != .string) continue;
        map.put(key.string, entry.value_ptr.string) catch return error.OutOfMemory;
    }
    if (overrides) |extra| {
        var extra_it = extra.entries.iterator();
        while (extra_it.next()) |entry| {
            const key = try stringArg(hash.decodeKey(entry.key_ptr.*));
            switch (entry.value_ptr.*) {
                .nil => _ = map.swapRemove(key),
                .string => |s| map.put(key, s) catch return error.OutOfMemory,
                else => return error.TypeMismatch,
            }
        }
    }
    return map;
}

/// The arguments of `spawn`/`exec`: `[env,] command... [, options]`.
const Command = struct {
    argv: []const []const u8,
    overrides: ?*value.Hash,
    /// The `chdir:` option.
    cwd: ?[]const u8,
};

fn commandArgs(env: *Environment, allocator: std.mem.Allocator, args: []const Value) EvalError!Command {
    var rest = args;
    var overrides: ?*value.Hash = null;
    if (rest.len > 0 and rest[0] == .hash) {
        overrides = rest[0].hash;
        rest = rest[1..];
    }
    var cwd: ?[]const u8 = null;
    if (rest.len > 0 and rest[rest.len - 1] == .hash) {
        var it = rest[rest.len - 1].hash.entries.iterator();
        while (it.next()) |entry| {
            const key = hash.decodeKey(entry.key_ptr.*);
            if (key == .symbol and std.mem.eql(u8, key.symbol, "chdir")) {
                cwd = try filePathArg(entry.value_ptr.*, env);
                continue;
            }
            const shown = try valueToS(key, allocator);
            return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "wrong exec option symbol: {s}", .{shown}) catch return error.OutOfMemory, null);
        }
        rest = rest[0 .. rest.len - 1];
    }
    if (rest.len == 0) return error.ArgumentError;
    const argv = if (rest.len == 1) try commandArgv(allocator, try stringArg(rest[0])) else blk: {
        const list = allocator.alloc([]const u8, rest.len) catch return error.OutOfMemory;
        for (rest, list) |arg, *slot| slot.* = try stringArg(arg);
        break :blk list;
    };
    return .{ .argv = argv, .overrides = overrides, .cwd = cwd };
}

/// `Process.spawn([env,] command... [, options])`: start a program and
/// return its pid without waiting for it. The only option is `chdir:`.
fn processSpawn(env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer, args: []const Value) EvalError!Value {
    const command = try commandArgs(env, allocator, args);
    var map = try childEnviron(env, allocator, command.overrides);
    defer map.deinit();
    // The child writes straight to the shared stdout, so what's buffered
    // here must come out first.
    writer.flush() catch {};
    if (!processes.supported) return processError(env, allocator, error.Unsupported, "spawn");
    const cwd: std.process.Child.Cwd = if (command.cwd) |path| .{ .path = path } else .inherit;
    const child = std.process.spawn(fileIo(env), .{ .argv = command.argv, .environ_map = &map, .cwd = cwd }) catch |err| return fileError(env, allocator, err, command.argv[0]);
    return .{ .integer = child.id.? };
}

/// `Process.exec([env,] command... [, options])`: replace this process
/// with a program, taking the same arguments as `spawn`. Returns only by
/// raising. Unlike Ruby, the `EXIT` trap doesn't run, since the process
/// image is gone.
fn processExec(env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer, args: []const Value) EvalError!Value {
    const command = try commandArgs(env, allocator, args);
    var map = try childEnviron(env, allocator, command.overrides);
    defer map.deinit();
    if (command.cwd) |path| processes.chdir(path) catch |err| return processError(env, allocator, err, path);
    writer.flush() catch {};
    const err = std.process.replace(fileIo(env), .{ .argv = command.argv, .environ_map = &map });
    return fileError(env, allocator, err, command.argv[0]);
}

/// `Process.fork`: in the parent, the child's pid; in the child, `nil`, or
/// with a block, run the block and exit (0, or 1 if it raised).
fn processFork(env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer, block: ?*value.Closure) EvalError!Value {
    // Anything still buffered would otherwise be written by both processes.
    writer.flush() catch {};
    const pid = processes.fork() catch |err| return processError(env, allocator, err, "fork(2)");
    if (pid != 0) return .{ .integer = pid };
    const b = block orelse return .{ .nil = {} };
    var status: u8 = if (invokeClosureValues(b, &.{}, allocator, writer)) |_| 0 else |_| 1;
    runExitTrap(env, allocator, writer) catch {
        status = 1;
    };
    writer.flush() catch {};
    std.process.exit(status);
}

/// `Process.clock_gettime(clock_id, unit = :float_second)`.
fn processClockGettime(env: *Environment, allocator: std.mem.Allocator, args: []const Value) EvalError!Value {
    try expectArity(args, 1, 2);
    const clock_id = try expectInteger(args[0]);
    const clock: std.Io.Clock = switch (clock_id) {
        0 => .real,
        1 => .awake,
        2 => .cpu_process,
        3 => .cpu_thread,
        else => return raiseNamed(env, allocator, "Errno::EINVAL", "Invalid argument", std.fmt.allocPrint(allocator, "clock_gettime({d})", .{clock_id}) catch return error.OutOfMemory),
    };
    const nanos: i128 = clock.now(fileIo(env)).nanoseconds;
    const unit = if (args.len == 2) switch (args[1]) {
        .symbol => |s| s,
        else => return error.TypeMismatch,
    } else "float_second";
    const Unit = enum { float_second, float_millisecond, float_microsecond, second, millisecond, microsecond, nanosecond };
    const per: i128 = switch (std.meta.stringToEnum(Unit, unit) orelse return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "unexpected unit: {s}", .{unit}) catch return error.OutOfMemory, null)) {
        .float_second, .second => times.ns_per_s,
        .float_millisecond, .millisecond => std.time.ns_per_ms,
        .float_microsecond, .microsecond => std.time.ns_per_us,
        .nanosecond => 1,
    };
    if (std.mem.startsWith(u8, unit, "float_")) return .{ .float = @as(f64, @floatFromInt(nanos)) / @as(f64, @floatFromInt(per)) };
    return .{ .integer = @intCast(@divFloor(nanos, per)) };
}

/// The message a script runner prints for an evaluation error that
/// escaped the script (not a Fola exception, which carries its own).
pub fn errorMessage(err: EvalError) []const u8 {
    return switch (err) {
        error.TypeMismatch => "type mismatch",
        error.DivisionByZero => "division by zero",
        error.UndefinedVariable => "undefined local variable",
        error.UndefinedConstant => "undefined constant",
        error.UnknownMethod => "undefined method",
        error.ArgumentError => "wrong number of arguments",
        error.IndexError => "index out of bounds",
        error.KeyError => "key not found",
        error.NoBlockGiven => "no block given (yield)",
        error.UnsupportedNode => "unsupported syntax",
        error.OutOfMemory => "out of memory",
        error.WriteFailed => "write failed",
        error.Return => "unexpected return",
        error.Retry => "retry outside rescue",
        error.RaisedException => "unhandled exception",
        error.Thrown => "uncaught throw",
        error.ThreadKilled => "thread killed",
    };
}

const WasiMethod = enum { File, Dir, @"wasm?", args, environ, getenv, preopens, clock_time, random_bytes, exit };

/// `WASI.<method>` (`require 'wasi'`): the WASI system interface. `File`
/// and `Dir` are the ordinary classes, whose I/O already maps onto WASI's
/// `path_open`/`fd_read`/`fd_write` calls in a WASI build; the rest expose
/// the arguments, environment, preopened directories, clocks and random
/// source the host runtime grants. Off WASI the same calls answer from the
/// host OS, so a script runs unchanged under `fola run`.
fn evalWasiClassCall(class_obj: *value.Class, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (!isBuiltinClass(env, class_obj, "WASI")) return null;
    const method = std.meta.stringToEnum(WasiMethod, n.method) orelse return null;
    if (method == .exit) return try evalExitOrAbort(n, env, allocator, writer, false);
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .exit => unreachable,
        .File, .Dir => {
            try expectArity(args, 0, 0);
            return .{ .class = try getBuiltinClass(env.root(), allocator, @tagName(method)) };
        },
        .@"wasm?" => {
            try expectArity(args, 0, 0);
            return .{ .boolean = wasi.is_wasi };
        },
        .args => {
            try expectArity(args, 0, 0);
            const list = array.create(allocator) catch return error.OutOfMemory;
            for (env.root().argv) |arg| list.append(allocator, .{ .string = arg }) catch return error.OutOfMemory;
            return .{ .array = list };
        },
        .environ => {
            try expectArity(args, 0, 0);
            return .{ .hash = hash.copy(allocator, try envTable(env, allocator)) catch |err| return mapHashError(err) };
        },
        .getenv => {
            try expectArity(args, 1, 1);
            const name = try stringArg(args[0]);
            return (hash.get(try envTable(env, allocator), allocator, .{ .string = name }) catch |err| return mapHashError(err)) orelse .nil;
        },
        .preopens => {
            try expectArity(args, 0, 0);
            const dirs_list = wasi.preopens(allocator) catch return error.OutOfMemory;
            defer allocator.free(dirs_list);
            const list = array.create(allocator) catch return error.OutOfMemory;
            for (dirs_list) |p| list.append(allocator, .{ .string = p.path }) catch return error.OutOfMemory;
            return .{ .array = list };
        },
        .clock_time => {
            try expectArity(args, 0, 1);
            const clock: wasi.Clock = if (args.len == 0) .realtime else switch (args[0]) {
                .symbol, .string => |name| std.meta.stringToEnum(wasi.Clock, name) orelse return raiseNamed(env, allocator, "ArgumentError", "unknown clock (expected :realtime, :monotonic or :process_cputime)", null),
                else => return error.TypeMismatch,
            };
            const ns = wasi.clockTime(clock) catch return raiseNamed(env, allocator, "SystemCallError", "clock_time_get failed", null);
            return .{ .integer = std.math.cast(i64, ns) orelse std.math.maxInt(i64) };
        },
        .random_bytes => {
            try expectArity(args, 1, 1);
            const count = std.math.cast(usize, try expectInteger(args[0])) orelse return raiseNamed(env, allocator, "ArgumentError", "negative byte count", null);
            const bytes = allocator.alloc(u8, count) catch return error.OutOfMemory;
            wasi.randomBytes(bytes) catch return raiseNamed(env, allocator, "SystemCallError", "random_get failed", null);
            return .{ .string = bytes };
        },
    }
}

const ProcessClassMethod = enum {
    pid,
    ppid,
    uid,
    gid,
    euid,
    egid,
    exit,
    @"exit!",
    abort,
    fork,
    spawn,
    exec,
    wait,
    waitpid,
    wait2,
    waitpid2,
    kill,
    clock_gettime,
    last_status,
    Status,
    WNOHANG,
    CLOCK_REALTIME,
    CLOCK_MONOTONIC,
    CLOCK_PROCESS_CPUTIME_ID,
    CLOCK_THREAD_CPUTIME_ID,
};

/// Dispatch a method on the `Process` module; `null` for any other class or
/// method.
fn evalProcessClassCall(class_obj: *value.Class, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (!isBuiltinClass(env, class_obj, "Process")) return null;
    const method = std.meta.stringToEnum(ProcessClassMethod, n.method) orelse return null;
    switch (method) {
        .exit => return try evalExitOrAbort(n, env, allocator, writer, false),
        .abort => return try evalExitOrAbort(n, env, allocator, writer, true),
        .@"exit!" => {
            // Like `exit`, but failing by default and skipping the `EXIT`
            // trap.
            _ = env.root().traps.remove(0);
            if (n.args.len == 0) {
                writer.flush() catch {};
                std.process.exit(1);
            }
            return try evalExitOrAbort(n, env, allocator, writer, false);
        },
        else => {},
    }
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .exit, .@"exit!", .abort => unreachable,
        .pid, .ppid, .uid, .gid, .euid, .egid => {
            try expectArity(args, 0, 0);
            return .{ .integer = switch (method) {
                .pid => processes.pid(),
                .ppid => processes.ppid(),
                .uid => processes.uid(),
                .gid => processes.gid(),
                .euid => processes.euid(),
                else => processes.egid(),
            } };
        },
        .fork => {
            try expectArity(args, 0, 0);
            return try processFork(env, allocator, writer, block);
        },
        .spawn => return try processSpawn(env, allocator, writer, args),
        .exec => return try processExec(env, allocator, writer, args),
        .wait, .waitpid, .wait2, .waitpid2 => {
            // `Process.wait(pid = -1, flags = 0)`: the reaped child's pid,
            // or `nil` under `WNOHANG`; `wait2` pairs it with its status.
            try expectArity(args, 0, 2);
            const target = if (args.len > 0 and args[0] != .nil) try expectInteger(args[0]) else -1;
            const flags = if (args.len > 1 and args[1] != .nil) try expectInteger(args[1]) else 0;
            const status = (processes.wait(target, flags) catch |err| return processError(env, allocator, err, null)) orelse return .{ .nil = {} };
            const status_value = try processStatusObject(env, allocator, status);
            env.root().last_status = status_value;
            if (method == .wait or method == .waitpid) return .{ .integer = status.pid };
            const pair = [_]Value{ .{ .integer = status.pid }, status_value };
            return .{ .array = array.copy(allocator, &pair) catch return error.OutOfMemory };
        },
        .kill => {
            // `Process.kill(signal, *pids)`: the number of processes signaled.
            try expectArity(args, 2, null);
            const sig = try signalArg(env, allocator, args[0]);
            for (args[1..]) |pid| processes.kill(try expectInteger(pid), sig) catch |err| return processError(env, allocator, err, null);
            return .{ .integer = @intCast(args.len - 1) };
        },
        .clock_gettime => return try processClockGettime(env, allocator, args),
        .last_status, .Status, .WNOHANG, .CLOCK_REALTIME, .CLOCK_MONOTONIC, .CLOCK_PROCESS_CPUTIME_ID, .CLOCK_THREAD_CPUTIME_ID => {
            try expectArity(args, 0, 0);
            return switch (method) {
                .last_status => env.root().last_status,
                .Status => .{ .class = try getBuiltinClass(env.root(), allocator, "Process::Status") },
                .WNOHANG => .{ .integer = processes.wnohang },
                .CLOCK_REALTIME => .{ .integer = 0 },
                .CLOCK_MONOTONIC => .{ .integer = 1 },
                .CLOCK_PROCESS_CPUTIME_ID => .{ .integer = 2 },
                else => .{ .integer = 3 },
            };
        },
    }
}

const ProcessStatusMethod = enum { pid, to_i, exitstatus, @"success?", @"exited?", @"signaled?", termsig, @"stopped?", stopsig, to_s, inspect, @"==" };

/// Dispatch an instance method on a `Process::Status`; `null` for any other
/// object or method name.
fn evalProcessStatusCall(object: *value.Object, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (!isBuiltinClass(env, object.class, "Process::Status")) return null;
    const status = processStatusOf(object) orelse return null;
    const method = std.meta.stringToEnum(ProcessStatusMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    try expectArity(args, @intFromBool(method == .@"=="), @intFromBool(method == .@"=="));
    const optional = struct {
        fn int(v: ?u8) Value {
            return if (v) |i| .{ .integer = i } else .{ .nil = {} };
        }
    };
    var buf: [64]u8 = undefined;
    return switch (method) {
        .pid => .{ .integer = status.pid },
        .to_i => .{ .integer = status.raw },
        .exitstatus => optional.int(status.exitStatus()),
        .@"success?" => if (status.success()) |ok| .{ .boolean = ok } else .{ .nil = {} },
        .@"exited?" => .{ .boolean = status.exited() },
        .@"signaled?" => .{ .boolean = status.signaled() },
        .termsig => optional.int(status.termSig()),
        .@"stopped?" => .{ .boolean = status.stopped() },
        .stopsig => optional.int(status.stopSig()),
        .to_s => .{ .string = allocator.dupe(u8, status.describe(&buf)) catch return error.OutOfMemory },
        .inspect => .{ .string = std.fmt.allocPrint(allocator, "#<Process::Status: {s}>", .{status.describe(&buf)}) catch return error.OutOfMemory },
        .@"==" => .{ .boolean = switch (args[0]) {
            .integer => |i| i == status.raw,
            .object => |o| if (processStatusOf(o)) |other| other.raw == status.raw and other.pid == status.pid else false,
            else => false,
        } },
    };
}

//------------------------------------------------------------------------------
// Signal
//
// `Signal.trap` sets a signal's disposition in `process.zig`: a block or
// `"EXIT"` handles it, which only marks it pending; the evaluator runs the
// handlers for pending signals between statements (`runPendingTraps`), so
// a handler never interrupts a statement halfway. Handlers are kept in the
// root scope's `traps`, and run against the top-level scope rather than the
// one `trap` was called from, which may be gone by the time one arrives.
// `EXIT` (0) isn't a real signal: its handler runs when the script ends,
// through `exit`/`abort`, or at the end of a forked block (`runExitTrap`).
//------------------------------------------------------------------------------

/// `Signal.trap(signal, command)` or `Signal.trap(signal) { |signo| ... }`,
/// also `Kernel#trap`: install a handler, returning the previous one.
fn evalTrap(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const root = env.root();
    var handler: Value = undefined;
    if (n.block) |block_node| {
        try expectArity(args, 1, 1);
        const closure = allocator.create(value.Closure) catch return error.OutOfMemory;
        closure.* = .{ .params = block_node.block.params, .body = block_node.block.body, .env = root };
        handler = .{ .closure = closure };
    } else {
        try expectArity(args, 2, 2);
        handler = switch (args[1]) {
            .nil => .{ .nil = {} },
            .string => |command| .{ .string = trapCommand(command) orelse {
                return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "unsupported trap command: {s}", .{command}) catch return error.OutOfMemory, null);
            } },
            else => return error.TypeMismatch,
        };
    }
    const sig = try signalArg(env, allocator, args[0]);
    const signame = processes.signalName(sig) orelse "EXIT";
    if (processes.isReserved(sig)) {
        return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "can't trap reserved signal: SIG{s}", .{signame}) catch return error.OutOfMemory, null);
    }
    if (sig != 0) {
        const disposition: processes.Disposition = switch (handler) {
            .nil => .ignore,
            .string => |command| if (std.mem.eql(u8, command, "IGNORE"))
                .ignore
            else if (std.mem.eql(u8, command, "EXIT"))
                .handle
            else
                .default,
            else => .handle,
        };
        processes.setDisposition(sig, disposition) catch |err| {
            return processError(env, allocator, err, std.fmt.allocPrint(allocator, "SIG{s}", .{signame}) catch return error.OutOfMemory);
        };
    }
    const previous = root.traps.get(sig) orelse if (sig == 0) Value{ .nil = {} } else Value{ .string = "DEFAULT" };
    root.traps.put(root.allocator, sig, handler) catch return error.OutOfMemory;
    return previous;
}

/// A trap command String as `traps` keeps it, or `null` when unsupported.
/// (Ruby would evaluate any other String as code.)
fn trapCommand(command: []const u8) ?[]const u8 {
    if (command.len == 0 or std.mem.eql(u8, command, "SIG_IGN") or std.mem.eql(u8, command, "IGNORE")) return "IGNORE";
    if (std.mem.eql(u8, command, "SIG_DFL") or std.mem.eql(u8, command, "DEFAULT")) return "DEFAULT";
    if (std.mem.eql(u8, command, "SYSTEM_DEFAULT")) return "SYSTEM_DEFAULT";
    if (std.mem.eql(u8, command, "EXIT")) return "EXIT";
    return null;
}

/// Run the handlers for the signals that have arrived, lowest first.
fn runPendingTraps(env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    const root = env.root();
    if (root.running_traps) return;
    var set = processes.takePending();
    if (set == 0) return;
    root.running_traps = true;
    defer root.running_traps = false;
    while (set != 0) : (set &= set - 1) {
        const sig: u8 = @intCast(@ctz(set));
        switch (root.traps.get(sig) orelse continue) {
            .closure => |closure| _ = try invokeClosureValues(closure, &.{.{ .integer = sig }}, allocator, writer),
            .string => |command| if (std.mem.eql(u8, command, "EXIT")) {
                try runExitTrap(env, allocator, writer);
                writer.flush() catch {};
                std.process.exit(0);
            },
            else => {},
        }
    }
}

/// Run the `EXIT` trap's block, if any, once.
pub fn runExitTrap(env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    const root = env.root();
    const handler = root.traps.fetchRemove(0) orelse return;
    if (handler.value == .closure) _ = try invokeClosureValues(handler.value.closure, &.{.{ .integer = 0 }}, allocator, writer);
}

const SignalClassMethod = enum { trap, list, signame };

/// Dispatch a method on the `Signal` module; `null` for any other class or
/// method.
fn evalSignalClassCall(class_obj: *value.Class, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (!isBuiltinClass(env, class_obj, "Signal")) return null;
    const method = std.meta.stringToEnum(SignalClassMethod, n.method) orelse return null;
    if (method == .trap) return try evalTrap(n, env, allocator, writer);
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .trap => unreachable,
        .list => {
            // `{"EXIT" => 0, "HUP" => 1, ...}`
            try expectArity(args, 0, 0);
            const table = hash.create(allocator) catch return error.OutOfMemory;
            _ = hash.set(table, allocator, .{ .string = "EXIT" }, .{ .integer = 0 }) catch |err| return mapHashError(err);
            for (processes.signals) |sig| {
                _ = hash.set(table, allocator, .{ .string = sig.name }, .{ .integer = sig.number }) catch |err| return mapHashError(err);
            }
            return .{ .hash = table };
        },
        .signame => {
            try expectArity(args, 1, 1);
            const number = try expectInteger(args[0]);
            if (number == 0) return .{ .string = "EXIT" };
            const sig = std.math.cast(u8, number) orelse return .{ .nil = {} };
            return if (processes.signalName(sig)) |name| .{ .string = name } else .{ .nil = {} };
        },
    }
}

//------------------------------------------------------------------------------
// Persistence
//------------------------------------------------------------------------------

fn persistenceError(env: *Environment, allocator: std.mem.Allocator, err: marshal.Error) EvalError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidData => raiseNamed(env, allocator, "ArgumentError", "invalid Marshal data", null),
        error.UnsupportedType => raiseNamed(env, allocator, "TypeError", "unsupported Marshal type or circular reference", null),
        error.TooDeep => raiseNamed(env, allocator, "ArgumentError", "Marshal data is too deeply nested", null),
    };
}

fn storeData(object: *value.Object) EvalError!*value.Hash {
    const data = try specialGet(object, "data");
    if (data != .hash) return error.TypeMismatch;
    return data.hash;
}

fn storePath(object: *value.Object) EvalError![]const u8 {
    const path = try specialGet(object, "path");
    if (path != .string) return error.TypeMismatch;
    return path.string;
}

fn saveStore(object: *value.Object, env: *Environment, allocator: std.mem.Allocator) EvalError!void {
    const bytes = marshal.dump(allocator, .{ .hash = try storeData(object) }) catch |err| return persistenceError(env, allocator, err);
    defer allocator.free(bytes);
    const path = try storePath(object);
    const temporary = std.fmt.allocPrint(allocator, "{s}.tmp", .{path}) catch return error.OutOfMemory;
    defer allocator.free(temporary);
    _ = file.writeFile(fileIo(env), temporary, bytes, false) catch |err| return fileError(env, allocator, err, temporary);
    file.rename(fileIo(env), temporary, path) catch |err| {
        file.delete(fileIo(env), temporary) catch {};
        return fileError(env, allocator, err, path);
    };
}

fn newStore(class_obj: *value.Class, path: []const u8, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    const object = try specialObject(env.root(), allocator, class_obj.name);
    try specialIvar(object, allocator, "path", .{ .string = try allocator.dupe(u8, path) });
    const bytes = file.readFile(fileIo(env), allocator, path) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return fileError(env, allocator, err, path),
    };
    var data = try hash.create(allocator);
    if (bytes) |contents| {
        defer allocator.free(contents);
        const loaded = marshal.load(allocator, contents) catch |err| return persistenceError(env, allocator, err);
        if (loaded != .hash) return raiseNamed(env, allocator, "ArgumentError", "invalid store data", null);
        data = loaded.hash;
    }
    try specialIvar(object, allocator, "data", .{ .hash = data });
    try specialIvar(object, allocator, "transaction", .{ .boolean = false });
    try specialIvar(object, allocator, "readonly", .{ .boolean = false });
    try specialIvar(object, allocator, "closed", .{ .boolean = false });
    if (bytes == null and !isBuiltinClass(env, class_obj, "PStore")) try saveStore(object, env, allocator);
    return .{ .object = object };
}

fn evalPersistenceClassCall(class_obj: *value.Class, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (isBuiltinClass(env, class_obj, "Marshal")) {
        if (!std.mem.eql(u8, n.method, "dump") and !std.mem.eql(u8, n.method, "load")) return null;
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        try expectArity(args, 1, 1);
        if (std.mem.eql(u8, n.method, "dump")) return .{ .string = marshal.dump(allocator, args[0]) catch |err| return persistenceError(env, allocator, err) };
        return marshal.load(allocator, try stringArg(args[0])) catch |err| return persistenceError(env, allocator, err);
    }
    if (!isBuiltinClass(env, class_obj, "DBM") and !isBuiltinClass(env, class_obj, "SDBM") and !isBuiltinClass(env, class_obj, "PStore")) return null;
    if (!std.mem.eql(u8, n.method, "new") and !std.mem.eql(u8, n.method, "open")) return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    try expectArity(args, 1, 1);
    const result = try newStore(class_obj, try stringArg(args[0]), env, allocator);
    if (block) |b| {
        defer result.object.ivars.put(allocator, "closed", .{ .boolean = true }) catch {};
        return try invokeClosureValues(b, &.{result}, allocator, writer);
    }
    return result;
}

fn evalStoreObjectCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const pstore = isBuiltinClass(env, object.class, "PStore");
    if (!pstore and !isBuiltinClass(env, object.class, "DBM") and !isBuiltinClass(env, object.class, "SDBM")) return null;
    const Method = enum { @"[]", @"[]=", fetch, delete, keys, roots, @"root?", @"key?", @"has_key?", length, size, close, @"closed?", transaction, path };
    const method = std.meta.stringToEnum(Method, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    if ((try specialGet(object, "closed")).boolean and method != .@"closed?") return raiseNamed(env, allocator, "IOError", "closed store", null);
    const table = try storeData(object);
    switch (method) {
        .@"[]", .fetch => {
            try expectArity(args, 1, if (method == .fetch) 2 else 1);
            const key: Value = .{ .string = try stringArg(args[0]) };
            if (try hash.get(table, allocator, key)) |found| return found;
            if (method == .fetch) {
                if (args.len == 2) return args[1];
                return error.KeyError;
            }
            return .{ .nil = {} };
        },
        .@"[]=" => {
            try expectArity(args, 2, 2);
            if (pstore and !(try specialGet(object, "transaction")).boolean) return raiseNamed(env, allocator, "RuntimeError", "not in transaction", null);
            if (pstore and (try specialGet(object, "readonly")).boolean) return raiseNamed(env, allocator, "RuntimeError", "read-only transaction", null);
            const key: Value = .{ .string = try stringArg(args[0]) };
            const val: Value = if (pstore) args[1] else .{ .string = try stringArg(args[1]) };
            _ = try hash.set(table, allocator, key, val);
            if (!pstore) try saveStore(object, env, allocator);
            return val;
        },
        .delete => {
            try expectArity(args, 1, 1);
            if (pstore and !(try specialGet(object, "transaction")).boolean) return raiseNamed(env, allocator, "RuntimeError", "not in transaction", null);
            if (pstore and (try specialGet(object, "readonly")).boolean) return raiseNamed(env, allocator, "RuntimeError", "read-only transaction", null);
            const result: Value = (try hash.delete(table, allocator, .{ .string = try stringArg(args[0]) })) orelse .{ .nil = {} };
            if (!pstore) try saveStore(object, env, allocator);
            return result;
        },
        .keys, .roots => {
            try expectArity(args, 0, 0);
            return .{ .array = try hash.keys(allocator, table) };
        },
        .@"root?", .@"key?", .@"has_key?" => {
            try expectArity(args, 1, 1);
            return .{ .boolean = try hash.hasKey(table, allocator, .{ .string = try stringArg(args[0]) }) };
        },
        .length, .size => {
            try expectArity(args, 0, 0);
            return .{ .integer = @intCast(table.entries.count()) };
        },
        .path => {
            try expectArity(args, 0, 0);
            return .{ .string = try storePath(object) };
        },
        .close => {
            try expectArity(args, 0, 0);
            try specialIvar(object, allocator, "closed", .{ .boolean = true });
            return .{ .nil = {} };
        },
        .@"closed?" => {
            try expectArity(args, 0, 0);
            return try specialGet(object, "closed");
        },
        .transaction => {
            if (!pstore) return null;
            try expectArity(args, 0, 1);
            const b = block orelse return error.NoBlockGiven;
            if ((try specialGet(object, "transaction")).boolean) return raiseNamed(env, allocator, "RuntimeError", "nested transaction", null);
            const readonly = args.len == 1 and args[0].isTruthy();
            const snapshot = marshal.dump(allocator, .{ .hash = table }) catch |err| return persistenceError(env, allocator, err);
            defer allocator.free(snapshot);
            try specialIvar(object, allocator, "transaction", .{ .boolean = true });
            try specialIvar(object, allocator, "readonly", .{ .boolean = readonly });
            defer {
                object.ivars.put(allocator, "transaction", .{ .boolean = false }) catch {};
                object.ivars.put(allocator, "readonly", .{ .boolean = false }) catch {};
            }
            const result = invokeClosureValues(b, &.{.{ .object = object }}, allocator, writer) catch |err| {
                const restored = marshal.load(allocator, snapshot) catch return err;
                object.ivars.put(allocator, "data", restored) catch {};
                return err;
            };
            if (readonly) {
                // Values returned by [] may be mutable arrays or hashes.
                const restored = marshal.load(allocator, snapshot) catch |err| return persistenceError(env, allocator, err);
                try specialIvar(object, allocator, "data", restored);
            } else try saveStore(object, env, allocator);
            return result;
        },
    }
}

//------------------------------------------------------------------------------
// Databases: SQLite3 and Redis
//
// `SQLite3::Database` and `SQLite3::Statement` follow the sqlite3 gem. A
// database object keeps its raw `sqlite3 *` in the `handle` ivar (nil once
// closed) and a statement keeps its `sqlite3_stmt *` in `stmt` plus the
// database object it came from in `db`. The library is loaded at runtime;
// see `sqlite.zig`.
//
// `Redis` follows redis-rb: `Redis.new` only records where to connect, and
// the first command opens the connection (reopening it after `close` or a
// lost connection). Replies are read into the `rbuf` ivar until a whole
// RESP reply has arrived. The protocol lives in `redis.zig`, the socket
// calls in `socket.zig`.
//------------------------------------------------------------------------------

/// The exception classes reachable as `Redis::<name>`, with their
/// superclasses.
const redis_exceptions = [_]struct { name: []const u8, superclass: []const u8 }{
    .{ .name = "Redis::BaseError", .superclass = "StandardError" },
    .{ .name = "Redis::CommandError", .superclass = "Redis::BaseError" },
    .{ .name = "Redis::ProtocolError", .superclass = "Redis::BaseError" },
    .{ .name = "Redis::BaseConnectionError", .superclass = "Redis::BaseError" },
    .{ .name = "Redis::CannotConnectError", .superclass = "Redis::BaseConnectionError" },
    .{ .name = "Redis::ConnectionError", .superclass = "Redis::BaseConnectionError" },
    .{ .name = "Redis::TimeoutError", .superclass = "Redis::BaseConnectionError" },
};

/// The superclass of a `SQLite3::`/`Redis::` exception class (see
/// `getBuiltinClass`).
fn databaseSuperclassName(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "SQLite3::Exception")) return "StandardError";
    for (sqlite.exception_classes) |class_name| if (std.mem.eql(u8, name, class_name)) return "SQLite3::Exception";
    for (redis_exceptions) |e| if (std.mem.eql(u8, name, e.name)) return e.superclass;
    return null;
}

/// A raw C pointer stored in an ivar.
fn pointerValue(ptr: *const anyopaque) Value {
    return .{ .integer = @bitCast(@as(u64, @intFromPtr(ptr))) };
}

fn pointerIvar(comptime T: type, object: *value.Object, name: []const u8) ?*T {
    const v = object.ivars.get(name) orelse return null;
    if (v != .integer) return null;
    return @ptrFromInt(@as(usize, @intCast(@as(u64, @bitCast(v.integer)))));
}

fn sqliteApi(env: *Environment, allocator: std.mem.Allocator) EvalError!*const sqlite.Api {
    return sqlite.api() catch raiseNamed(env, allocator, "SQLite3::Exception", "libsqlite3 could not be loaded", null);
}

/// Raise the `SQLite3::` exception for the last failure on `db`.
fn sqliteError(env: *Environment, allocator: std.mem.Allocator, db: sqlite.Database) EvalError {
    const failure = db.lastError();
    const message = allocator.dupe(u8, failure.message) catch return error.OutOfMemory;
    return raiseNamed(env, allocator, sqlite.exceptionClass(failure.code), message, null);
}

/// The open connection behind a `SQLite3::Database` object.
fn sqliteDatabase(object: *value.Object, env: *Environment, allocator: std.mem.Allocator) EvalError!sqlite.Database {
    const handle = pointerIvar(sqlite.RawDb, object, "handle") orelse return raiseNamed(env, allocator, "SQLite3::Exception", "cannot use a closed database", null);
    return .{ .api = try sqliteApi(env, allocator), .handle = handle };
}

/// The prepared statement behind a `SQLite3::Statement` object.
fn sqliteStatement(object: *value.Object, env: *Environment, allocator: std.mem.Allocator) EvalError!sqlite.Statement {
    const handle = pointerIvar(sqlite.RawStmt, object, "stmt") orelse return raiseNamed(env, allocator, "SQLite3::Exception", "cannot use a closed statement", null);
    const db_object = (try specialGet(object, "db")).object;
    return .{ .db = try sqliteDatabase(db_object, env, allocator), .handle = handle };
}

fn sqliteBindValue(val: Value) EvalError!sqlite.Bind {
    return switch (val) {
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .string => |s| .{ .text = s },
        .symbol => |s| .{ .text = s },
        .boolean => |b| .{ .integer = @intFromBool(b) },
        .nil => .null,
        else => error.TypeMismatch,
    };
}

/// Bind `args` to `stmt`: positional values, one Array of them, or a Hash
/// of named parameters (`{id: 1}` binds `:id`, `@id`, or `$id`).
fn sqliteBindParams(stmt: sqlite.Statement, args: []const Value, env: *Environment, allocator: std.mem.Allocator) EvalError!void {
    if (args.len == 1 and args[0] == .hash) {
        var it = args[0].hash.entries.iterator();
        while (it.next()) |entry| {
            const key = hash.decodeKey(entry.key_ptr.*);
            const index: usize = switch (key) {
                .integer => |i| std.math.cast(usize, i) orelse return error.ArgumentError,
                .string, .symbol => |name| try sqliteParameterIndex(stmt, name, env, allocator),
                else => return error.TypeMismatch,
            };
            stmt.bind(index, try sqliteBindValue(entry.value_ptr.*)) catch return sqliteError(env, allocator, stmt.db);
        }
        return;
    }
    const values = if (args.len == 1 and args[0] == .array) args[0].array.items else args;
    for (values, 1..) |val, index| {
        stmt.bind(index, try sqliteBindValue(val)) catch return sqliteError(env, allocator, stmt.db);
    }
}

fn sqliteParameterIndex(stmt: sqlite.Statement, name: []const u8, env: *Environment, allocator: std.mem.Allocator) EvalError!usize {
    if (name.len > 0 and std.mem.indexOfScalar(u8, ":@$", name[0]) != null) {
        if (try stmt.parameterIndex(allocator, name)) |index| return index;
    } else for ([_][]const u8{ ":", "@", "$" }) |prefix| {
        const full = std.mem.concat(allocator, u8, &.{ prefix, name }) catch return error.OutOfMemory;
        if (try stmt.parameterIndex(allocator, full)) |index| return index;
    }
    const message = std.fmt.allocPrint(allocator, "no such bind parameter '{s}'", .{name}) catch return error.OutOfMemory;
    return raiseNamed(env, allocator, "SQLite3::Exception", message, null);
}

/// The current row of `stmt`: an Array, or a Hash keyed by column name
/// when `as_hash`.
fn sqliteRow(stmt: sqlite.Statement, as_hash: bool, allocator: std.mem.Allocator) EvalError!Value {
    const count = stmt.columnCount();
    const list = array.create(allocator) catch return error.OutOfMemory;
    const table = if (as_hash) hash.create(allocator) catch return error.OutOfMemory else null;
    for (0..count) |i| {
        const cell: Value = switch (stmt.column(i)) {
            .integer => |v| .{ .integer = v },
            .float => |v| .{ .float = v },
            .text, .blob => |bytes| .{ .string = allocator.dupe(u8, bytes) catch return error.OutOfMemory },
            .null => .{ .nil = {} },
        };
        if (table) |t| {
            const name = allocator.dupe(u8, stmt.columnName(i)) catch return error.OutOfMemory;
            _ = hash.set(t, allocator, .{ .string = name }, cell) catch |err| return mapHashError(err);
        } else list.append(allocator, cell) catch return error.OutOfMemory;
    }
    return if (table) |t| .{ .hash = t } else .{ .array = list };
}

/// Step `stmt` to completion, yielding each row to `block` (and returning
/// `nil`) or collecting the rows into an Array. `limit` stops early.
fn sqliteRows(stmt: sqlite.Statement, as_hash: bool, limit: ?usize, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const rows = array.create(allocator) catch return error.OutOfMemory;
    while (limit == null or rows.items.len < limit.?) {
        const has_row = stmt.step() catch return sqliteError(env, allocator, stmt.db);
        if (!has_row) break;
        const row = try sqliteRow(stmt, as_hash, allocator);
        if (block) |b| {
            _ = try invokeClosureValues(b, &.{row}, allocator, writer);
        } else rows.append(allocator, row) catch return error.OutOfMemory;
    }
    return if (block != null) .{ .nil = {} } else .{ .array = rows };
}

/// Prepare `sql`, bind `binds`, and run it (see `sqliteRows`); a `sql`
/// holding no statement yields no rows.
fn sqliteExecute(object: *value.Object, sql: []const u8, binds: []const Value, limit: ?usize, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const db = try sqliteDatabase(object, env, allocator);
    const stmt = (db.prepare(sql, null) catch return sqliteError(env, allocator, db)) orelse
        return if (block != null) .{ .nil = {} } else .{ .array = array.create(allocator) catch return error.OutOfMemory };
    defer stmt.finalize();
    try sqliteBindParams(stmt, binds, env, allocator);
    return sqliteRows(stmt, (try specialGet(object, "results_as_hash")).isTruthy(), limit, block, env, allocator, writer);
}

fn sqliteExecBatch(object: *value.Object, sql: []const u8, env: *Environment, allocator: std.mem.Allocator) EvalError!void {
    const db = try sqliteDatabase(object, env, allocator);
    db.execBatch(sql) catch return sqliteError(env, allocator, db);
}

fn closeSqliteDatabase(object: *value.Object, allocator: std.mem.Allocator) EvalError!void {
    const handle = pointerIvar(sqlite.RawDb, object, "handle") orelse return;
    // `close_v2` defers the real close until every statement is finalized.
    _ = (sqlite.api() catch unreachable).close_v2(handle);
    try specialIvar(object, allocator, "handle", .{ .nil = {} });
}

fn closeSqliteStatement(object: *value.Object, allocator: std.mem.Allocator) EvalError!void {
    const handle = pointerIvar(sqlite.RawStmt, object, "stmt") orelse return;
    _ = (sqlite.api() catch unreachable).finalize(handle);
    try specialIvar(object, allocator, "stmt", .{ .nil = {} });
}

fn openSqliteDatabase(args: []const Value, env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Object {
    try expectArity(args, 1, 2);
    const path = try filePathArg(args[0], env);
    var options: sqlite.OpenOptions = .{};
    var as_hash = false;
    if (args.len == 2) if (try jsonOptions(args[1])) |table| {
        if (try jsonOption(table, allocator, "readonly")) |v| options.readonly = v.isTruthy();
        if (try jsonOption(table, allocator, "results_as_hash")) |v| as_hash = v.isTruthy();
    };
    const a = try sqliteApi(env, allocator);
    const db = sqlite.Database.open(a, allocator, path, options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return raiseNamed(env, allocator, "SQLite3::CantOpenException", "unable to open database file", path),
    };
    const object = try specialObject(env.root(), allocator, "SQLite3::Database");
    try specialIvar(object, allocator, "handle", pointerValue(db.handle));
    try specialIvar(object, allocator, "path", .{ .string = allocator.dupe(u8, path) catch return error.OutOfMemory });
    try specialIvar(object, allocator, "results_as_hash", .{ .boolean = as_hash });
    return object;
}

/// `SQLite3.libversion`, the `SQLite3::`/`Redis::` class constants, and
/// `SQLite3::Database.new`/`open` and `Redis.new`; `null` for anything else.
fn evalDatabaseClassCall(class_obj: *value.Class, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (isBuiltinClass(env, class_obj, "SQLite3")) {
        if (n.args.len != 0) return null;
        if (std.mem.eql(u8, n.method, "libversion")) {
            return .{ .string = std.mem.span((try sqliteApi(env, allocator)).libversion()) };
        }
        const name = std.fmt.allocPrint(allocator, "SQLite3::{s}", .{n.method}) catch return error.OutOfMemory;
        if (std.mem.eql(u8, n.method, "Database") or std.mem.eql(u8, n.method, "Statement") or databaseSuperclassName(name) != null) {
            return .{ .class = try getBuiltinClass(env.root(), allocator, name) };
        }
        return null;
    }
    if (isBuiltinClass(env, class_obj, "SQLite3::Database")) {
        if (!std.mem.eql(u8, n.method, "new") and !std.mem.eql(u8, n.method, "open")) return null;
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        const object = try openSqliteDatabase(args, env, allocator);
        const b = block orelse return .{ .object = object };
        defer closeSqliteDatabase(object, allocator) catch {};
        return try invokeClosureValues(b, &.{.{ .object = object }}, allocator, writer);
    }
    if (isBuiltinClass(env, class_obj, "Redis")) {
        if (n.args.len == 0 and !std.mem.eql(u8, n.method, "new")) {
            const name = std.fmt.allocPrint(allocator, "Redis::{s}", .{n.method}) catch return error.OutOfMemory;
            if (databaseSuperclassName(name) == null) return null;
            return .{ .class = try getBuiltinClass(env.root(), allocator, name) };
        }
        if (!std.mem.eql(u8, n.method, "new")) return null;
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        try expectArity(args, 0, 1);
        return .{ .object = try newRedis(if (args.len == 1) args[0] else .{ .nil = {} }, env, allocator) };
    }
    return null;
}

const SqliteDatabaseMethod = enum {
    execute,
    query,
    execute_batch,
    get_first_row,
    get_first_value,
    prepare,
    last_insert_row_id,
    changes,
    transaction,
    commit,
    rollback,
    @"transaction_active?",
    results_as_hash,
    @"results_as_hash=",
    close,
    @"closed?",
};

const SqliteStatementMethod = enum { execute, bind_params, columns, column_count, @"reset!", close, @"closed?" };

/// Dispatch an instance method on a `SQLite3::Database`, `SQLite3::Statement`,
/// or `Redis`; `null` for any other object or method.
fn evalDatabaseObjectCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (isBuiltinClass(env, object.class, "SQLite3::Database")) {
        const method = std.meta.stringToEnum(SqliteDatabaseMethod, n.method) orelse return null;
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        return try evalSqliteDatabaseMethod(object, method, args, block, env, allocator, writer);
    }
    if (isBuiltinClass(env, object.class, "SQLite3::Statement")) {
        const method = std.meta.stringToEnum(SqliteStatementMethod, n.method) orelse return null;
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        return try evalSqliteStatementMethod(object, method, args, block, env, allocator, writer);
    }
    if (isBuiltinClass(env, object.class, "Redis")) {
        const method = std.meta.stringToEnum(RedisMethod, n.method) orelse return null;
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        return try evalRedisMethod(object, method, args, env, allocator);
    }
    return null;
}

fn evalSqliteDatabaseMethod(object: *value.Object, method: SqliteDatabaseMethod, args: []const Value, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    switch (method) {
        .execute, .query => {
            // `execute(sql, *binds) { |row| ... }`
            try expectArity(args, 1, null);
            return try sqliteExecute(object, try stringArg(args[0]), args[1..], null, block, env, allocator, writer);
        },
        .execute_batch => {
            try expectArity(args, 1, 1);
            try sqliteExecBatch(object, try stringArg(args[0]), env, allocator);
            return .{ .nil = {} };
        },
        .get_first_row, .get_first_value => {
            try expectArity(args, 1, null);
            const rows = try sqliteExecute(object, try stringArg(args[0]), args[1..], 1, null, env, allocator, writer);
            if (rows.array.items.len == 0) return .{ .nil = {} };
            const row = rows.array.items[0];
            if (method == .get_first_row) return row;
            return switch (row) {
                .array => |cells| if (cells.items.len > 0) cells.items[0] else .{ .nil = {} },
                .hash => |table| if (table.entries.count() > 0) table.entries.values()[0] else .{ .nil = {} },
                else => unreachable,
            };
        },
        .prepare => {
            try expectArity(args, 1, 1);
            const db = try sqliteDatabase(object, env, allocator);
            const stmt = (db.prepare(try stringArg(args[0]), null) catch return sqliteError(env, allocator, db)) orelse
                return raiseNamed(env, allocator, "SQLite3::Exception", "no SQL statement to prepare", null);
            const stmt_object = try specialObject(env.root(), allocator, "SQLite3::Statement");
            try specialIvar(stmt_object, allocator, "stmt", pointerValue(stmt.handle));
            try specialIvar(stmt_object, allocator, "db", .{ .object = object });
            const b = block orelse return .{ .object = stmt_object };
            defer closeSqliteStatement(stmt_object, allocator) catch {};
            return try invokeClosureValues(b, &.{.{ .object = stmt_object }}, allocator, writer);
        },
        .last_insert_row_id, .changes => {
            try expectArity(args, 0, 0);
            const db = try sqliteDatabase(object, env, allocator);
            return .{ .integer = if (method == .changes) db.changes() else db.lastInsertRowId() };
        },
        .transaction => {
            // `transaction(mode = :deferred) { |db| ... }`: committed when
            // the block finishes, rolled back (and re-raised) when it fails.
            try expectArity(args, 0, 1);
            const mode = if (args.len == 1) try valueToS(args[0], allocator) else "deferred";
            const begin = std.fmt.allocPrint(allocator, "BEGIN {s} TRANSACTION", .{mode}) catch return error.OutOfMemory;
            try sqliteExecBatch(object, begin, env, allocator);
            const b = block orelse return .{ .boolean = true };
            _ = invokeClosureValues(b, &.{.{ .object = object }}, allocator, writer) catch |err| {
                if (pointerIvar(sqlite.RawDb, object, "handle")) |handle| {
                    const db: sqlite.Database = .{ .api = sqlite.api() catch unreachable, .handle = handle };
                    if (db.inTransaction()) db.execBatch("ROLLBACK") catch {};
                }
                return err;
            };
            if ((try sqliteDatabase(object, env, allocator)).inTransaction()) try sqliteExecBatch(object, "COMMIT", env, allocator);
            return .{ .boolean = true };
        },
        .commit, .rollback => {
            try expectArity(args, 0, 0);
            try sqliteExecBatch(object, if (method == .commit) "COMMIT" else "ROLLBACK", env, allocator);
            return .{ .boolean = true };
        },
        .@"transaction_active?" => {
            try expectArity(args, 0, 0);
            return .{ .boolean = (try sqliteDatabase(object, env, allocator)).inTransaction() };
        },
        .results_as_hash => {
            try expectArity(args, 0, 0);
            return try specialGet(object, "results_as_hash");
        },
        .@"results_as_hash=" => {
            try expectArity(args, 1, 1);
            try specialIvar(object, allocator, "results_as_hash", .{ .boolean = args[0].isTruthy() });
            return args[0];
        },
        .close => {
            try expectArity(args, 0, 0);
            try closeSqliteDatabase(object, allocator);
            return .{ .nil = {} };
        },
        .@"closed?" => {
            try expectArity(args, 0, 0);
            return .{ .boolean = pointerIvar(sqlite.RawDb, object, "handle") == null };
        },
    }
}

fn evalSqliteStatementMethod(object: *value.Object, method: SqliteStatementMethod, args: []const Value, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (method == .@"closed?") {
        try expectArity(args, 0, 0);
        return .{ .boolean = pointerIvar(sqlite.RawStmt, object, "stmt") == null };
    }
    if (method == .close) {
        try expectArity(args, 0, 0);
        try closeSqliteStatement(object, allocator);
        return .{ .nil = {} };
    }
    const stmt = try sqliteStatement(object, env, allocator);
    switch (method) {
        .execute => {
            // `execute(*binds)`: with no binds, those from `bind_params` stay.
            stmt.reset();
            if (args.len > 0) {
                stmt.clearBindings();
                try sqliteBindParams(stmt, args, env, allocator);
            }
            const db_object = (try specialGet(object, "db")).object;
            const as_hash = (try specialGet(db_object, "results_as_hash")).isTruthy();
            defer stmt.reset();
            return try sqliteRows(stmt, as_hash, null, block, env, allocator, writer);
        },
        .bind_params => {
            stmt.reset();
            stmt.clearBindings();
            try sqliteBindParams(stmt, args, env, allocator);
            return .{ .object = object };
        },
        .columns => {
            try expectArity(args, 0, 0);
            const list = array.create(allocator) catch return error.OutOfMemory;
            for (0..stmt.columnCount()) |i| {
                const name = allocator.dupe(u8, stmt.columnName(i)) catch return error.OutOfMemory;
                list.append(allocator, .{ .string = name }) catch return error.OutOfMemory;
            }
            return .{ .array = list };
        },
        .column_count => {
            try expectArity(args, 0, 0);
            return .{ .integer = @intCast(stmt.columnCount()) };
        },
        .@"reset!" => {
            try expectArity(args, 0, 0);
            stmt.reset();
            return .{ .object = object };
        },
        .close, .@"closed?" => unreachable,
    }
}

/// `Redis.new(host:, port:, db:, username:, password:, url:)`; explicit
/// options override the parts of `url:`.
fn newRedis(opts: Value, env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Object {
    var config: redis.Config = .{};
    if (try jsonOptions(opts)) |table| {
        if (try jsonOption(table, allocator, "url")) |url| {
            config = redis.parseUrl(try stringArg(url)) catch return raiseNamed(env, allocator, "ArgumentError", "invalid Redis URL", url.string);
        }
        if (try jsonOption(table, allocator, "host")) |v| config.host = try stringArg(v);
        if (try jsonOption(table, allocator, "port")) |v| config.port = try portArg(v);
        if (try jsonOption(table, allocator, "db")) |v| config.db = try expectInteger(v);
        if (try jsonOption(table, allocator, "username")) |v| config.username = if (v == .nil) null else try stringArg(v);
        if (try jsonOption(table, allocator, "password")) |v| config.password = if (v == .nil) null else try stringArg(v);
    }
    const object = try specialObject(env.root(), allocator, "Redis");
    try specialIvar(object, allocator, "host", .{ .string = config.host });
    try specialIvar(object, allocator, "port", .{ .integer = config.port });
    try specialIvar(object, allocator, "db", .{ .integer = config.db });
    try specialIvar(object, allocator, "username", if (config.username) |u| .{ .string = u } else .{ .nil = {} });
    try specialIvar(object, allocator, "password", if (config.password) |p| .{ .string = p } else .{ .nil = {} });
    try specialIvar(object, allocator, "fd", .{ .nil = {} });
    try specialIvar(object, allocator, "rbuf", .{ .string = "" });
    return object;
}

fn redisDisconnect(object: *value.Object, env: *Environment, allocator: std.mem.Allocator) EvalError!void {
    if (socketHandle(object)) |handle| sockets.close(fileIo(env), handle);
    try specialIvar(object, allocator, "fd", .{ .nil = {} });
    try specialIvar(object, allocator, "rbuf", .{ .string = "" });
}

/// Raise `class_name` with `prefix (Errno::X)`, the way redis-rb reports a
/// socket failure.
fn redisSocketError(env: *Environment, allocator: std.mem.Allocator, class_name: []const u8, prefix: []const u8, err: anyerror) EvalError {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const message = std.fmt.allocPrint(allocator, "{s} ({s})", .{ prefix, sockets.errnoFor(err).class_name }) catch return error.OutOfMemory;
    return raiseNamed(env, allocator, class_name, message, null);
}

/// Open the connection unless it's already open, authenticating and
/// selecting the configured database.
fn redisConnect(object: *value.Object, env: *Environment, allocator: std.mem.Allocator) EvalError!void {
    if (socketHandle(object) != null) return;
    const host = (try specialGet(object, "host")).string;
    const port: u16 = @intCast((try specialGet(object, "port")).integer);
    const io = fileIo(env);
    const prefix = std.fmt.allocPrint(allocator, "Error connecting to Redis on {s}:{d}", .{ host, port }) catch return error.OutOfMemory;
    const address = sockets.resolve(io, host, port, null) catch |err| return redisSocketError(env, allocator, "Redis::CannotConnectError", prefix, err);
    const socket = sockets.connect(io, address) catch |err| return redisSocketError(env, allocator, "Redis::CannotConnectError", prefix, err);
    try specialIvar(object, allocator, "fd", .{ .integer = socket.handle });
    try specialIvar(object, allocator, "rbuf", .{ .string = "" });
    errdefer redisDisconnect(object, env, allocator) catch {};
    const password = try specialGet(object, "password");
    if (password != .nil) {
        const username = try specialGet(object, "username");
        if (username != .nil) {
            _ = try redisReplyValue(try redisRoundTrip(object, &.{ "AUTH", username.string, password.string }, env, allocator), env, allocator);
        } else {
            _ = try redisReplyValue(try redisRoundTrip(object, &.{ "AUTH", password.string }, env, allocator), env, allocator);
        }
    }
    const db = (try specialGet(object, "db")).integer;
    if (db != 0) {
        const index = std.fmt.allocPrint(allocator, "{d}", .{db}) catch return error.OutOfMemory;
        _ = try redisReplyValue(try redisRoundTrip(object, &.{ "SELECT", index }, env, allocator), env, allocator);
    }
}

/// Send one command on the open connection and read its reply.
fn redisRoundTrip(object: *value.Object, parts: []const []const u8, env: *Environment, allocator: std.mem.Allocator) EvalError!redis.Reply {
    const io = fileIo(env);
    const handle = socketHandle(object).?;
    const bytes = try redis.encodeCommand(allocator, parts);
    sockets.writeAll(io, handle, bytes) catch |err| {
        try redisDisconnect(object, env, allocator);
        return redisSocketError(env, allocator, "Redis::ConnectionError", "Connection lost", err);
    };
    while (true) {
        const rbuf = (try specialGet(object, "rbuf")).string;
        if (redis.parseReply(allocator, rbuf)) |parsed| {
            try specialIvar(object, allocator, "rbuf", .{ .string = rbuf[parsed.len..] });
            return parsed.reply;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Protocol => {
                try redisDisconnect(object, env, allocator);
                return raiseNamed(env, allocator, "Redis::ProtocolError", "Protocol error: invalid reply from server", null);
            },
            error.Incomplete => {},
        }
        var chunk: [socket_read_chunk]u8 = undefined;
        const n = sockets.read(io, handle, &chunk) catch |err| {
            try redisDisconnect(object, env, allocator);
            return redisSocketError(env, allocator, "Redis::ConnectionError", "Connection lost", err);
        };
        if (n == 0) {
            try redisDisconnect(object, env, allocator);
            return raiseNamed(env, allocator, "Redis::ConnectionError", "Connection lost (EOF)", null);
        }
        const joined = std.mem.concat(allocator, u8, &.{ rbuf, chunk[0..n] }) catch return error.OutOfMemory;
        try specialIvar(object, allocator, "rbuf", .{ .string = joined });
    }
}

/// Run one command, connecting first if needed.
fn redisCommand(object: *value.Object, parts: []const []const u8, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    try redisConnect(object, env, allocator);
    return redisReplyValue(try redisRoundTrip(object, parts, env, allocator), env, allocator);
}

/// A reply as a Ruby value; a top-level error reply raises
/// `Redis::CommandError` (one nested in an array stays a String).
fn redisReplyValue(reply: redis.Reply, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    if (reply == .err) return raiseNamed(env, allocator, "Redis::CommandError", reply.err, null);
    return redisValue(reply, allocator);
}

fn redisValue(reply: redis.Reply, allocator: std.mem.Allocator) EvalError!Value {
    return switch (reply) {
        .status, .err => |s| .{ .string = s },
        .integer => |i| .{ .integer = i },
        .bulk => |b| if (b) |s| .{ .string = s } else .{ .nil = {} },
        .array => |maybe| blk: {
            const items = maybe orelse break :blk .{ .nil = {} };
            const list = array.create(allocator) catch return error.OutOfMemory;
            for (items) |item| list.append(allocator, try redisValue(item, allocator)) catch return error.OutOfMemory;
            break :blk .{ .array = list };
        },
    };
}

/// Append `val` to a command's arguments in `to_s` form, flattening Arrays.
fn appendRedisArg(parts: *std.ArrayList([]const u8), val: Value, allocator: std.mem.Allocator) EvalError!void {
    switch (val) {
        .array => |list| for (list.items) |item| try appendRedisArg(parts, item, allocator),
        else => parts.append(allocator, try valueToS(val, allocator)) catch return error.OutOfMemory,
    }
}

const RedisMethod = enum {
    get,
    set,
    mget,
    del,
    exists,
    @"exists?",
    incr,
    decr,
    incrby,
    decrby,
    expire,
    ttl,
    keys,
    lpush,
    rpush,
    lpop,
    rpop,
    llen,
    lrange,
    ping,
    echo,
    select,
    dbsize,
    flushdb,
    call,
    close,
    quit,
    @"disconnect!",
    @"connected?",
};

fn evalRedisMethod(object: *value.Object, method: RedisMethod, args: []const Value, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    // The command name and how many arguments it takes; `null` for "any".
    const Shape = struct { name: []const u8, min: usize, max: ?usize };
    const shape: Shape = switch (method) {
        .get => .{ .name = "GET", .min = 1, .max = 1 },
        .mget => .{ .name = "MGET", .min = 1, .max = null },
        .del => .{ .name = "DEL", .min = 1, .max = null },
        .exists, .@"exists?" => .{ .name = "EXISTS", .min = 1, .max = null },
        .incr => .{ .name = "INCR", .min = 1, .max = 1 },
        .decr => .{ .name = "DECR", .min = 1, .max = 1 },
        .incrby => .{ .name = "INCRBY", .min = 2, .max = 2 },
        .decrby => .{ .name = "DECRBY", .min = 2, .max = 2 },
        .expire => .{ .name = "EXPIRE", .min = 2, .max = 2 },
        .ttl => .{ .name = "TTL", .min = 1, .max = 1 },
        .keys => .{ .name = "KEYS", .min = 0, .max = 1 },
        .lpush => .{ .name = "LPUSH", .min = 2, .max = 2 },
        .rpush => .{ .name = "RPUSH", .min = 2, .max = 2 },
        .lpop => .{ .name = "LPOP", .min = 1, .max = 1 },
        .rpop => .{ .name = "RPOP", .min = 1, .max = 1 },
        .llen => .{ .name = "LLEN", .min = 1, .max = 1 },
        .lrange => .{ .name = "LRANGE", .min = 3, .max = 3 },
        .ping => .{ .name = "PING", .min = 0, .max = 1 },
        .echo => .{ .name = "ECHO", .min = 1, .max = 1 },
        .select => .{ .name = "SELECT", .min = 1, .max = 1 },
        .dbsize => .{ .name = "DBSIZE", .min = 0, .max = 0 },
        .flushdb => .{ .name = "FLUSHDB", .min = 0, .max = 0 },
        .set => return try redisSet(object, args, env, allocator),
        .call => {
            // `call(:cmd, *args)` or `call([:cmd, *args])`: the raw reply.
            try expectArity(args, 1, null);
            var parts: std.ArrayList([]const u8) = .empty;
            for (args) |arg| try appendRedisArg(&parts, arg, allocator);
            return try redisCommand(object, parts.items, env, allocator);
        },
        .close, .quit, .@"disconnect!" => {
            try expectArity(args, 0, 0);
            try redisDisconnect(object, env, allocator);
            return .{ .nil = {} };
        },
        .@"connected?" => {
            try expectArity(args, 0, 0);
            return .{ .boolean = socketHandle(object) != null };
        },
    };
    try expectArity(args, shape.min, shape.max);
    var parts: std.ArrayList([]const u8) = .empty;
    parts.append(allocator, shape.name) catch return error.OutOfMemory;
    for (args) |arg| try appendRedisArg(&parts, arg, allocator);
    if (method == .keys and args.len == 0) parts.append(allocator, "*") catch return error.OutOfMemory;
    const result = try redisCommand(object, parts.items, env, allocator);
    switch (method) {
        .@"exists?" => return .{ .boolean = result.integer > 0 },
        .expire => return .{ .boolean = result.integer == 1 },
        .select => try specialIvar(object, allocator, "db", .{ .integer = try expectInteger(args[0]) }),
        else => {},
    }
    return result;
}

/// `set(key, value, ex:, px:, nx:, xx:)`: `"OK"`, or with `nx:`/`xx:`
/// whether the key was set.
fn redisSet(object: *value.Object, args: []const Value, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    try expectArity(args, 2, 3);
    var parts: std.ArrayList([]const u8) = .empty;
    parts.append(allocator, "SET") catch return error.OutOfMemory;
    parts.append(allocator, try valueToS(args[0], allocator)) catch return error.OutOfMemory;
    parts.append(allocator, try valueToS(args[1], allocator)) catch return error.OutOfMemory;
    var conditional = false;
    if (args.len == 3) if (try jsonOptions(args[2])) |table| {
        for ([_][]const u8{ "ex", "px" }) |option| if (try jsonOption(table, allocator, option)) |v| {
            parts.append(allocator, if (option[0] == 'e') "EX" else "PX") catch return error.OutOfMemory;
            parts.append(allocator, try valueToS(v, allocator)) catch return error.OutOfMemory;
        };
        for ([_][]const u8{ "nx", "xx" }) |option| if (try jsonOption(table, allocator, option)) |v| if (v.isTruthy()) {
            parts.append(allocator, if (option[0] == 'n') "NX" else "XX") catch return error.OutOfMemory;
            conditional = true;
        };
    };
    const result = try redisCommand(object, parts.items, env, allocator);
    if (conditional) return .{ .boolean = result != .nil };
    return result;
}

//------------------------------------------------------------------------------
// JSON
//
// The `JSON` module's `parse`, `generate`, and `pretty_generate`, its
// `JSON::ParserError`/`NestingError`/`GeneratorError` classes, and
// `#to_json` on every value; the lexer, parser, and generator live in
// `json.zig`. `JSON.parse` keys objects by Symbol unless given
// `symbolize_names: false`, so `JSON.parse(JSON.generate(h)) == h` holds
// for a symbol-keyed Hash. An object serializes through its own `to_json`
// when it defines one, else as its `to_s` string.
//------------------------------------------------------------------------------

const JsonClassMethod = enum { parse, generate, pretty_generate, JSONError, ParserError, NestingError, GeneratorError };

/// Dispatch a method on the `JSON` module; `null` for any other class or
/// method.
fn evalJsonClassCall(class_obj: *value.Class, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (!isBuiltinClass(env, class_obj, "JSON")) return null;
    const method = std.meta.stringToEnum(JsonClassMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .JSONError, .ParserError, .NestingError, .GeneratorError => {
            try expectArity(args, 0, 0);
            return .{ .class = try getBuiltinClass(env.root(), allocator, switch (method) {
                .JSONError => "JSON::JSONError",
                .ParserError => "JSON::ParserError",
                .NestingError => "JSON::NestingError",
                else => "JSON::GeneratorError",
            }) };
        },
        .parse => {
            // `JSON.parse(source, symbolize_names: true, max_nesting: 100,
            // allow_nan: false)`
            try expectArity(args, 1, 2);
            var options: json.ParseOptions = .{};
            if (args.len == 2) if (try jsonOptions(args[1])) |table| {
                if (try jsonOption(table, allocator, "symbolize_names")) |v| options.symbolize_names = v.isTruthy();
                if (try jsonOption(table, allocator, "max_nesting")) |v| options.max_nesting = try jsonMaxNesting(v);
                if (try jsonOption(table, allocator, "allow_nan")) |v| options.allow_nan = v.isTruthy();
            };
            var failure: json.Failure = .{};
            return json.parse(allocator, try stringArg(args[0]), options, &failure) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.SyntaxError => raiseNamed(env, allocator, "JSON::ParserError", failure.message, null),
                error.NestingError => raiseNamed(env, allocator, "JSON::NestingError", failure.message, null),
            };
        },
        .generate, .pretty_generate => {
            // `JSON.generate(obj, opts = nil)`, where `opts` overrides the
            // layout (`indent:`, `space:`, `object_nl:`, `array_nl:`) and
            // limits (`max_nesting:`, `allow_nan:`).
            try expectArity(args, 1, 2);
            const format = try jsonFormat(if (method == .pretty_generate) json.Format.pretty else .{}, if (args.len == 2) args[1] else .{ .nil = {} }, allocator);
            return .{ .string = try generateJson(args[0], format, env, allocator, writer) };
        },
    }
}

fn evalFormatClassCall(class_obj: *value.Class, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const yaml = isBuiltinClass(env, class_obj, "YAML");
    const csv = isBuiltinClass(env, class_obj, "CSV");
    const ini = isBuiltinClass(env, class_obj, "INI");
    if (!yaml and !csv and !ini) return null;
    if (!std.mem.eql(u8, n.method, "parse") and !std.mem.eql(u8, n.method, "generate")) return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    try expectArity(args, 1, 1);
    if (std.mem.eql(u8, n.method, "parse")) {
        const source = try stringArg(args[0]);
        const result = if (yaml) formats.parseYaml(allocator, source) else if (csv) formats.parseCsv(allocator, source) else formats.parseIni(allocator, source);
        return result catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => raiseNamed(env, allocator, "ArgumentError", "invalid data format", null),
        };
    }
    if (ini) return null;
    const result = if (yaml) formats.generateYaml(allocator, args[0]) else formats.generateCsv(allocator, args[0]);
    return .{ .string = result catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return raiseNamed(env, allocator, "ArgumentError", "unsupported data format value", null),
    } };
}

/// `#to_json(opts = nil)` on any value: `JSON.generate(self, opts)`.
fn evalToJson(receiver: Value, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    try expectArity(args, 0, 1);
    const format = try jsonFormat(.{}, if (args.len == 1) args[0] else .{ .nil = {} }, allocator);
    return .{ .string = try generateJson(receiver, format, env, allocator, writer) };
}

/// An options argument: a Hash, or `nil` for none.
fn jsonOptions(opts: Value) EvalError!?*value.Hash {
    return switch (opts) {
        .hash => |table| table,
        .nil => null,
        else => error.TypeMismatch,
    };
}

fn jsonOption(table: *value.Hash, allocator: std.mem.Allocator, name: []const u8) EvalError!?Value {
    return hash.get(table, allocator, .{ .symbol = name }) catch |err| mapHashError(err);
}

/// `max_nesting:` is a depth limit, or `false`/`nil`/`0` for none.
fn jsonMaxNesting(v: Value) EvalError!usize {
    if (!v.isTruthy()) return 0;
    return std.math.cast(usize, try expectInteger(v)) orelse error.ArgumentError;
}

/// `base` with the generator options in `opts` (a Hash or `nil`) applied.
fn jsonFormat(base: json.Format, opts: Value, allocator: std.mem.Allocator) EvalError!json.Format {
    var format = base;
    const table = try jsonOptions(opts) orelse return format;
    inline for (.{ "indent", "space", "object_nl", "array_nl" }) |name| {
        if (try jsonOption(table, allocator, name)) |v| @field(format, name) = try stringArg(v);
    }
    if (try jsonOption(table, allocator, "max_nesting")) |v| format.max_nesting = try jsonMaxNesting(v);
    if (try jsonOption(table, allocator, "allow_nan")) |v| format.allow_nan = v.isTruthy();
    return format;
}

/// `val` as JSON text, raising `JSON::GeneratorError` for NaN, infinities,
/// or malformed UTF-8 and `JSON::NestingError` past `max_nesting`.
fn generateJson(val: Value, format: json.Format, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var generator: json.Generator(JsonHooks) = .{
        .hooks = .{ .env = env, .allocator = allocator, .writer = writer },
        .writer = &out.writer,
        .allocator = allocator,
        .format = format,
    };
    generator.write(val) catch |err| return switch (err) {
        error.GeneratorError => raiseNamed(env, allocator, "JSON::GeneratorError", generator.failure, null),
        error.NestingError => raiseNamed(env, allocator, "JSON::NestingError", generator.failure, null),
        // Writing to an allocating writer fails only for lack of memory.
        error.WriteFailed => error.OutOfMemory,
        else => |e| e,
    };
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// How `generateJson` serializes values that aren't plain JSON data.
const JsonHooks = struct {
    env: *Environment,
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,

    pub const Error = EvalError;

    /// An object's own `to_json` (whose String result is used as is), else
    /// its `to_s` — user-defined or builtin — as a JSON string.
    pub fn convert(self: JsonHooks, val: Value) EvalError!json.Conversion {
        if (val == .object) {
            if (findMethod(val.object.class, "to_json")) |func| {
                // Ruby passes a generator state, which a `to_json(*)` may
                // require; there's none to give here.
                const state = [_]Value{.{ .nil = {} }};
                const wants_state = func.params.len > 0 and func.params[0].default_value == null;
                const text = try self.invoke(func, val, if (wants_state) &state else &.{});
                return .{ .raw = try stringArg(text) };
            }
            if (findMethod(val.object.class, "to_s")) |func| {
                return .{ .value = .{ .string = try stringArg(try self.invoke(func, val, &.{})) } };
            }
        }
        return .{ .value = .{ .string = try valueToS(val, self.allocator) } };
    }

    fn invoke(self: JsonHooks, func: *value.UserFunction, receiver: Value, args: []const Value) EvalError!Value {
        return invokeFunctionValues(func, args, null, receiver, self.env, self.allocator, self.writer);
    }
};

//------------------------------------------------------------------------------
// ENV and ARGV
//
// `ENV` is a single special object (of class `Object`) holding the
// environment in an `env_table` Hash of Strings, built from the embedder's
// `Environment.environ` on first use; `Process.spawn` hands it to the
// child. Beyond the methods below it answers the non-mutating Hash methods
// by forwarding to that table. `ARGV` is an Array of the script's
// arguments, built from `Environment.argv` on first use.
//------------------------------------------------------------------------------

/// `ENV` and `ARGV`, or `null` for any other constant name.
fn specialConstant(env: *Environment, allocator: std.mem.Allocator, name: []const u8) EvalError!?Value {
    if (std.mem.eql(u8, name, "ENV")) return .{ .object = try envObject(env, allocator) };
    if (std.mem.eql(u8, name, "DATA")) return if (try dataObject(env, allocator)) |object| .{ .object = object } else null;
    if (std.mem.eql(u8, name, "ARGV")) {
        const root = env.root();
        if (root.argv_array == null) {
            const list = array.create(allocator) catch return error.OutOfMemory;
            for (root.argv) |arg| list.append(allocator, .{ .string = arg }) catch return error.OutOfMemory;
            root.argv_array = list;
        }
        return .{ .array = root.argv_array.? };
    }
    return null;
}

fn envObject(env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Object {
    const root = env.root();
    if (root.env_object) |object| return object;
    const table = hash.create(allocator) catch return error.OutOfMemory;
    if (root.environ) |map| {
        var it = map.iterator();
        while (it.next()) |entry| {
            _ = hash.set(table, allocator, .{ .string = entry.key_ptr.* }, .{ .string = entry.value_ptr.* }) catch |err| return mapHashError(err);
        }
    }
    const object = try specialObject(root, allocator, "Object");
    try specialIvar(object, allocator, "env_table", .{ .hash = table });
    root.env_object = object;
    return object;
}

fn envTable(env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Hash {
    return envTableOf(try envObject(env, allocator)).?;
}

/// The variables `object` holds when it's `ENV`.
fn envTableOf(object: *value.Object) ?*value.Hash {
    const table = object.ivars.get("env_table") orelse return null;
    return if (table == .hash) table.hash else null;
}

/// `ENV[name] = val`: a String sets the variable and `nil` unsets it.
fn envStore(env: *Environment, allocator: std.mem.Allocator, table: *value.Hash, name_arg: Value, val: Value) EvalError!Value {
    const name = try stringArg(name_arg);
    switch (val) {
        .nil => _ = hash.delete(table, allocator, .{ .string = name }) catch |err| return mapHashError(err),
        .string => {
            if (name.len == 0 or std.mem.indexOfScalar(u8, name, '=') != null) {
                return raiseNamed(env, allocator, "Errno::EINVAL", "Invalid argument", std.fmt.allocPrint(allocator, "setenv({s})", .{name}) catch return error.OutOfMemory);
            }
            _ = hash.set(table, allocator, .{ .string = name }, val) catch |err| return mapHashError(err);
        },
        else => return error.TypeMismatch,
    }
    return val;
}

const EnvMethod = enum { @"[]", @"[]=", store, fetch, @"key?", @"has_key?", @"include?", @"member?", delete, update, @"merge!", to_h, to_hash, to_s, inspect };

/// Dispatch a method on `ENV`; `null` for any other object, or a method
/// neither `ENV` nor Hash defines.
fn evalEnvCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (env.root().env_object != object) return null;
    const table = envTableOf(object).?;
    const method = std.meta.stringToEnum(EnvMethod, n.method) orelse {
        return evalHashCall(table, n, block, env, allocator, writer) catch |err| {
            if (err == error.UnknownMethod) return null;
            return err;
        };
    };
    if (method == .to_h and block != null) return try evalHashCall(table, n, block, env, allocator, writer);
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .@"[]" => {
            try expectArity(args, 1, 1);
            return (hash.get(table, allocator, .{ .string = try stringArg(args[0]) }) catch |err| return mapHashError(err)) orelse .{ .nil = {} };
        },
        .@"[]=", .store => {
            try expectArity(args, 2, 2);
            return try envStore(env, allocator, table, args[0], args[1]);
        },
        .fetch => {
            // `ENV.fetch(name, default)` or `ENV.fetch(name) { |name| ... }`.
            try expectArity(args, 1, 2);
            const name = try stringArg(args[0]);
            if (hash.get(table, allocator, .{ .string = name }) catch |err| return mapHashError(err)) |found| return found;
            if (block) |b| return try invokeClosureValues(b, &.{args[0]}, allocator, writer);
            if (args.len == 2) return args[1];
            return raiseNamed(env, allocator, "KeyError", std.fmt.allocPrint(allocator, "key not found: \"{s}\"", .{name}) catch return error.OutOfMemory, null);
        },
        .@"key?", .@"has_key?", .@"include?", .@"member?" => {
            try expectArity(args, 1, 1);
            return .{ .boolean = hash.hasKey(table, allocator, .{ .string = try stringArg(args[0]) }) catch |err| return mapHashError(err) };
        },
        .delete => {
            try expectArity(args, 1, 1);
            return (hash.delete(table, allocator, .{ .string = try stringArg(args[0]) }) catch |err| return mapHashError(err)) orelse .{ .nil = {} };
        },
        .update, .@"merge!" => {
            for (args) |arg| {
                if (arg != .hash) return error.TypeMismatch;
                var it = arg.hash.entries.iterator();
                while (it.next()) |entry| _ = try envStore(env, allocator, table, hash.decodeKey(entry.key_ptr.*), entry.value_ptr.*);
            }
            return .{ .object = object };
        },
        .to_h, .to_hash => {
            try expectArity(args, 0, 0);
            return .{ .hash = hash.copy(allocator, table) catch |err| return mapHashError(err) };
        },
        .to_s => {
            try expectArity(args, 0, 0);
            return .{ .string = "ENV" };
        },
        .inspect => {
            try expectArity(args, 0, 0);
            var out: std.Io.Writer.Allocating = .init(allocator);
            writeHashValue(&out.writer, table, allocator) catch return error.OutOfMemory;
            return .{ .string = out.toOwnedSlice() catch return error.OutOfMemory };
        },
    }
}

/// The standard libraries whose classes are builtin here, which `require`
/// accepts without reading a file when no file on `$LOAD_PATH` shadows
/// them.
const builtin_features = [_][]const u8{ "folaspec", "fileutils", "net/http", "net/https", "pathname", "socket", "tempfile", "time", "date", "tmpdir", "uri", "json", "dbm", "sdbm", "pstore", "marshal", "sqlite3", "redis", "ffi", "wasi", "js", "profile", "fola/web", "fola/db" };

/// The extensions `require` tries, in order, on a feature named without one.
const source_extensions = [_][]const u8{ ".fola", ".rb", extension.suffix };

/// `Kernel#require(feature)`: load `feature` once. It's looked up in each
/// `$LOAD_PATH` directory (or, for an absolute, `./`, `../`, or `~` path,
/// directly) as given with an extension, else with `.fola`, `.rb`, then the native suffix
/// appended; failing that, a builtin library is just recorded. Returns
/// `true` when it loads, `false` when `$LOADED_FEATURES` already holds it,
/// and raises `LoadError` when nothing matches.
fn evalRequire(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    try expectArity(args, 1, 1);
    const feature = try filePathArg(args[0], env);
    const features = try loadedFeatures(env, allocator);

    const path = try findFeature(env, allocator, feature) orelse {
        const bare = if (std.mem.eql(u8, file.extname(feature), ".rb")) feature[0 .. feature.len - 3] else feature;
        for (builtin_features) |builtin_feature| {
            if (!std.mem.eql(u8, bare, builtin_feature)) continue;
            if (std.mem.eql(u8, bare, "folaspec")) _ = try @import("spec.zig").state(env, allocator);
            const recorded = std.fmt.allocPrint(allocator, "{s}.rb", .{bare}) catch return error.OutOfMemory;
            if (featureLoaded(features, recorded)) return .{ .boolean = false };
            features.append(allocator, .{ .string = recorded }) catch return error.OutOfMemory;
            return .{ .boolean = true };
        }
        return loadError(env, allocator, feature);
    };
    const real = file.realPath(fileIo(env), allocator, path) catch |err| return fileError(env, allocator, err, path);
    if (featureLoaded(features, real)) return .{ .boolean = false };
    // Recorded before the file runs, so a circular `require` of it is a
    // no-op; dropped again if loading fails, so it can be retried.
    features.append(allocator, .{ .string = real }) catch return error.OutOfMemory;
    loadFeatureFile(env, allocator, writer, path, real) catch |err| {
        for (features.items, 0..) |item, i| {
            if (item == .string and item.string.ptr == real.ptr) {
                _ = features.orderedRemove(i);
                break;
            }
        }
        return err;
    };
    return .{ .boolean = true };
}

fn loadFeatureFile(env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer, path: []const u8, real: []const u8) EvalError!void {
    if (!std.mem.eql(u8, file.extname(path), extension.suffix)) return loadSourceFile(env, allocator, writer, path);
    var library = extension.Library.open(real) catch |err| {
        const message = std.fmt.allocPrint(allocator, "native extension {s}: {s}", .{ path, @errorName(err) }) catch return error.OutOfMemory;
        return raiseNamed(env, allocator, "LoadError", message, null);
    };
    var registered = false;
    defer if (!registered) library.close();
    const root = env.root();
    const name = std.mem.span(library.descriptor.name.?);
    if (root.getConstant(name) != null or root.builtin_classes.contains(name) or isBuiltinClassName(name)) return raiseNamed(env, allocator, "LoadError", "native extension module already exists", null);
    const count = library.descriptor.class_count + 1;
    for (0..library.descriptor.class_count) |i| {
        const class_name = std.mem.span(library.descriptor.classes.?[i].name.?);
        if (root.getConstant(class_name) != null or root.builtin_classes.contains(class_name) or isBuiltinClassName(class_name)) return raiseNamed(env, allocator, "LoadError", "native extension class already exists", null);
    }
    // Allocate and reserve everything before publishing any constant.
    const classes = root.allocator.alloc(*value.Class, count) catch return error.OutOfMemory;
    defer root.allocator.free(classes);
    var created: usize = 0;
    errdefer for (classes[0..created]) |class| root.allocator.destroy(class);
    for (classes, 0..) |*class, i| {
        class.* = root.allocator.create(value.Class) catch return error.OutOfMemory;
        created += 1;
        class.*.* = .{ .name = if (i == 0) name else std.mem.span(library.descriptor.classes.?[i - 1].name.?), .is_module = i == 0, .superclass = if (i == 0) null else try getBuiltinClass(root, allocator, "Object") };
    }
    root.native_extensions.ensureUnusedCapacity(root.allocator, 1) catch return error.OutOfMemory;
    root.classes.ensureUnusedCapacity(root.allocator, count) catch return error.OutOfMemory;
    root.constants.ensureUnusedCapacity(root.allocator, @intCast(count)) catch return error.OutOfMemory;
    for (classes) |class| {
        root.classes.appendAssumeCapacity(class);
        root.constants.putAssumeCapacity(class.name, .{ .class = class });
    }
    root.native_extensions.appendAssumeCapacity(library);
    registered = true;
}

fn evalExtensionCall(receiver: Value, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const class = switch (receiver) {
        .class => |c| c,
        .object => |o| o.class,
        else => return null,
    };
    var ancestor: ?*value.Class = class;
    while (ancestor) |current| : (ancestor = if (receiver == .object) current.superclass else null) {
        for (env.root().native_extensions.items) |library| {
            const descriptor = library.descriptor;
            var methods: ?[*]const extension.abi.Method = null;
            var count: usize = 0;
            if (std.mem.eql(u8, current.name, std.mem.span(descriptor.name.?))) {
                methods = descriptor.methods;
                count = descriptor.method_count;
            } else for (0..descriptor.class_count) |i| {
                const cls = descriptor.classes.?[i];
                if (std.mem.eql(u8, current.name, std.mem.span(cls.name.?))) {
                    methods = cls.methods;
                    count = cls.method_count;
                    break;
                }
            }
            for (0..count) |i| {
                const method = methods.?[i];
                if ((method.instance == 1) != (receiver == .object) or !std.mem.eql(u8, n.method, std.mem.span(method.name.?))) continue;
                const args = try evalArguments(n.args, env, allocator, writer);
                defer allocator.free(args);
                if (args.len != method.arity) return raiseNamed(env, allocator, "ArgumentError", "wrong number of native extension arguments", null);
                const marshalling = @import("extension_value.zig");
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                var call = marshalling.Call{ .scratch = arena.allocator(), .runtime = allocator };
                const context = call.context();
                const native_self = call.encode(receiver, 0) catch |err| return extensionValueError(err, env, allocator);
                const native_args = arena.allocator().alloc(extension.abi.Value, args.len) catch return error.OutOfMemory;
                for (args, native_args) |arg, *out| out.* = call.encode(arg, 0) catch |err| return extensionValueError(err, env, allocator);
                var result: extension.abi.Value = .{};
                const status = method.call.?(&context, native_self, native_args.ptr, args.len, &result);
                if (call.failure) |err| return extensionValueError(err, env, allocator);
                if (call.exception) |exception| {
                    const exception_class = try getBuiltinClass(env.root(), allocator, "Exception");
                    const cls_value = env.getConstant(exception.name);
                    const cls = if (cls_value) |v| (if (v == .class) v.class else null) else null;
                    const exception_name = allocator.dupe(u8, exception.name) catch return error.OutOfMemory;
                    const resolved = cls orelse if (isBuiltinClassName(exception_name)) try getBuiltinClass(env.root(), allocator, exception_name) else return raiseNamed(env, allocator, "TypeError", "unknown native exception class", null);
                    if (!classInherits(resolved, exception_class)) return raiseNamed(env, allocator, "TypeError", "native exception must inherit Exception", null);
                    const message = allocator.dupe(u8, exception.message) catch return error.OutOfMemory;
                    env.root().pending_exception = try buildException(env, allocator, resolved, message);
                    env.root().current_exception = env.root().pending_exception;
                    return error.RaisedException;
                }
                if (status != 0) return raiseNamed(env, allocator, "RuntimeError", "native extension call failed", null);
                return call.decode(result, 0) catch |err| return extensionValueError(err, env, allocator);
            }
        }
    }
    return null;
}

fn extensionValueError(err: @import("extension_value.zig").Error, env: *Environment, allocator: std.mem.Allocator) EvalError {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return raiseNamed(env, allocator, "TypeError", "invalid or unsupported native extension value", null);
}

/// `Kernel#load(path, wrap = false)`: run the file at `path` every time it's
/// called, without recording it in `$LOADED_FEATURES`. No extension is
/// added; a relative path is looked up in `$LOAD_PATH`, then the current
/// directory. Wrapping in an anonymous module isn't supported.
fn evalLoad(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    try expectArity(args, 1, 2);
    const name = try filePathArg(args[0], env);
    if (args.len == 2 and args[1].isTruthy()) return raiseNamed(env, allocator, "NotImplementedError", "load with wrap is not supported", null);
    const path = if (try explicitPath(env, allocator, name)) |p|
        (if (isSourceFile(env, p)) p else null)
    else
        try searchLoadPath(env, allocator, name) orelse (if (isSourceFile(env, name)) name else null);
    try loadSourceFile(env, allocator, writer, path orelse return loadError(env, allocator, name));
    return .{ .boolean = true };
}

/// Whether the program defines a method `name` that an implicit-receiver
/// call would reach: a top-level `def`, or a method of `self`'s class.
fn definesMethod(env: *Environment, name: []const u8) bool {
    if (env.getFunction(name) != null) return true;
    const self_val = env.findSelf() orelse return false;
    return switch (self_val) {
        .object => |o| findMethod(o.class, name) != null,
        .class => |c| findSingletonMethod(c, name) != null,
        else => false,
    };
}

fn loadError(env: *Environment, allocator: std.mem.Allocator, name: []const u8) EvalError {
    const message = std.fmt.allocPrint(allocator, "cannot load such file -- {s}", .{name}) catch return error.OutOfMemory;
    return raiseNamed(env, allocator, "LoadError", message, null);
}

/// Resolve `require`'s `feature` to the file it names, or `null`.
fn findFeature(env: *Environment, allocator: std.mem.Allocator, feature: []const u8) EvalError!?[]const u8 {
    const ext = file.extname(feature);
    const has_extension = for (source_extensions) |e| {
        if (std.mem.eql(u8, ext, e)) break true;
    } else false;
    const direct = try explicitPath(env, allocator, feature);
    for (source_extensions) |e| {
        const candidate = if (has_extension)
            feature
        else
            std.fmt.allocPrint(allocator, "{s}{s}", .{ feature, e }) catch return error.OutOfMemory;
        if (direct) |base| {
            const path = if (has_extension) base else std.fmt.allocPrint(allocator, "{s}{s}", .{ base, e }) catch return error.OutOfMemory;
            if (isSourceFile(env, path)) return path;
        } else if (try searchLoadPath(env, allocator, candidate)) |path| {
            return path;
        }
        if (has_extension) break;
    }
    return null;
}

/// `name` expanded, when it's a path `require`/`load` use as-is instead of
/// searching `$LOAD_PATH`: absolute, `./`/`../`-relative, or `~`-prefixed.
fn explicitPath(env: *Environment, allocator: std.mem.Allocator, name: []const u8) EvalError!?[]const u8 {
    if (file.isAbsolute(name) or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
        std.mem.startsWith(u8, name, "./") or std.mem.startsWith(u8, name, "../"))
    {
        return name;
    }
    if (name.len > 0 and name[0] == '~') {
        const cwd = file.currentPath(fileIo(env), allocator) catch |err| return fileError(env, allocator, err, ".");
        return file.expandPath(allocator, name, null, cwd, env.root().home_dir) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => raiseNamed(env, allocator, "ArgumentError", "couldn't find home directory", name),
        };
    }
    return null;
}

/// The first `$LOAD_PATH` directory holding a file `name`, joined to it.
fn searchLoadPath(env: *Environment, allocator: std.mem.Allocator, name: []const u8) EvalError!?[]const u8 {
    const dirs_list = try loadPath(env, allocator);
    for (dirs_list.items) |entry| {
        const dir = try filePathArg(entry, env);
        const path = file.join(allocator, &.{ dir, name }) catch return error.OutOfMemory;
        if (isSourceFile(env, path)) return path;
    }
    return null;
}

fn isSourceFile(env: *Environment, path: []const u8) bool {
    return file.kindOf(fileIo(env), path, true) == .file;
}

fn featureLoaded(features: *value.Array, feature: []const u8) bool {
    for (features.items) |item| {
        if (item == .string and std.mem.eql(u8, item.string, feature)) return true;
    }
    return false;
}

/// Read, parse, and run the file at `path` at the top level: its methods,
/// classes, and constants join the program's, while its local variables
/// stay in a scope of their own (as in Ruby). The parsed file lives as
/// long as the root scope, since what it defines points into its AST.
fn loadSourceFile(env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer, path: []const u8) EvalError!void {
    const root = env.root();
    const parser = root.source_parser orelse return loadError(env, allocator, path);
    const source = file.readFile(fileIo(env), allocator, path) catch |err| return fileError(env, allocator, err, path);
    defer allocator.free(source);
    const parsed = switch (try parser(root.allocator, path, source)) {
        .parsed => |p| p,
        .syntax_error => |message| return raiseNamed(env, allocator, "SyntaxError", message, null),
    };
    root.parsed_sources.append(root.allocator, parsed) catch {
        parsed.release(parsed.context);
        return error.OutOfMemory;
    };

    const saved_path = root.active_path;
    root.active_path = path;
    defer root.active_path = saved_path;

    const saved_vars = root.vars;
    root.vars = .empty;
    defer {
        root.vars.deinit(root.allocator);
        root.vars = saved_vars;
    }
    try @import("spec.zig").registerSource(parsed.root, path, env);
    _ = try eval(parsed.root, root, allocator, writer);
}

/// `$LOAD_PATH` (`$:`, `$-I`), created from `Environment.lib_paths`.
fn loadPath(env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Array {
    const root = env.root();
    if (root.load_path) |list| return list;
    const list = array.create(allocator) catch return error.OutOfMemory;
    for (root.lib_paths) |dir| list.append(allocator, .{ .string = dir }) catch return error.OutOfMemory;
    root.load_path = list;
    return list;
}

/// `$LOADED_FEATURES` (`$"`).
fn loadedFeatures(env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Array {
    const root = env.root();
    if (root.loaded_features) |list| return list;
    const list = array.create(allocator) catch return error.OutOfMemory;
    root.loaded_features = list;
    return list;
}

/// Read one of the global variables the runtime defines. Any other global
/// is unsupported until global assignment is.
fn evalGlobalRead(name: []const u8, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    if (env.insideActor()) return actorError(env, allocator, "global variables are not available inside an actor");
    if (std.mem.eql(u8, name, "$!")) return env.root().current_exception;
    if (std.mem.eql(u8, name, "$@")) {
        const current = env.root().current_exception;
        return if (current == .object)
            current.object.ivars.get("@backtrace") orelse Value{ .nil = {} }
        else
            .{ .nil = {} };
    }
    if (std.mem.eql(u8, name, "$LOAD_PATH") or std.mem.eql(u8, name, "$:") or std.mem.eql(u8, name, "$-I")) {
        return .{ .array = try loadPath(env, allocator) };
    }
    if (std.mem.eql(u8, name, "$LOADED_FEATURES") or std.mem.eql(u8, name, "$\"")) {
        return .{ .array = try loadedFeatures(env, allocator) };
    }
    if (std.mem.eql(u8, name, "$0") or std.mem.eql(u8, name, "$PROGRAM_NAME")) {
        return if (env.root().script_path) |p| .{ .string = p } else .{ .nil = {} };
    }
    return error.UnsupportedNode;
}

/// `DATA`: the main script opened for reading, positioned just past its
/// `__END__` line. `null` (so `DATA` is undefined) without one.
fn dataObject(env: *Environment, allocator: std.mem.Allocator) EvalError!?*value.Object {
    const root = env.root();
    if (root.data_object) |object| return object;
    const offset = root.data_offset orelse return null;
    const path = root.script_path orelse return null;
    const object = try openFileObject(env, allocator, path, "r");
    try specialIvar(object, allocator, "pos", .{ .integer = @intCast(offset) });
    root.data_object = object;
    return object;
}

/// Dispatch a method call on an explicit receiver value. Class receivers
/// (`Point.new`) instantiate; object receivers dispatch to an instance
/// method defined on the object's class (or its ancestors, in a later
/// milestone). Blocks attached to the call are passed through to the method
/// body, where they're available to `yield`.
pub fn evalReceiverCall(receiver: Value, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    var closure: value.Closure = undefined;
    var block: ?*value.Closure = null;
    if (n.block) |block_node| {
        closure = .{ .params = block_node.block.params, .body = block_node.block.body, .env = env };
        block = &closure;
    }

    if (try @import("spec.zig").receiverCall(receiver, n, env, allocator, writer)) |result| return result;

    if (try evalEnumerableCall(receiver, n, block, env, allocator, writer)) |result| return result;

    // Fast path for user-defined classes: none of the builtin handlers below
    // apply to them, so dispatch straight to the user's method (or `new`)
    // instead of testing every builtin type first.
    switch (receiver) {
        .object => |obj| if (obj.singleton_class == null and !hasNativePayload(obj) and isPlainUserClass(env, obj.class)) {
            if (findMethod(obj.class, n.method)) |func| {
                return invokeFunction(func, n.args, block, receiver, env, allocator, writer);
            }
        },
        .class => |class_obj| if (!class_obj.is_module and isPlainUserClass(env, class_obj)) {
            if (findSingletonMethod(class_obj, n.method)) |func| {
                return invokeFunction(func, n.args, block, receiver, env, allocator, writer);
            }
            if (std.mem.eql(u8, n.method, "new")) return evalNew(class_obj, n, env, block, allocator, writer);
        },
        else => {},
    }

    switch (receiver) {
        .class => |class_obj| {
            if (try evalExtensionCall(receiver, n, env, allocator, writer)) |result| return result;
            if (evalFfiClassCall(class_obj, n, env, allocator, writer) catch |err| return ffiCallError(err, env, allocator)) |result| return result;
            if (isBuiltinClass(env, class_obj, "Enumerator") and std.mem.eql(u8, n.method, "Lazy")) {
                return .{ .class = try getBuiltinClass(env.root(), allocator, "Enumerator::Lazy") };
            }
            if (isBuiltinClass(env, class_obj, "Float")) {
                if (std.mem.eql(u8, n.method, "INFINITY")) return .{ .float = std.math.inf(f64) };
                if (std.mem.eql(u8, n.method, "NAN")) return .{ .float = std.math.nan(f64) };
            }
            if (try evalFileLikeClassCall(class_obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalSocketClassCall(class_obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalUriClassCall(class_obj, n, env, allocator, writer)) |result| return result;
            if (try evalTimeClassCall(class_obj, n, env, allocator, writer)) |result| return result;
            if (try evalDateClassCall(class_obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalSignalClassCall(class_obj, n, env, allocator, writer)) |result| return result;
            if (try evalProcessClassCall(class_obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalWasiClassCall(class_obj, n, env, allocator, writer)) |result| return result;
            if (try evalJsClassCall(class_obj, n, env, allocator, writer)) |result| return result;
            if (try evalProfileClassCall(class_obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalWebClassCall(class_obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalJsonClassCall(class_obj, n, env, allocator, writer)) |result| return result;
            if (try evalPersistenceClassCall(class_obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalDatabaseClassCall(class_obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalFormatClassCall(class_obj, n, env, allocator, writer)) |result| return result;
            if (try evalNetClassCall(class_obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalSpecialNumericClass(class_obj, n, env, allocator, writer)) |result| return result;
            if (try evalCollectionClassCall(class_obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalThreadClassCall(class_obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalActorClassCall(class_obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalSyncClassCall(class_obj, n, block, env, allocator, writer)) |result| return result;
            if (try regexpClassCall(class_obj, n, env, allocator, writer)) |result| return result;
            if (findSingletonMethod(class_obj, n.method)) |func| {
                return invokeFunction(func, n.args, block, receiver, env, allocator, writer);
            }
            if (try evalDbClassCall(class_obj, n, block, env, allocator, writer)) |result| return result;
            if (std.mem.eql(u8, n.method, "attr_reader") or
                std.mem.eql(u8, n.method, "attr_writer") or
                std.mem.eql(u8, n.method, "attr_accessor"))
            {
                if (env.insideActor()) return actorError(env, allocator, "actors cannot change shared classes");
                return evalAttrAccessor(class_obj, n, allocator);
            }
            if (std.mem.eql(u8, n.method, "include")) {
                if (env.insideActor()) return actorError(env, allocator, "actors cannot change shared classes");
                return evalInclude(class_obj, n, env, allocator, writer);
            }
            if (std.mem.eql(u8, n.method, "new")) {
                if (class_obj.is_module) return error.UnknownMethod;
                return evalNew(class_obj, n, env, block, allocator, writer);
            }
            if (try evalClassIntrospection(class_obj, n, env, allocator, writer)) |result| return result;
            if (try evalObjectBuiltin(receiver, n, env, allocator, writer)) |result| return result;
            return error.UnknownMethod;
        },
        .object => |obj| {
            if (try evalJsObjectCall(obj, n, env, allocator, writer)) |result| return result;
            if (evalFfiObjectCall(obj, n, env, allocator, writer) catch |err| return ffiCallError(err, env, allocator)) |result| return result;
            if (try regexpObjectCall(obj, n, env, allocator, writer)) |result| return result;
            if (try matchDataCall(obj, n, env, allocator, writer)) |result| return result;
            if (try evalCollectionObjectCall(obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalThreadObjectCall(obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalActorObjectCall(obj, n, env, allocator, writer)) |result| return result;
            if (try evalSyncObjectCall(obj, n, env, allocator, writer)) |result| return result;
            if (try evalFileLikeObjectCall(obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalStoreObjectCall(obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalDatabaseObjectCall(obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalSocketObjectCall(obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalUriObjectCall(obj, n, env, allocator, writer)) |result| return result;
            if (try evalTimeObjectCall(obj, n, env, allocator, writer)) |result| return result;
            if (try evalDateObjectCall(obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalProcessStatusCall(obj, n, env, allocator, writer)) |result| return result;
            if (try evalEnvCall(obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalNetHttpObjectCall(obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalHttpMessageCall(obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalWebObjectCall(obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalSpecialNumericObject(obj, n, env, allocator, writer)) |result| return result;
            if (findMethod(obj.class, n.method)) |func| {
                return invokeFunction(func, n.args, block, .{ .object = obj }, env, allocator, writer);
            }
            if (try evalDbObjectCall(obj, n, block, env, allocator, writer)) |result| return result;
            if (try evalExtensionCall(receiver, n, env, allocator, writer)) |result| return result;
            if (try evalObjectBuiltin(receiver, n, env, allocator, writer)) |result| return result;
            return error.UnknownMethod;
        },
        .array => |list| return evalArrayCall(list, n, block, env, allocator, writer) catch |err| {
            if (err == error.UnknownMethod) {
                if (try evalObjectBuiltin(receiver, n, env, allocator, writer)) |result| return result;
            }
            return err;
        },
        .hash => |table| return evalHashCall(table, n, block, env, allocator, writer) catch |err| {
            if (err == error.UnknownMethod) {
                if (try evalObjectBuiltin(receiver, n, env, allocator, writer)) |result| return result;
            }
            return err;
        },
        .string => |s| return evalStringCall(s, n, block, env, allocator, writer) catch |err| {
            if (err == error.UnknownMethod) {
                if (try evalObjectBuiltin(receiver, n, env, allocator, writer)) |result| return result;
            }
            return err;
        },
        .symbol => |s| return evalSymbolCall(s, n) catch |err| {
            if (err == error.UnknownMethod) {
                if (try evalObjectBuiltin(receiver, n, env, allocator, writer)) |result| return result;
            }
            return err;
        },
        .integer, .big_integer => return evalIntegerCall(receiver, n, block, env, allocator, writer) catch |err| {
            if (err == error.UnknownMethod) {
                if (try evalObjectBuiltin(receiver, n, env, allocator, writer)) |result| return result;
            }
            return err;
        },
        .float => |v| return evalFloatCall(v, n, env, allocator, writer) catch |err| {
            if (err == error.UnknownMethod) {
                if (try evalObjectBuiltin(receiver, n, env, allocator, writer)) |result| return result;
            }
            return err;
        },
        .method => |m| return evalMethodObjectCall(m, n, block, env, allocator, writer) catch |err| {
            if (err == error.UnknownMethod) {
                if (try evalObjectBuiltin(receiver, n, env, allocator, writer)) |result| return result;
            }
            return err;
        },
        .binding => |b| return evalBindingCall(b, n, env, allocator, writer) catch |err| {
            if (err == error.UnknownMethod) {
                if (try evalObjectBuiltin(receiver, n, env, allocator, writer)) |result| return result;
            }
            return err;
        },
        .closure => |c| {
            // A block a builtin handed back (`Builder#run`'s endpoint,
            // `Signal.trap`'s previous handler): `call`, `()`, `yield`, `[]`.
            if (std.mem.eql(u8, n.method, "call") or std.mem.eql(u8, n.method, "()") or std.mem.eql(u8, n.method, "yield") or std.mem.eql(u8, n.method, "[]")) {
                return invokeClosure(c, n.args, env, allocator, writer);
            }
            if (try evalObjectBuiltin(receiver, n, env, allocator, writer)) |result| return result;
            return error.UnknownMethod;
        },
        else => {
            if (try evalObjectBuiltin(receiver, n, env, allocator, writer)) |result| return result;
            return error.UnknownMethod;
        },
    }
}

//------------------------------------------------------------------------------
// Actors, Thread, and Mutex
//
// Builtin pseudo-classes over `thread.zig`, which runs each `Thread` on its
// own OS thread under a global interpreter lock. `Thread` objects keep
// their `threads.Thread` in `Object.native_thread`, and `Mutex` objects
// their `threads.Mutex` in `Object.native_mutex`. The scheduler starts on
// first use, with the calling thread as the main thread.
//------------------------------------------------------------------------------

/// The interpreter's scheduler, started on first use.
fn schedulerOf(env: *Environment, allocator: std.mem.Allocator) EvalError!*threads.Scheduler {
    const root = env.root();
    if (root.threads) |s| return @ptrCast(@alignCast(s));
    const main_object = try specialObject(root, allocator, "Thread");
    const scheduler = threads.Scheduler.create(allocator, root, main_object) catch return error.OutOfMemory;
    main_object.native_thread = scheduler.main;
    root.threads = scheduler;
    // Other threads' stacks hold heap pointers the collector doesn't scan.
    @import("gc_heap.zig").blockCollection();
    root.stop_threads = stopThreads;
    return scheduler;
}

fn stopThreads(root: *Environment) void {
    const scheduler: *threads.Scheduler = @ptrCast(@alignCast(root.threads.?));
    root.threads = null;
    root.stop_threads = null;
    scheduler.destroy();
}

/// The thread running this code.
fn currentThread(env: *Environment, allocator: std.mem.Allocator) EvalError!*threads.Thread {
    if (threads.current()) |t| return t;
    return (try schedulerOf(env, allocator)).main;
}

fn threadOf(object: *value.Object) ?*threads.Thread {
    return @ptrCast(@alignCast(object.native_thread orelse return null));
}

fn mutexOf(object: *value.Object) ?*threads.Mutex {
    return @ptrCast(@alignCast(object.native_mutex orelse return null));
}

fn threadError(env: *Environment, allocator: std.mem.Allocator, message: []const u8) EvalError {
    return raiseNamed(env, allocator, "ThreadError", message, null);
}

/// An actor has two mailboxes: messages sent to it and values it yields to
/// callers. Both are touched under the scheduler lock, which also wakes
/// receivers when a message arrives or the actor finishes.
const Actor = struct {
    object: *value.Object,
    thread: *threads.Thread,
    scope: *Environment,
    inbox: std.ArrayList(Value) = .empty,
    outbox: std.ArrayList(Value) = .empty,
    result_taken: bool = false,

    fn deinit(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *Actor = @ptrCast(@alignCast(ptr));
        self.inbox.deinit(allocator);
        self.outbox.deinit(allocator);
        self.scope.deinit();
        allocator.destroy(self.scope);
        allocator.destroy(self);
    }
};

const ActorReady = struct {
    actor: *Actor,
    outgoing: bool,
    pub fn ready(self: ActorReady) bool {
        return if (self.outgoing)
            self.actor.outbox.items.len > 0 or self.actor.thread.finished
        else
            self.actor.inbox.items.len > 0 or self.actor.thread.finished;
    }
};

fn actorOf(object: *value.Object) ?*Actor {
    return @ptrCast(@alignCast(object.native_actor orelse return null));
}

fn actorError(env: *Environment, allocator: std.mem.Allocator, message: []const u8) EvalError {
    return raiseNamed(env, allocator, "Ractor::IsolationError", message, null);
}

/// Copy the supported message graph. Repeated references become independent
/// copies and cycles are rejected, so no mutable array, hash, or string can
/// be reached by both sides of a message transfer.
fn actorCopy(val: Value, env: *Environment, allocator: std.mem.Allocator, seen: *std.AutoHashMap(usize, void), depth: usize) EvalError!Value {
    if (depth > 64) return actorError(env, allocator, "message is too deeply nested");
    switch (val) {
        .nil, .boolean, .integer, .float => return val,
        .string => |s| return .{ .string = allocator.dupe(u8, s) catch return error.OutOfMemory },
        .symbol => return val,
        .big_integer => |big| {
            const copy = allocator.create(value.BigInteger) catch return error.OutOfMemory;
            copy.managed = std.math.big.int.Managed.init(allocator) catch return error.OutOfMemory;
            copy.managed.copy(big.managed.toConst()) catch return error.OutOfMemory;
            return .{ .big_integer = copy };
        },
        .array => |items| {
            const address = @intFromPtr(items);
            if (seen.contains(address)) return actorError(env, allocator, "cyclic messages cannot be sent");
            seen.put(address, {}) catch return error.OutOfMemory;
            defer _ = seen.remove(address);
            const copy = array.create(allocator) catch return error.OutOfMemory;
            for (items.items) |item| copy.append(allocator, try actorCopy(item, env, allocator, seen, depth + 1)) catch return error.OutOfMemory;
            return .{ .array = copy };
        },
        .hash => |table| {
            const address = @intFromPtr(table);
            if (seen.contains(address)) return actorError(env, allocator, "cyclic messages cannot be sent");
            seen.put(address, {}) catch return error.OutOfMemory;
            defer _ = seen.remove(address);
            const copy = hash.create(allocator) catch return error.OutOfMemory;
            var iter = table.entries.iterator();
            while (iter.next()) |entry| {
                const key = allocator.dupe(u8, entry.key_ptr.*) catch return error.OutOfMemory;
                copy.entries.put(allocator, key, try actorCopy(entry.value_ptr.*, env, allocator, seen, depth + 1)) catch return error.OutOfMemory;
            }
            return .{ .hash = copy };
        },
        .object => |object| if (actorOf(object) != null) return val,
        else => {},
    }
    return actorError(env, allocator, "message contains an unshareable object");
}

fn copyActorMessage(val: Value, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    var seen = std.AutoHashMap(usize, void).init(allocator);
    defer seen.deinit();
    return actorCopy(val, env, allocator, &seen, 0);
}

fn evalActorClassCall(class_obj: *value.Class, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (!isBuiltinClass(env, class_obj, "Ractor") and !isBuiltinClass(env, class_obj, "Actor")) return null;
    const scheduler = try schedulerOf(env, allocator);
    if (std.mem.eql(u8, n.method, "new")) {
        const b = block orelse return threadError(env, allocator, "must be called with a block");
        const raw_args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(raw_args);
        const args = allocator.alloc(Value, raw_args.len) catch return error.OutOfMemory;
        errdefer allocator.free(args);
        for (raw_args, 0..) |arg, i| args[i] = try copyActorMessage(arg, env, allocator);
        const object = try specialObject(env.root(), allocator, class_obj.name);
        const scope = Environment.create(allocator, env.root()) catch return error.OutOfMemory;
        errdefer if (object.native_actor == null) {
            scope.deinit();
            allocator.destroy(scope);
        };
        scope.actor_boundary = true;
        const actor = allocator.create(Actor) catch return error.OutOfMemory;
        errdefer if (object.native_actor == null) allocator.destroy(actor);
        const t = allocator.create(threads.Thread) catch return error.OutOfMemory;
        errdefer allocator.destroy(t);
        actor.* = .{ .object = object, .thread = t, .scope = scope };
        var isolated = b.*;
        isolated.env = scope;
        t.* = .{ .scheduler = scheduler, .object = object, .block = isolated, .args = args, .writer = writer, .actor = actor };
        object.native_actor = actor;
        object.native_actor_deinit = Actor.deinit;
        scheduler.spawn(t, runThread) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SpawnFailed => return threadError(env, allocator, if (threads.supported) "can't create Ractor: Resource temporarily unavailable" else "can't create Ractor: threads are not supported on this platform"),
        };
        return .{ .object = object };
    }
    if (std.mem.eql(u8, n.method, "current")) {
        if (n.args.len != 0) return error.ArgumentError;
        const t = try currentThread(env, allocator);
        const actor: *Actor = @ptrCast(@alignCast(t.actor orelse return actorError(env, allocator, "current thread is not an actor")));
        return .{ .object = actor.object };
    }
    if (std.mem.eql(u8, n.method, "receive") or std.mem.eql(u8, n.method, "yield")) {
        const t = try currentThread(env, allocator);
        const actor: *Actor = @ptrCast(@alignCast(t.actor orelse return actorError(env, allocator, "current thread is not an actor")));
        if (std.mem.eql(u8, n.method, "yield")) {
            const args = try evalArguments(n.args, env, allocator, writer);
            defer allocator.free(args);
            try expectArity(args, 1, 1);
            const message = try copyActorMessage(args[0], env, allocator);
            _ = scheduler.lockState();
            const appended = actor.outbox.append(allocator, message);
            scheduler.unlockState();
            try appended;
            scheduler.notify();
            return args[0];
        }
        if (n.args.len != 0) return error.ArgumentError;
        if (scheduler.block(t, ActorReady{ .actor = actor, .outgoing = false }, null, .interruptible) == .killed) return error.ThreadKilled;
        _ = scheduler.lockState();
        const message = actor.inbox.orderedRemove(0);
        scheduler.unlockState();
        return message;
    }
    return null;
}

fn evalActorObjectCall(object: *value.Object, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const actor = actorOf(object) orelse return null;
    const scheduler = actor.thread.scheduler;
    if (std.mem.eql(u8, n.method, "send") or std.mem.eql(u8, n.method, "<<")) {
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        try expectArity(args, 1, 1);
        const message = try copyActorMessage(args[0], env, allocator);
        _ = scheduler.lockState();
        if (actor.thread.finished) {
            scheduler.unlockState();
            return actorError(env, allocator, "cannot send to a finished actor");
        }
        const appended = actor.inbox.append(allocator, message);
        scheduler.unlockState();
        try appended;
        scheduler.notify();
        return .{ .object = object };
    }
    if (std.mem.eql(u8, n.method, "take")) {
        if (n.args.len != 0) return error.ArgumentError;
        const self = try currentThread(env, allocator);
        if (self == actor.thread) return actorError(env, allocator, "actor cannot take from itself");
        if (scheduler.block(self, ActorReady{ .actor = actor, .outgoing = true }, null, .interruptible) == .killed) return error.ThreadKilled;
        _ = scheduler.lockState();
        if (actor.outbox.items.len > 0) {
            const message = actor.outbox.orderedRemove(0);
            scheduler.unlockState();
            return message;
        }
        if (actor.result_taken) {
            scheduler.unlockState();
            return actorError(env, allocator, "actor result was already taken");
        }
        actor.result_taken = true;
        scheduler.unlockState();
        return try copyActorMessage(try threadOutcome(env, actor.thread), env, allocator);
    }
    if (std.mem.eql(u8, n.method, "alive?")) {
        if (n.args.len != 0) return error.ArgumentError;
        return .{ .boolean = actor.thread.alive() };
    }
    return null;
}

/// A timeout in seconds (`join(limit)`, `sleep(duration)`); `nil` means
/// none.
fn secondsArg(env: *Environment, allocator: std.mem.Allocator, val: Value) EvalError!?f64 {
    const seconds: f64 = switch (val) {
        .nil => return null,
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return error.TypeMismatch,
    };
    if (seconds < 0 or std.math.isNan(seconds)) return raiseNamed(env, allocator, "ArgumentError", "time interval must not be negative", null);
    return seconds;
}

/// The body of a spawned thread: its block, with a `return` slot of its
/// own, so `return` in the block ends the thread with that value.
fn runThread(t: *threads.Thread) void {
    const allocator = t.scheduler.allocator;
    const root = t.scheduler.root;
    var returned: Value = .{ .nil = {} };
    if (invokeClosureScoped(&t.block, t.args, null, &returned, allocator, t.writer)) |result| {
        t.result = result;
    } else |err| switch (err) {
        error.ThreadKilled => t.killed = true,
        error.Return => if (root.pending_return_target == &returned) {
            root.pending_return_target = null;
            t.result = returned;
        } else {
            t.failure = err;
        },
        error.RaisedException => {
            t.failure = err;
            t.exception = root.pending_exception;
        },
        else => t.failure = err,
    }
}

/// After `target` finished: its value, or what it raised, re-raised.
fn threadOutcome(env: *Environment, target: *threads.Thread) EvalError!Value {
    if (target.failure) |err| {
        if (err == error.RaisedException) env.root().pending_exception = target.exception;
        return @errorCast(err);
    }
    return target.result;
}

/// `Thread#status`: `"run"`, `"sleep"`, `"aborting"`, `false` (finished
/// normally or killed), or `nil` (ended by an exception).
fn threadStatus(t: *threads.Thread) Value {
    if (t.finished) return if (t.failure != null) .{ .nil = {} } else .{ .boolean = false };
    if (t.kill_requested) return .{ .string = "aborting" };
    return .{ .string = if (t.blocked) "sleep" else "run" };
}

/// A `Thread#[]` key: a Symbol or String, by name.
fn threadKeyArg(val: Value) EvalError![]const u8 {
    return switch (val) {
        .symbol, .string => |s| s,
        else => error.TypeMismatch,
    };
}

fn threadKeys(map: *std.StringArrayHashMapUnmanaged(Value), allocator: std.mem.Allocator) EvalError!Value {
    const list = array.create(allocator) catch return error.OutOfMemory;
    for (map.keys()) |key| list.append(allocator, .{ .symbol = key }) catch return error.OutOfMemory;
    return .{ .array = list };
}

fn threadPut(map: *std.StringArrayHashMapUnmanaged(Value), allocator: std.mem.Allocator, key: []const u8, val: Value) EvalError!void {
    // `nil` deletes, as in Ruby (`keys` leaves it out).
    if (val == .nil) {
        if (map.getIndex(key)) |index| {
            const owned_key = map.keys()[index];
            _ = map.orderedRemoveAt(index);
            allocator.free(owned_key);
        }
        return;
    }
    const gop = map.getOrPut(allocator, key) catch return error.OutOfMemory;
    if (!gop.found_existing) gop.key_ptr.* = allocator.dupe(u8, key) catch return error.OutOfMemory;
    gop.value_ptr.* = val;
}

/// `Kernel#sleep(duration = nil)`: block the current thread (letting the
/// others run) for `duration` seconds, or until `Thread#wakeup`/`run` when
/// none is given; answers the whole seconds slept.
fn evalSleep(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    try expectArity(args, 0, 1);
    const seconds = if (args.len == 1) try secondsArg(env, allocator, args[0]) else null;
    const scheduler = try schedulerOf(env, allocator);
    const t = try currentThread(env, allocator);
    const start = threads.monotonicNow();
    if (scheduler.sleep(t, if (seconds) |s| threads.deadlineAfter(s) else null) == .killed) return error.ThreadKilled;
    return .{ .integer = @intFromFloat(@round(threads.secondsSince(start))) };
}

/// Dispatch a class method on `Thread` or `Mutex`; `null` for any other
/// class or method.
fn evalThreadClassCall(class_obj: *value.Class, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const m = n.method;
    if (isBuiltinClass(env, class_obj, "Mutex")) {
        if (!std.mem.eql(u8, m, "new")) return null;
        if (n.args.len != 0) return error.ArgumentError;
        const scheduler = try schedulerOf(env, allocator);
        const object = try specialObject(env.root(), allocator, "Mutex");
        object.native_mutex = scheduler.newMutex() catch return error.OutOfMemory;
        return .{ .object = object };
    }
    if (!isBuiltinClass(env, class_obj, "Thread")) return null;
    if (std.mem.eql(u8, m, "Mutex")) return .{ .class = try getBuiltinClass(env.root(), allocator, "Mutex") };
    if (std.mem.eql(u8, m, "new") or std.mem.eql(u8, m, "start") or std.mem.eql(u8, m, "fork")) {
        // `Thread.new(*args) { |*args| ... }`.
        const b = block orelse return threadError(env, allocator, "must be called with a block");
        const args = try evalArguments(n.args, env, allocator, writer);
        errdefer allocator.free(args);
        const scheduler = try schedulerOf(env, allocator);
        const object = try specialObject(env.root(), allocator, "Thread");
        const t = allocator.create(threads.Thread) catch return error.OutOfMemory;
        errdefer allocator.destroy(t);
        t.* = .{ .scheduler = scheduler, .object = object, .block = b.*, .args = args, .writer = writer };
        object.native_thread = t;
        scheduler.spawn(t, runThread) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SpawnFailed => return threadError(env, allocator, if (threads.supported) "can't create Thread: Resource temporarily unavailable" else "can't create Thread: threads are not supported on this platform"),
        };
        // The new OS thread waits for the GIL while this one is running;
        // mark its captured frames before either thread can release them.
        @as(*Environment, @ptrCast(@alignCast(b.env))).markEscaped();
        return .{ .object = object };
    }
    if (n.args.len != 0) return error.ArgumentError;
    if (std.mem.eql(u8, m, "current")) return .{ .object = (try currentThread(env, allocator)).object };
    if (std.mem.eql(u8, m, "main")) return .{ .object = (try schedulerOf(env, allocator)).main.object };
    if (std.mem.eql(u8, m, "list")) {
        const scheduler = try schedulerOf(env, allocator);
        const list = array.create(allocator) catch return error.OutOfMemory;
        for (scheduler.threads.items) |t| {
            if (t.alive() and t.fiber == null) list.append(allocator, .{ .object = t.object }) catch return error.OutOfMemory;
        }
        return .{ .array = list };
    }
    if (std.mem.eql(u8, m, "pass")) {
        const scheduler = try schedulerOf(env, allocator);
        scheduler.pass(try currentThread(env, allocator));
        return .{ .nil = {} };
    }
    if (std.mem.eql(u8, m, "exit")) {
        // `Thread.exit` kills the current thread.
        const t = try currentThread(env, allocator);
        t.kill_requested = true;
        t.dying = true;
        return error.ThreadKilled;
    }
    return null;
}

const ThreadMethod = enum {
    join,
    value,
    kill,
    terminate,
    exit,
    @"alive?",
    status,
    @"stop?",
    name,
    @"name=",
    @"[]",
    @"[]=",
    @"key?",
    keys,
    thread_variable_get,
    thread_variable_set,
    @"thread_variable?",
    thread_variables,
    wakeup,
    run,
    inspect,
    to_s,
};

const MutexMethod = enum { lock, unlock, try_lock, @"locked?", @"owned?", synchronize };

/// Dispatch a method call on a `Thread` or `Mutex`; `null` when `object`
/// isn't one or `n.method` isn't one of its methods.
fn evalThreadObjectCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (mutexOf(object)) |mutex| {
        const method = std.meta.stringToEnum(MutexMethod, n.method) orelse return null;
        if (n.args.len != 0) return error.ArgumentError;
        return try mutexCall(object, mutex, method, block, env, allocator, writer);
    }
    const target = threadOf(object) orelse return null;
    const method = std.meta.stringToEnum(ThreadMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const scheduler = target.scheduler;
    const self = try currentThread(env, allocator);
    switch (method) {
        .join, .value => {
            try expectArity(args, 0, if (method == .join) 1 else 0);
            if (target == self) return threadError(env, allocator, "Target thread must not be current thread");
            if (target == scheduler.main) return threadError(env, allocator, "Target thread must not be main thread");
            const limit = if (args.len == 1) try secondsArg(env, allocator, args[0]) else null;
            switch (scheduler.join(self, target, if (limit) |s| threads.deadlineAfter(s) else null)) {
                .ready => {},
                .timed_out => return .{ .nil = {} },
                .killed => return error.ThreadKilled,
            }
            const result = try threadOutcome(env, target);
            return if (method == .value) result else .{ .object = object };
        },
        .kill, .terminate, .exit => {
            try expectArity(args, 0, 0);
            if (target == self) {
                target.kill_requested = true;
                target.dying = true;
                return error.ThreadKilled;
            }
            scheduler.kill(target);
            return .{ .object = object };
        },
        .@"alive?" => return .{ .boolean = target.alive() },
        .status => return threadStatus(target),
        .@"stop?" => return .{ .boolean = target.finished or target.blocked },
        .name => return target.name,
        .@"name=" => {
            try expectArity(args, 1, 1);
            if (args[0] != .nil and args[0] != .string) return error.TypeMismatch;
            target.name = args[0];
            return args[0];
        },
        .@"[]", .thread_variable_get => {
            try expectArity(args, 1, 1);
            const map = if (method == .@"[]") &target.locals else &target.variables;
            return map.get(try threadKeyArg(args[0])) orelse .{ .nil = {} };
        },
        .@"[]=", .thread_variable_set => {
            try expectArity(args, 2, 2);
            const map = if (method == .@"[]=") &target.locals else &target.variables;
            try threadPut(map, allocator, try threadKeyArg(args[0]), args[1]);
            return args[1];
        },
        .@"key?", .@"thread_variable?" => {
            try expectArity(args, 1, 1);
            const map = if (method == .@"key?") &target.locals else &target.variables;
            return .{ .boolean = map.contains(try threadKeyArg(args[0])) };
        },
        .keys => return try threadKeys(&target.locals, allocator),
        .thread_variables => return try threadKeys(&target.variables, allocator),
        .wakeup, .run => {
            if (target.finished) return threadError(env, allocator, "killed thread");
            scheduler.wakeup(target);
            if (method == .run) scheduler.pass(self);
            return .{ .object = object };
        },
        .inspect, .to_s => {
            const status = threadStatus(target);
            const label = switch (status) {
                .string => |s| s,
                else => "dead",
            };
            const text = if (target.name == .string)
                std.fmt.allocPrint(allocator, "#<Thread:0x{x}@{s} {s}>", .{ @intFromPtr(target), target.name.string, label })
            else
                std.fmt.allocPrint(allocator, "#<Thread:0x{x} {s}>", .{ @intFromPtr(target), label });
            return .{ .string = text catch return error.OutOfMemory };
        },
    }
}

fn mutexCall(object: *value.Object, mutex: *threads.Mutex, method: MutexMethod, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const scheduler = try schedulerOf(env, allocator);
    const self = try currentThread(env, allocator);
    switch (method) {
        .lock => {
            try mutexLock(scheduler, self, mutex, env, allocator);
            return .{ .object = object };
        },
        .unlock => {
            try mutexUnlock(scheduler, self, mutex, env, allocator);
            return .{ .object = object };
        },
        .try_lock => return .{ .boolean = scheduler.ownerOf(mutex) != self and scheduler.tryLockMutex(self, mutex) },
        .@"locked?" => return .{ .boolean = scheduler.ownerOf(mutex) != null },
        .@"owned?" => return .{ .boolean = scheduler.ownerOf(mutex) == self },
        .synchronize => {
            // `mutex.synchronize { ... }`: the block's value, with the lock
            // released however the block ends.
            const b = block orelse return threadError(env, allocator, "must be called with a block");
            try mutexLock(scheduler, self, mutex, env, allocator);
            const result = invokeClosureValues(b, &.{}, allocator, writer) catch |err| {
                if (scheduler.ownerOf(mutex) == self) scheduler.unlockMutex(self, mutex);
                return err;
            };
            if (scheduler.ownerOf(mutex) == self) scheduler.unlockMutex(self, mutex);
            return result;
        },
    }
}

fn mutexLock(scheduler: *threads.Scheduler, self: *threads.Thread, mutex: *threads.Mutex, env: *Environment, allocator: std.mem.Allocator) EvalError!void {
    if (scheduler.ownerOf(mutex) == self) return threadError(env, allocator, "deadlock; recursive locking");
    scheduler.lockMutex(self, mutex) catch |err| return err;
}

fn mutexUnlock(scheduler: *threads.Scheduler, self: *threads.Thread, mutex: *threads.Mutex, env: *Environment, allocator: std.mem.Allocator) EvalError!void {
    const owner = scheduler.ownerOf(mutex) orelse return threadError(env, allocator, "Attempt to unlock a mutex which is not locked");
    if (owner != self) return threadError(env, allocator, "Attempt to unlock a mutex which is locked by another thread/fiber");
    scheduler.unlockMutex(self, mutex);
}

// Queue, ConditionVariable, and Fiber share the thread scheduler's wakeup
// condition. Blocked predicates read under its lock; callers change state
// while holding the interpreter lock.
const SyncQueue = struct {
    items: std.ArrayList(Value) = .empty,
    capacity: ?usize = null,
    fn deinit(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *SyncQueue = @ptrCast(@alignCast(ptr));
        self.items.deinit(allocator);
        allocator.destroy(self);
    }
};

const SyncCondition = struct {
    waiters: usize = 0,
    tokens: usize = 0,
    fn deinit(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        allocator.destroy(@as(*SyncCondition, @ptrCast(@alignCast(ptr))));
    }
};

const QueueReady = struct {
    queue: *SyncQueue,
    space: bool,
    pub fn ready(self: QueueReady) bool {
        return if (self.space) self.queue.items.items.len < self.queue.capacity.? else self.queue.items.items.len > 0;
    }
};

const ConditionReady = struct {
    condition: *SyncCondition,
    pub fn ready(self: ConditionReady) bool {
        if (self.condition.tokens == 0) return false;
        self.condition.tokens -= 1;
        return true;
    }
};

fn packedValues(args: []const Value, allocator: std.mem.Allocator) EvalError!Value {
    if (args.len == 0) return .{ .nil = {} };
    if (args.len == 1) return args[0];
    const result = array.create(allocator) catch return error.OutOfMemory;
    for (args) |arg| result.append(allocator, arg) catch return error.OutOfMemory;
    return .{ .array = result };
}

fn runFiber(t: *threads.Thread) void {
    const fiber = t.fiber.?;
    const scheduler = t.scheduler;
    if (scheduler.fiberWait(t, fiber, .running) == .killed) return;
    runThread(t);
    scheduler.fiberHandoff(fiber, .dead, t.result);
}

fn evalSyncClassCall(class_obj: *value.Class, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const root = env.root();
    const name = class_obj.name;
    if (isBuiltinClass(env, class_obj, "Fiber")) {
        if (std.mem.eql(u8, n.method, "yield")) {
            const t = try currentThread(env, allocator);
            const fiber = t.fiber orelse return raiseNamed(env, allocator, "FiberError", "attempt to yield on a root fiber", null);
            const args = try evalArguments(n.args, env, allocator, writer);
            defer allocator.free(args);
            const yielded = try packedValues(args, allocator);
            t.scheduler.fiberHandoff(fiber, .suspended, yielded);
            if (t.scheduler.fiberWait(t, fiber, .running) == .killed) return error.ThreadKilled;
            return fiber.value;
        }
        if (!std.mem.eql(u8, n.method, "new")) return null;
        if (n.args.len != 0) return error.ArgumentError;
        const b = block orelse return raiseNamed(env, allocator, "ArgumentError", "tried to create Fiber object without a block", null);
        const scheduler = try schedulerOf(env, allocator);
        const object = try specialObject(root, allocator, "Fiber");
        const t = allocator.create(threads.Thread) catch return error.OutOfMemory;
        errdefer allocator.destroy(t);
        const fiber = allocator.create(threads.Fiber) catch return error.OutOfMemory;
        errdefer allocator.destroy(fiber);
        const owner = try currentThread(env, allocator);
        t.* = .{ .scheduler = scheduler, .object = owner.object, .block = b.*, .writer = writer, .fiber = fiber };
        fiber.* = .{ .owner = owner, .thread = t };
        try scheduler.fibers.append(allocator, fiber);
        errdefer _ = scheduler.fibers.pop();
        scheduler.spawn(t, runFiber) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SpawnFailed => return threadError(env, allocator, if (threads.supported) "can't create Fiber: Resource temporarily unavailable" else "can't create Fiber: threads are not supported on this platform"),
        };
        @as(*Environment, @ptrCast(@alignCast(b.env))).markEscaped();
        object.native_fiber = fiber;
        return .{ .object = object };
    }
    if (!std.mem.eql(u8, n.method, "new")) return null;
    const is_queue = isBuiltinClass(env, class_obj, "Queue");
    const is_sized = isBuiltinClass(env, class_obj, "SizedQueue");
    const is_condition = isBuiltinClass(env, class_obj, "ConditionVariable");
    if (!is_queue and !is_sized and !is_condition) return null;
    if (is_condition) {
        if (n.args.len != 0) return error.ArgumentError;
        const object = try specialObject(root, allocator, name);
        const condition = allocator.create(SyncCondition) catch return error.OutOfMemory;
        condition.* = .{};
        object.native_sync = condition;
        object.native_sync_deinit = SyncCondition.deinit;
        return .{ .object = object };
    }
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    try expectArity(args, if (is_sized) 1 else 0, if (is_sized) 1 else 0);
    var capacity: ?usize = null;
    if (is_sized) {
        if (args[0] != .integer) return error.TypeMismatch;
        if (args[0].integer <= 0) return raiseNamed(env, allocator, "ArgumentError", "queue size must be positive", null);
        capacity = @intCast(args[0].integer);
    }
    const object = try specialObject(root, allocator, name);
    const queue = allocator.create(SyncQueue) catch return error.OutOfMemory;
    queue.* = .{ .capacity = capacity };
    object.native_sync = queue;
    object.native_sync_deinit = SyncQueue.deinit;
    return .{ .object = object };
}

fn evalSyncObjectCall(object: *value.Object, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (object.native_fiber) |ptr| {
        if (!std.mem.eql(u8, n.method, "resume") and !std.mem.eql(u8, n.method, "alive?")) return null;
        const fiber: *threads.Fiber = @ptrCast(@alignCast(ptr));
        if (std.mem.eql(u8, n.method, "alive?")) {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = fiber.state != .dead };
        }
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        const caller = try currentThread(env, allocator);
        if (caller != fiber.owner) return raiseNamed(env, allocator, "FiberError", "fiber called across threads", null);
        if (fiber.state == .running) return raiseNamed(env, allocator, "FiberError", "double resume", null);
        if (fiber.state == .dead) return raiseNamed(env, allocator, "FiberError", "dead fiber called", null);
        if (fiber.state == .created) fiber.thread.args = allocator.dupe(Value, args) catch return error.OutOfMemory;
        const input = try packedValues(args, allocator);
        const scheduler = fiber.thread.scheduler;
        scheduler.fiberHandoff(fiber, .running, input);
        if (scheduler.fiberWait(caller, fiber, .suspended) == .killed) return error.ThreadKilled;
        if (fiber.state == .dead) return try threadOutcome(env, fiber.thread);
        return fiber.value;
    }
    const ptr = object.native_sync orelse return null;
    const scheduler = try schedulerOf(env, allocator);
    const self = try currentThread(env, allocator);
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    if (isBuiltinClass(env, object.class, "ConditionVariable")) {
        const condition: *SyncCondition = @ptrCast(@alignCast(ptr));
        if (std.mem.eql(u8, n.method, "signal") or std.mem.eql(u8, n.method, "broadcast")) {
            try expectArity(args, 0, 0);
            _ = scheduler.lockState();
            const available = condition.waiters -| condition.tokens;
            condition.tokens += if (std.mem.eql(u8, n.method, "signal")) @min(available, 1) else available;
            scheduler.unlockState();
            scheduler.notify();
            return .{ .object = object };
        }
        if (!std.mem.eql(u8, n.method, "wait")) return null;
        try expectArity(args, 1, 2);
        if (args[0] != .object) return error.TypeMismatch;
        const mutex = mutexOf(args[0].object) orelse return error.TypeMismatch;
        if (scheduler.ownerOf(mutex) != self) return threadError(env, allocator, "mutex not owned");
        const seconds = if (args.len == 2) try secondsArg(env, allocator, args[1]) else null;
        _ = scheduler.lockState();
        condition.waiters += 1;
        scheduler.unlockState();
        scheduler.unlockMutex(self, mutex);
        const wake = scheduler.block(self, ConditionReady{ .condition = condition }, if (seconds) |s| threads.deadlineAfter(s) else null, .interruptible);
        _ = scheduler.lockState();
        condition.waiters -= 1;
        condition.tokens = @min(condition.tokens, condition.waiters);
        scheduler.unlockState();
        try mutexLock(scheduler, self, mutex, env, allocator);
        if (wake == .killed) return error.ThreadKilled;
        return .{ .object = object };
    }
    const queue: *SyncQueue = @ptrCast(@alignCast(ptr));
    if (std.mem.eql(u8, n.method, "push") or std.mem.eql(u8, n.method, "enq")) {
        try expectArity(args, 1, 2);
        const nonblock = args.len == 2 and args[1] != .nil and !(args[1] == .boolean and !args[1].boolean);
        if (queue.capacity != null) while (queue.items.items.len >= queue.capacity.?) {
            if (nonblock) return threadError(env, allocator, "queue full");
            if (scheduler.block(self, QueueReady{ .queue = queue, .space = true }, null, .interruptible) == .killed) return error.ThreadKilled;
        };
        _ = scheduler.lockState();
        const append_result = queue.items.append(allocator, args[0]);
        scheduler.unlockState();
        try append_result;
        scheduler.notify();
        return .{ .object = object };
    }
    if (std.mem.eql(u8, n.method, "pop") or std.mem.eql(u8, n.method, "deq") or std.mem.eql(u8, n.method, "shift")) {
        try expectArity(args, 0, 1);
        const nonblock = args.len == 1 and args[0] != .nil and !(args[0] == .boolean and !args[0].boolean);
        while (queue.items.items.len == 0) {
            if (nonblock) return threadError(env, allocator, "queue empty");
            if (scheduler.block(self, QueueReady{ .queue = queue, .space = false }, null, .interruptible) == .killed) return error.ThreadKilled;
        }
        _ = scheduler.lockState();
        const item = queue.items.orderedRemove(0);
        scheduler.unlockState();
        scheduler.notify();
        return item;
    }
    if (std.mem.eql(u8, n.method, "size") or std.mem.eql(u8, n.method, "length")) {
        try expectArity(args, 0, 0);
        return .{ .integer = @intCast(queue.items.items.len) };
    }
    if (std.mem.eql(u8, n.method, "empty?")) {
        try expectArity(args, 0, 0);
        return .{ .boolean = queue.items.items.len == 0 };
    }
    if (std.mem.eql(u8, n.method, "max") and queue.capacity != null) {
        try expectArity(args, 0, 0);
        return .{ .integer = @intCast(queue.capacity.?) };
    }
    return null;
}

//------------------------------------------------------------------------------
// Heap, PriorityQueue, SortedSet, SortedMap, LRUCache, and Trie
//
// Builtin pseudo-classes whose instances keep their elements in
// `Object.native_collection` (see `value.Collection`); the data structures
// themselves live in `collections.zig`. Elements are ordered by `<=>`
// (`Value.compare`: numbers with numbers, strings with strings), except
// that a heap may take an ordering block. `LRUCache` keys are scalars, like
// `Hash` keys, and `Trie` keys are strings.
//------------------------------------------------------------------------------

const Collection = value.Collection;
const HeapData = collections.BinaryHeap(Collection.HeapEntry);

const CollectionKind = enum { heap, min_heap, max_heap, priority_queue, sorted_set, sorted_map, lru_cache, trie };

const collection_classes = [_]struct { []const u8, CollectionKind }{
    .{ "Heap", .heap },            .{ "MinHeap", .min_heap },     .{ "MaxHeap", .max_heap },   .{ "PriorityQueue", .priority_queue },
    .{ "SortedSet", .sorted_set }, .{ "SortedMap", .sorted_map }, .{ "LRUCache", .lru_cache }, .{ "Trie", .trie },
};

fn collectionKindOf(env: *Environment, class_obj: *value.Class) ?CollectionKind {
    for (collection_classes) |entry| {
        if (isBuiltinClass(env, class_obj, entry[0])) return entry[1];
    }
    return null;
}

fn comparisonFailed(env: *Environment, allocator: std.mem.Allocator, a: Value, b: Value) EvalError {
    const message = std.fmt.allocPrint(allocator, "comparison of {s} with {s} failed", .{ a.typeName(), b.typeName() }) catch return error.OutOfMemory;
    return raiseNamed(env, allocator, "ArgumentError", message, null);
}

/// Orders values by `<=>`, raising `ArgumentError` for incomparable ones.
const ValueOrder = struct {
    env: *Environment,
    allocator: std.mem.Allocator,

    pub fn order(self: ValueOrder, a: Value, b: Value) EvalError!std.math.Order {
        return a.compare(b) catch return comparisonFailed(self.env, self.allocator, a, b);
    }
};

/// Orders `SortedMap` entries by key.
const PairOrder = struct {
    values: ValueOrder,

    pub fn order(self: PairOrder, a: Collection.Pair, b: Collection.Pair) EvalError!std.math.Order {
        return self.values.order(a.key, b.key);
    }
};

/// Orders heap entries by key — through the heap's block when it has one,
/// otherwise by `<=>` (reversed for a max-heap) — then by insertion, so
/// equal keys come out first in, first out.
const HeapOrder = struct {
    values: ValueOrder,
    collection: *Collection,
    writer: *std.Io.Writer,

    pub fn before(self: HeapOrder, a: Collection.HeapEntry, b: Collection.HeapEntry) EvalError!bool {
        const ord = try self.keyOrder(a.key, b.key);
        return if (ord == .eq) a.seq < b.seq else ord == .lt;
    }

    fn keyOrder(self: HeapOrder, a: Value, b: Value) EvalError!std.math.Order {
        if (self.collection.block) |*block| {
            // The block answers either like `<=>` (an Integer) or with
            // whether `a` comes out before `b`; a falsy answer is asked the
            // other way round to tell "after" from "tied".
            const allocator = self.values.allocator;
            const verdict = try invokeClosureValues(block, &.{ a, b }, allocator, self.writer);
            if (verdict == .integer) return std.math.order(verdict.integer, 0);
            if (verdict.isTruthy()) return .lt;
            return if ((try invokeClosureValues(block, &.{ b, a }, allocator, self.writer)).isTruthy()) .gt else .eq;
        }
        const ord = try self.values.order(a, b);
        return if (self.collection.descending) ord.invert() else ord;
    }
};

fn heapOrder(collection: *Collection, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) HeapOrder {
    return .{ .values = .{ .env = env, .allocator = allocator }, .collection = collection, .writer = writer };
}

fn heapPush(collection: *Collection, key: Value, item: Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    const entry: Collection.HeapEntry = .{ .key = key, .item = item, .seq = collection.next_seq };
    collection.next_seq += 1;
    const heap = switch (collection.data) {
        .heap, .priority_queue => |*heap| heap,
        else => unreachable,
    };
    heap.push(allocator, entry, heapOrder(collection, env, allocator, writer)) catch |err| return err;
}

fn newCollection(env: *Environment, allocator: std.mem.Allocator, class_name: []const u8, data: Collection.Data) EvalError!*value.Object {
    const object = try specialObject(env.root(), allocator, class_name);
    const collection = allocator.create(Collection) catch return error.OutOfMemory;
    collection.* = .{ .data = data };
    object.native_collection = collection;
    return object;
}

/// A `Trie` key: a String, or a Symbol's name.
fn trieKeyArg(val: Value) EvalError![]const u8 {
    return switch (val) {
        .string, .symbol => |s| s,
        else => error.TypeMismatch,
    };
}

fn positiveCapacity(env: *Environment, allocator: std.mem.Allocator, val: Value) EvalError!usize {
    const n = try expectInteger(val);
    if (n <= 0) return raiseNamed(env, allocator, "ArgumentError", "capacity must be positive", null);
    return @intCast(n);
}

/// Dispatch `new` on a collection class; `null` for any other class or
/// method.
fn evalCollectionClassCall(class_obj: *value.Class, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const kind = collectionKindOf(env, class_obj) orelse return null;
    if (!std.mem.eql(u8, n.method, "new")) return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    try expectArity(args, if (kind == .lru_cache) 1 else 0, 1);
    switch (kind) {
        .heap, .min_heap, .max_heap => {
            // `Heap.new(items = []) { |a, b| ... }`.
            const object = try newCollection(env, allocator, class_obj.name, .{ .heap = .{} });
            const collection = object.native_collection.?;
            collection.descending = kind == .max_heap;
            if (block) |b| collection.block = b.*;
            if (args.len == 1) {
                if (args[0] != .array) return error.TypeMismatch;
                for (args[0].array.items) |item| try heapPush(collection, item, item, env, allocator, writer);
            }
            return .{ .object = object };
        },
        .priority_queue => {
            // `PriorityQueue.new(:max)` (highest priority first, the
            // default) or `PriorityQueue.new(:min)`.
            const order: []const u8 = if (args.len == 1) switch (args[0]) {
                .symbol => |s| s,
                else => return error.TypeMismatch,
            } else "max";
            if (!std.mem.eql(u8, order, "max") and !std.mem.eql(u8, order, "min")) {
                return raiseNamed(env, allocator, "ArgumentError", "order must be :min or :max", null);
            }
            const object = try newCollection(env, allocator, class_obj.name, .{ .priority_queue = .{} });
            object.native_collection.?.descending = std.mem.eql(u8, order, "max");
            return .{ .object = object };
        },
        .sorted_set => {
            // `SortedSet.new(items = [])`.
            const object = try newCollection(env, allocator, class_obj.name, .{ .sorted_set = .{} });
            if (args.len == 1) {
                if (args[0] != .array) return error.TypeMismatch;
                const set = &object.native_collection.?.data.sorted_set;
                const ctx: ValueOrder = .{ .env = env, .allocator = allocator };
                for (args[0].array.items) |item| _ = set.add(allocator, item, ctx) catch |err| return err;
            }
            return .{ .object = object };
        },
        .sorted_map => {
            // `SortedMap.new(hash = {})`.
            const object = try newCollection(env, allocator, class_obj.name, .{ .sorted_map = .{} });
            if (args.len == 1) {
                if (args[0] != .hash) return error.TypeMismatch;
                const map = &object.native_collection.?.data.sorted_map;
                const ctx: PairOrder = .{ .values = .{ .env = env, .allocator = allocator } };
                var it = args[0].hash.entries.iterator();
                while (it.next()) |entry| {
                    _ = map.put(allocator, .{ .key = hash.decodeKey(entry.key_ptr.*), .value = entry.value_ptr.* }, ctx) catch |err| return err;
                }
            }
            return .{ .object = object };
        },
        .lru_cache => {
            // `LRUCache.new(capacity)`.
            const capacity = try positiveCapacity(env, allocator, args[0]);
            const object = try newCollection(env, allocator, class_obj.name, .{ .lru = .init(capacity) });
            return .{ .object = object };
        },
        .trie => {
            // `Trie.new(words = [])`, each word mapped to `true`, or
            // `Trie.new(hash)` mapping each key to its value.
            const object = try newCollection(env, allocator, class_obj.name, .{ .trie = .{} });
            const trie = &object.native_collection.?.data.trie;
            if (args.len == 1) switch (args[0]) {
                .array => |words| for (words.items) |word| {
                    _ = trie.put(allocator, try trieKeyArg(word), .{ .boolean = true }) catch return error.OutOfMemory;
                },
                .hash => |table| {
                    var it = table.entries.iterator();
                    while (it.next()) |entry| {
                        const key = try trieKeyArg(hash.decodeKey(entry.key_ptr.*));
                        _ = trie.put(allocator, key, entry.value_ptr.*) catch return error.OutOfMemory;
                    }
                },
                else => return error.TypeMismatch,
            };
            return .{ .object = object };
        },
    }
}

/// Dispatch a method call on a collection instance; `null` when `object`
/// isn't one or `n.method` isn't one of its methods.
fn evalCollectionObjectCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const collection = object.native_collection orelse return null;
    // Check the method first, so a call that falls through to the generic
    // `Object` methods doesn't evaluate its arguments twice.
    const known = switch (collection.data) {
        .heap => std.meta.stringToEnum(HeapMethod, n.method) != null,
        .priority_queue => std.meta.stringToEnum(PriorityQueueMethod, n.method) != null,
        .sorted_set => std.meta.stringToEnum(SortedSetMethod, n.method) != null,
        .sorted_map => std.meta.stringToEnum(SortedMapMethod, n.method) != null,
        .lru => std.meta.stringToEnum(LruMethod, n.method) != null,
        .trie => std.meta.stringToEnum(TrieMethod, n.method) != null,
    };
    if (!known) return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    return collectionCall(object, n.method, args, block, env, allocator, writer);
}

fn collectionCall(object: *value.Object, method: []const u8, args: []const Value, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const collection = object.native_collection.?;
    return switch (collection.data) {
        .heap => heapCall(object, collection, method, args, env, allocator, writer),
        .priority_queue => priorityQueueCall(object, collection, method, args, env, allocator, writer),
        .sorted_set => |*set| sortedSetCall(object, set, method, args, block, env, allocator, writer),
        .sorted_map => |*map| sortedMapCall(object, map, method, args, block, env, allocator, writer),
        .lru => |*cache| lruCall(object, cache, method, args, block, env, allocator, writer),
        .trie => |*trie| trieCall(object, trie, method, args, block, env, allocator, writer),
    };
}

/// `collection.inspect`/`to_s` as a String.
fn collectionString(object: *value.Object, allocator: std.mem.Allocator) EvalError!Value {
    var out: std.Io.Writer.Allocating = .init(allocator);
    _ = writeCollection(&out.writer, object, allocator) catch return error.OutOfMemory;
    return .{ .string = out.toOwnedSlice() catch return error.OutOfMemory };
}

/// `#<SortedSet: {1, 2}>` and friends, for `puts`/`p`/`inspect`. Heaps
/// show only their size and top, since listing them in order could call an
/// ordering block. `false` when `object` isn't a collection.
fn writeCollection(writer: *std.Io.Writer, object: *value.Object, allocator: std.mem.Allocator) error{ WriteFailed, OutOfMemory }!bool {
    const collection = object.native_collection orelse return false;
    const name = object.class.name;
    switch (collection.data) {
        .heap, .priority_queue => |*heap| {
            try writer.print("#<{s} size={d}", .{ name, heap.len() });
            if (heap.peek()) |top| {
                try writer.writeAll(" top=");
                try writeInspectValue(writer, top.item, allocator);
            }
            try writer.writeAll(">");
        },
        .sorted_set => |*set| {
            try writer.print("#<{s}: {{", .{name});
            for (set.items.items, 0..) |item, i| {
                if (i > 0) try writer.writeAll(", ");
                try writeInspectValue(writer, item, allocator);
            }
            try writer.writeAll("}>");
        },
        .sorted_map => |*map| {
            try writer.print("#<{s}: {{", .{name});
            for (map.items.items, 0..) |pair, i| {
                if (i > 0) try writer.writeAll(", ");
                try writeInspectValue(writer, pair.key, allocator);
                try writer.writeAll("=>");
                try writeInspectValue(writer, pair.value, allocator);
            }
            try writer.writeAll("}>");
        },
        .lru => |*cache| {
            try writer.print("#<{s} capacity={d}: {{", .{ name, cache.capacity });
            var it = cache.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try writer.writeAll(", ");
                first = false;
                try writeInspectValue(writer, entry.value.key, allocator);
                try writer.writeAll("=>");
                try writeInspectValue(writer, entry.value.value, allocator);
            }
            try writer.writeAll("}>");
        },
        .trie => |*trie| {
            const entries = try trie.collect(allocator, "");
            defer {
                for (entries) |entry| allocator.free(entry.key);
                allocator.free(entries);
            }
            try writer.print("#<{s}: {{", .{name});
            for (entries, 0..) |entry, i| {
                if (i > 0) try writer.writeAll(", ");
                try writeInspectValue(writer, .{ .string = entry.key }, allocator);
                try writer.writeAll("=>");
                try writeInspectValue(writer, entry.value, allocator);
            }
            try writer.writeAll("}>");
        },
    }
    return true;
}

/// The first or last `count` of `items` (`first(n)`/`last(n)`), or the
/// single first/last element (`nil` when empty) with no count.
fn endItems(items: []const Value, args: []const Value, from_end: bool, allocator: std.mem.Allocator) EvalError!Value {
    try expectArity(args, 0, 1);
    if (args.len == 0) {
        if (items.len == 0) return .{ .nil = {} };
        return if (from_end) items[items.len - 1] else items[0];
    }
    const count = try expectInteger(args[0]);
    if (count < 0) return error.ArgumentError;
    const take = @min(items.len, @as(usize, @intCast(count)));
    const slice = if (from_end) items[items.len - take ..] else items[0..take];
    return .{ .array = array.copy(allocator, slice) catch return error.OutOfMemory };
}

fn comparable(a: Value, b: Value) bool {
    _ = a.compare(b) catch return false;
    return true;
}

fn pairArray(allocator: std.mem.Allocator, key: Value, val: Value) EvalError!Value {
    return .{ .array = array.copy(allocator, &.{ key, val }) catch return error.OutOfMemory };
}

const HeapMethod = enum { push, @"<<", insert, add, pop, peek, top, size, length, count, @"empty?", clear, to_a, @"include?", @"member?", inspect, to_s };

fn heapCall(object: *value.Object, collection: *Collection, method_name: []const u8, args: []const Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(HeapMethod, method_name) orelse return null;
    const heap = &collection.data.heap;
    switch (method) {
        .push, .insert, .add => try expectArity(args, 1, null),
        .@"<<", .@"include?", .@"member?" => try expectArity(args, 1, 1),
        else => try expectArity(args, 0, 0),
    }
    switch (method) {
        .push, .@"<<", .insert, .add => {
            for (args) |item| try heapPush(collection, item, item, env, allocator, writer);
            return .{ .object = object };
        },
        .pop => {
            const entry = (heap.pop(heapOrder(collection, env, allocator, writer)) catch |err| return err) orelse return .{ .nil = {} };
            return entry.item;
        },
        .peek, .top => return if (heap.peek()) |entry| entry.item else .{ .nil = {} },
        .size, .length, .count => return .{ .integer = @intCast(heap.len()) },
        .@"empty?" => return .{ .boolean = heap.len() == 0 },
        .clear => {
            heap.clear();
            return .{ .object = object };
        },
        .to_a => {
            // In the order repeated `pop`s would return them.
            const entries = heap.sorted(allocator, heapOrder(collection, env, allocator, writer)) catch |err| return err;
            defer allocator.free(entries);
            const list = array.create(allocator) catch return error.OutOfMemory;
            list.ensureTotalCapacity(allocator, entries.len) catch return error.OutOfMemory;
            for (entries) |entry| list.appendAssumeCapacity(entry.item);
            return .{ .array = list };
        },
        .@"include?", .@"member?" => {
            for (heap.items.items) |entry| {
                if (entry.item.equals(args[0])) return .{ .boolean = true };
            }
            return .{ .boolean = false };
        },
        .inspect, .to_s => return try collectionString(object, allocator),
    }
}

const PriorityQueueMethod = enum { push, pop, pop_with_priority, peek, peek_priority, size, length, count, @"empty?", clear, to_a, @"include?", inspect, to_s };

fn priorityQueueCall(object: *value.Object, collection: *Collection, method_name: []const u8, args: []const Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(PriorityQueueMethod, method_name) orelse return null;
    const heap = &collection.data.priority_queue;
    switch (method) {
        .push => try expectArity(args, 2, 2),
        .@"include?" => try expectArity(args, 1, 1),
        else => try expectArity(args, 0, 0),
    }
    switch (method) {
        .push => {
            // `push(item, priority)`.
            try heapPush(collection, args[1], args[0], env, allocator, writer);
            return .{ .object = object };
        },
        .pop, .pop_with_priority => {
            const entry = (heap.pop(heapOrder(collection, env, allocator, writer)) catch |err| return err) orelse return .{ .nil = {} };
            return if (method == .pop) entry.item else try pairArray(allocator, entry.item, entry.key);
        },
        .peek => return if (heap.peek()) |entry| entry.item else .{ .nil = {} },
        .peek_priority => return if (heap.peek()) |entry| entry.key else .{ .nil = {} },
        .size, .length, .count => return .{ .integer = @intCast(heap.len()) },
        .@"empty?" => return .{ .boolean = heap.len() == 0 },
        .clear => {
            heap.clear();
            return .{ .object = object };
        },
        .to_a => {
            const entries = heap.sorted(allocator, heapOrder(collection, env, allocator, writer)) catch |err| return err;
            defer allocator.free(entries);
            const list = array.create(allocator) catch return error.OutOfMemory;
            list.ensureTotalCapacity(allocator, entries.len) catch return error.OutOfMemory;
            for (entries) |entry| list.appendAssumeCapacity(entry.item);
            return .{ .array = list };
        },
        .@"include?" => {
            for (heap.items.items) |entry| {
                if (entry.item.equals(args[0])) return .{ .boolean = true };
            }
            return .{ .boolean = false };
        },
        .inspect, .to_s => return try collectionString(object, allocator),
    }
}

const SortedSetMethod = enum { add, @"<<", push, @"add?", delete, @"delete?", @"include?", @"member?", size, length, count, @"empty?", first, min, last, max, shift, pop, to_a, entries, each, floor, ceil, between, clear, inspect, to_s };

fn sortedSetCall(object: *value.Object, set: *collections.SortedList(Value), method_name: []const u8, args: []const Value, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(SortedSetMethod, method_name) orelse return null;
    const ctx: ValueOrder = .{ .env = env, .allocator = allocator };
    switch (method) {
        .add, .push => try expectArity(args, 1, null),
        .first, .last => {},
        .between => try expectArity(args, 2, 2),
        .@"<<", .@"add?", .delete, .@"delete?", .@"include?", .@"member?", .floor, .ceil => try expectArity(args, 1, 1),
        else => try expectArity(args, 0, 0),
    }
    switch (method) {
        .add, .@"<<", .push => {
            for (args) |item| _ = set.add(allocator, item, ctx) catch |err| return err;
            return .{ .object = object };
        },
        .@"add?" => return if (set.add(allocator, args[0], ctx) catch |err| return err) .{ .object = object } else .{ .nil = {} },
        .delete => {
            _ = set.remove(args[0], ctx) catch |err| return err;
            return .{ .object = object };
        },
        .@"delete?" => return if (set.remove(args[0], ctx) catch |err| return err) |_| .{ .object = object } else .{ .nil = {} },
        .@"include?", .@"member?" => {
            // Elements of another type simply aren't members.
            if (set.len() > 0 and !comparable(set.items.items[0], args[0])) return .{ .boolean = false };
            return .{ .boolean = (set.find(args[0], ctx) catch |err| return err).found };
        },
        .size, .length, .count => return .{ .integer = @intCast(set.len()) },
        .@"empty?" => return .{ .boolean = set.len() == 0 },
        .first, .last => return try endItems(set.items.items, args, method == .last, allocator),
        .min => return try endItems(set.items.items, args, false, allocator),
        .max => return try endItems(set.items.items, args, true, allocator),
        .shift => return if (set.len() == 0) .{ .nil = {} } else set.items.orderedRemove(0),
        .pop => return set.items.pop() orelse .{ .nil = {} },
        .to_a, .entries => return .{ .array = array.copy(allocator, set.items.items) catch return error.OutOfMemory },
        .each => {
            const b = block orelse return error.NoBlockGiven;
            // Iterate a snapshot, so the block may change the set.
            const snapshot = allocator.dupe(Value, set.items.items) catch return error.OutOfMemory;
            defer allocator.free(snapshot);
            for (snapshot) |item| _ = try invokeClosureValues(b, &.{item}, allocator, writer);
            return .{ .object = object };
        },
        .floor => return (set.floor(args[0], ctx) catch |err| return err) orelse .{ .nil = {} },
        .ceil => return (set.ceil(args[0], ctx) catch |err| return err) orelse .{ .nil = {} },
        .between => return .{ .array = array.copy(allocator, set.range(args[0], args[1], ctx) catch |err| return err) catch return error.OutOfMemory },
        .clear => {
            set.clear();
            return .{ .object = object };
        },
        .inspect, .to_s => return try collectionString(object, allocator),
    }
}

const SortedMapMethod = enum { @"[]", @"[]=", store, fetch, delete, @"key?", @"has_key?", @"include?", @"member?", size, length, count, @"empty?", keys, values, first, last, min_key, max_key, floor, ceil, between, each, each_pair, to_a, to_h, clear, inspect, to_s };

fn sortedMapCall(object: *value.Object, map: *collections.SortedList(Collection.Pair), method_name: []const u8, args: []const Value, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(SortedMapMethod, method_name) orelse return null;
    const ctx: PairOrder = .{ .values = .{ .env = env, .allocator = allocator } };
    const items = map.items.items;
    switch (method) {
        .@"[]=", .store, .between => try expectArity(args, 2, 2),
        .fetch => try expectArity(args, 1, 2),
        .@"[]", .delete, .@"key?", .@"has_key?", .@"include?", .@"member?", .floor, .ceil => try expectArity(args, 1, 1),
        else => try expectArity(args, 0, 0),
    }
    const probe: Collection.Pair = .{ .key = if (args.len > 0) args[0] else .{ .nil = {} }, .value = .{ .nil = {} } };
    switch (method) {
        .@"[]=", .store => {
            _ = map.put(allocator, .{ .key = args[0], .value = args[1] }, ctx) catch |err| return err;
            return args[1];
        },
        .@"[]" => return if (map.get(probe, ctx) catch |err| return err) |pair| pair.value else .{ .nil = {} },
        .fetch => {
            if (map.get(probe, ctx) catch |err| return err) |pair| return pair.value;
            if (args.len == 2) return args[1];
            if (block) |b| return try invokeClosureValues(b, &.{args[0]}, allocator, writer);
            var shown: std.Io.Writer.Allocating = .init(allocator);
            writeInspectValue(&shown.writer, args[0], allocator) catch return error.OutOfMemory;
            return raiseNamed(env, allocator, "KeyError", std.fmt.allocPrint(allocator, "key not found: {s}", .{shown.written()}) catch return error.OutOfMemory, null);
        },
        .delete => return if (map.remove(probe, ctx) catch |err| return err) |pair| pair.value else .{ .nil = {} },
        .@"key?", .@"has_key?", .@"include?", .@"member?" => {
            if (items.len > 0 and !comparable(items[0].key, args[0])) return .{ .boolean = false };
            return .{ .boolean = (map.find(probe, ctx) catch |err| return err).found };
        },
        .size, .length, .count => return .{ .integer = @intCast(items.len) },
        .@"empty?" => return .{ .boolean = items.len == 0 },
        .keys, .values => {
            const list = array.create(allocator) catch return error.OutOfMemory;
            list.ensureTotalCapacity(allocator, items.len) catch return error.OutOfMemory;
            for (items) |pair| list.appendAssumeCapacity(if (method == .keys) pair.key else pair.value);
            return .{ .array = list };
        },
        .first => return if (items.len == 0) .{ .nil = {} } else try pairArray(allocator, items[0].key, items[0].value),
        .last => return if (items.len == 0) .{ .nil = {} } else try pairArray(allocator, items[items.len - 1].key, items[items.len - 1].value),
        .min_key => return if (items.len == 0) .{ .nil = {} } else items[0].key,
        .max_key => return if (items.len == 0) .{ .nil = {} } else items[items.len - 1].key,
        .floor, .ceil => {
            const found = (if (method == .floor) map.floor(probe, ctx) else map.ceil(probe, ctx)) catch |err| return err;
            return if (found) |pair| try pairArray(allocator, pair.key, pair.value) else .{ .nil = {} };
        },
        .between, .to_a => {
            const slice = if (method == .between)
                map.range(probe, .{ .key = args[1], .value = .{ .nil = {} } }, ctx) catch |err| return err
            else
                items;
            const list = array.create(allocator) catch return error.OutOfMemory;
            list.ensureTotalCapacity(allocator, slice.len) catch return error.OutOfMemory;
            for (slice) |pair| list.appendAssumeCapacity(try pairArray(allocator, pair.key, pair.value));
            return .{ .array = list };
        },
        .each, .each_pair => {
            const b = block orelse return error.NoBlockGiven;
            const snapshot = allocator.dupe(Collection.Pair, items) catch return error.OutOfMemory;
            defer allocator.free(snapshot);
            for (snapshot) |pair| _ = try invokeClosureValues(b, &.{ pair.key, pair.value }, allocator, writer);
            return .{ .object = object };
        },
        .to_h => {
            const table = hash.create(allocator) catch return error.OutOfMemory;
            for (items) |pair| _ = hash.set(table, allocator, pair.key, pair.value) catch |err| return mapHashError(err);
            return .{ .hash = table };
        },
        .clear => {
            map.clear();
            return .{ .object = object };
        },
        .inspect, .to_s => return try collectionString(object, allocator),
    }
}

const LruMethod = enum { @"[]", get, @"[]=", set, store, fetch, getset, peek, @"key?", @"has_key?", @"include?", delete, size, length, count, capacity, max_size, @"capacity=", @"max_size=", resize, @"empty?", keys, values, to_a, each, clear, inspect, to_s };

fn lruCall(object: *value.Object, cache: *collections.LruCache(Collection.Pair), method_name: []const u8, args: []const Value, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(LruMethod, method_name) orelse return null;
    switch (method) {
        .@"[]=", .set, .store => try expectArity(args, 2, 2),
        .fetch => try expectArity(args, 1, 2),
        .@"[]", .get, .getset, .peek, .@"key?", .@"has_key?", .@"include?", .delete, .@"capacity=", .@"max_size=", .resize => try expectArity(args, 1, 1),
        else => try expectArity(args, 0, 0),
    }
    const key: ?[]const u8 = switch (method) {
        .@"[]", .get, .@"[]=", .set, .store, .fetch, .getset, .peek, .@"key?", .@"has_key?", .@"include?", .delete => hash.encodeKey(allocator, args[0]) catch |err| return mapHashError(err),
        else => null,
    };
    defer if (key) |k| allocator.free(k);
    switch (method) {
        .@"[]=", .set, .store => {
            _ = cache.put(allocator, key.?, .{ .key = args[0], .value = args[1] }) catch return error.OutOfMemory;
            return args[1];
        },
        .@"[]", .get => return if (cache.get(key.?)) |pair| pair.value else .{ .nil = {} },
        .peek => return if (cache.peek(key.?)) |pair| pair.value else .{ .nil = {} },
        .fetch => {
            // Like `Hash#fetch`: a miss falls back to the default or block
            // without storing it.
            if (cache.get(key.?)) |pair| return pair.value;
            if (args.len == 2) return args[1];
            if (block) |b| return try invokeClosureValues(b, &.{args[0]}, allocator, writer);
            var shown: std.Io.Writer.Allocating = .init(allocator);
            writeInspectValue(&shown.writer, args[0], allocator) catch return error.OutOfMemory;
            return raiseNamed(env, allocator, "KeyError", std.fmt.allocPrint(allocator, "key not found: {s}", .{shown.written()}) catch return error.OutOfMemory, null);
        },
        .getset => {
            // A miss stores (and returns) the block's value.
            if (cache.get(key.?)) |pair| return pair.value;
            const b = block orelse return error.NoBlockGiven;
            const computed = try invokeClosureValues(b, &.{args[0]}, allocator, writer);
            _ = cache.put(allocator, key.?, .{ .key = args[0], .value = computed }) catch return error.OutOfMemory;
            return computed;
        },
        .@"key?", .@"has_key?", .@"include?" => return .{ .boolean = cache.peek(key.?) != null },
        .delete => return if (cache.remove(allocator, key.?)) |pair| pair.value else .{ .nil = {} },
        .size, .length, .count => return .{ .integer = @intCast(cache.len()) },
        .capacity, .max_size => return .{ .integer = @intCast(cache.capacity) },
        .@"capacity=", .@"max_size=", .resize => {
            cache.resize(allocator, try positiveCapacity(env, allocator, args[0]));
            return if (method == .resize) .{ .object = object } else args[0];
        },
        .@"empty?" => return .{ .boolean = cache.len() == 0 },
        .keys, .values, .to_a => {
            // Most recently used first.
            const list = array.create(allocator) catch return error.OutOfMemory;
            list.ensureTotalCapacity(allocator, cache.len()) catch return error.OutOfMemory;
            var it = cache.iterator();
            while (it.next()) |entry| list.appendAssumeCapacity(switch (method) {
                .keys => entry.value.key,
                .values => entry.value.value,
                else => try pairArray(allocator, entry.value.key, entry.value.value),
            });
            return .{ .array = list };
        },
        .each => {
            const b = block orelse return error.NoBlockGiven;
            const snapshot = allocator.alloc(Collection.Pair, cache.len()) catch return error.OutOfMemory;
            defer allocator.free(snapshot);
            var it = cache.iterator();
            for (snapshot) |*slot| slot.* = it.next().?.value;
            for (snapshot) |pair| _ = try invokeClosureValues(b, &.{ pair.key, pair.value }, allocator, writer);
            return .{ .object = object };
        },
        .clear => {
            cache.clear(allocator);
            return .{ .object = object };
        },
        .inspect, .to_s => return try collectionString(object, allocator),
    }
}

const TrieMethod = enum { insert, add, push, @"<<", @"[]=", @"[]", get, @"include?", @"key?", @"member?", @"start_with?", @"prefix?", with_prefix, words_with_prefix, keys_with_prefix, count_prefix, longest_prefix, delete, size, length, count, @"empty?", words, keys, to_a, values, to_h, each, clear, inspect, to_s };

fn trieCall(object: *value.Object, trie: *collections.Trie(Value), method_name: []const u8, args: []const Value, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    _ = env;
    const method = std.meta.stringToEnum(TrieMethod, method_name) orelse return null;
    switch (method) {
        .insert, .add => try expectArity(args, 1, 2),
        .@"[]=" => try expectArity(args, 2, 2),
        .push => try expectArity(args, 1, null),
        .@"<<", .@"[]", .get, .@"include?", .@"key?", .@"member?", .@"start_with?", .@"prefix?", .count_prefix, .longest_prefix, .delete => try expectArity(args, 1, 1),
        .with_prefix, .words_with_prefix, .keys_with_prefix => try expectArity(args, 0, 1),
        else => try expectArity(args, 0, 0),
    }
    switch (method) {
        .insert, .add, .@"[]=" => {
            // `insert(word, value = true)`; `trie[word] = value`.
            const val: Value = if (args.len == 2) args[1] else .{ .boolean = true };
            _ = trie.put(allocator, try trieKeyArg(args[0]), val) catch return error.OutOfMemory;
            return if (method == .@"[]=") val else .{ .object = object };
        },
        .push, .@"<<" => {
            for (args) |word| _ = trie.put(allocator, try trieKeyArg(word), .{ .boolean = true }) catch return error.OutOfMemory;
            return .{ .object = object };
        },
        .@"[]", .get => return trie.get(try trieKeyArg(args[0])) orelse .{ .nil = {} },
        .@"include?", .@"key?", .@"member?" => return .{ .boolean = trie.get(try trieKeyArg(args[0])) != null },
        .@"start_with?", .@"prefix?" => return .{ .boolean = trie.hasPrefix(try trieKeyArg(args[0])) },
        .count_prefix => return .{ .integer = @intCast(trie.countPrefix(try trieKeyArg(args[0]))) },
        .longest_prefix => {
            const text = try trieKeyArg(args[0]);
            const len = trie.longestPrefix(text) orelse return .{ .nil = {} };
            return .{ .string = allocator.dupe(u8, text[0..len]) catch return error.OutOfMemory };
        },
        .delete => return trie.remove(allocator, try trieKeyArg(args[0])) orelse .{ .nil = {} },
        .size, .length, .count => return .{ .integer = @intCast(trie.len()) },
        .@"empty?" => return .{ .boolean = trie.len() == 0 },
        .with_prefix, .words_with_prefix, .keys_with_prefix, .words, .keys, .to_a, .values, .to_h, .each => {
            // In lexicographic (byte) order.
            const prefix = if (args.len == 1) try trieKeyArg(args[0]) else "";
            const entries = trie.collect(allocator, prefix) catch return error.OutOfMemory;
            defer allocator.free(entries);
            // Keys that don't become Strings are freed again.
            defer if (method == .values or method == .to_h) for (entries) |entry| allocator.free(entry.key);
            switch (method) {
                .to_h => {
                    const table = hash.create(allocator) catch return error.OutOfMemory;
                    for (entries) |entry| _ = hash.set(table, allocator, .{ .string = entry.key }, entry.value) catch |err| return mapHashError(err);
                    return .{ .hash = table };
                },
                .each => {
                    const b = block orelse return error.NoBlockGiven;
                    for (entries) |entry| _ = try invokeClosureValues(b, &.{ .{ .string = entry.key }, entry.value }, allocator, writer);
                    return .{ .object = object };
                },
                else => {
                    const list = array.create(allocator) catch return error.OutOfMemory;
                    list.ensureTotalCapacity(allocator, entries.len) catch return error.OutOfMemory;
                    for (entries) |entry| list.appendAssumeCapacity(if (method == .values) entry.value else .{ .string = entry.key });
                    return .{ .array = list };
                },
            }
        },
        .clear => {
            trie.clear(allocator);
            return .{ .object = object };
        },
        .inspect, .to_s => return try collectionString(object, allocator),
    }
}

fn evalRange(n: *ast.RangeNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const start = try eval(n.start, env, allocator, writer);
    const finish = try eval(n.end, env, allocator, writer);
    if (start != .integer) return error.TypeMismatch;
    const end: ?i64 = switch (finish) {
        .integer => |v| v,
        .float => |v| if (std.math.isInf(v) and v > 0) null else return error.TypeMismatch,
        else => return error.TypeMismatch,
    };
    const object = try specialObject(env.root(), allocator, "Range");
    object.native_range = .{ .start = start.integer, .end = end, .inclusive = n.inclusive };
    return .{ .object = object };
}

fn enumerableSource(v: Value) bool {
    return switch (v) {
        .array => true,
        .object => |o| o.native_range != null or o.native_lazy != null,
        else => false,
    };
}

fn makeLazy(env: *Environment, allocator: std.mem.Allocator, stage: value.Lazy) EvalError!Value {
    const object = try specialObject(env.root(), allocator, "Enumerator::Lazy");
    const lazy = allocator.create(value.Lazy) catch return error.OutOfMemory;
    lazy.* = stage;
    object.native_lazy = lazy;
    return .{ .object = object };
}

const LazyCursor = struct {
    source: Value,
    parent: ?*LazyCursor = null,
    zip: []const *LazyCursor = &.{},
    index: usize = 0,
    emitted: usize = 0,
    flat_items: ?*value.Array = null,
    flat_index: usize = 0,
};

fn newCursor(source: Value, allocator: std.mem.Allocator) EvalError!*LazyCursor {
    const cursor = allocator.create(LazyCursor) catch return error.OutOfMemory;
    cursor.* = .{ .source = source };
    if (source == .object) {
        if (source.object.native_lazy) |stage| {
            cursor.parent = try newCursor(stage.source, allocator);
            if (stage.operation == .zip) {
                if (stage.zip_sources.len > 0) {
                    const others = allocator.alloc(*LazyCursor, stage.zip_sources.len) catch return error.OutOfMemory;
                    for (stage.zip_sources, 0..) |other, i| others[i] = try newCursor(other, allocator);
                    cursor.zip = others;
                }
            }
        }
    }
    return cursor;
}

fn freeCursor(cursor: *LazyCursor, allocator: std.mem.Allocator) void {
    if (cursor.parent) |parent| freeCursor(parent, allocator);
    for (cursor.zip) |other| freeCursor(other, allocator);
    if (cursor.zip.len > 0) allocator.free(cursor.zip);
    allocator.destroy(cursor);
}

fn cursorNext(cursor: *LazyCursor, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    switch (cursor.source) {
        .array => |items| {
            if (cursor.index >= items.items.len) return null;
            defer cursor.index += 1;
            return items.items[cursor.index];
        },
        .object => |object| {
            if (object.native_range) |range| {
                const offset = std.math.cast(i64, cursor.index) orelse return null;
                const current = std.math.add(i64, range.start, offset) catch return null;
                if (range.end) |end| {
                    if (current > end or (!range.inclusive and current == end)) return null;
                }
                cursor.index += 1;
                return .{ .integer = current };
            }
            const stage = object.native_lazy orelse return error.TypeMismatch;
            const parent = cursor.parent.?;
            switch (stage.operation) {
                .source => return cursorNext(parent, allocator, writer),
                .map => {
                    const item = (try cursorNext(parent, allocator, writer)) orelse return null;
                    return try invokeClosureValues(&stage.block.?, &.{item}, allocator, writer);
                },
                .select, .reject => {
                    while (try cursorNext(parent, allocator, writer)) |item| {
                        const matched = (try invokeClosureValues(&stage.block.?, &.{item}, allocator, writer)).isTruthy();
                        if (matched == (stage.operation == .select)) return item;
                    }
                    return null;
                },
                .flat_map => {
                    while (true) {
                        if (cursor.flat_items) |items| {
                            if (cursor.flat_index < items.items.len) {
                                defer cursor.flat_index += 1;
                                return items.items[cursor.flat_index];
                            }
                            cursor.flat_items = null;
                        }
                        const item = (try cursorNext(parent, allocator, writer)) orelse return null;
                        const mapped = try invokeClosureValues(&stage.block.?, &.{item}, allocator, writer);
                        if (mapped == .array) {
                            cursor.flat_items = mapped.array;
                            cursor.flat_index = 0;
                        } else return mapped;
                    }
                },
                .take => {
                    if (cursor.emitted >= stage.count) return null;
                    const item = (try cursorNext(parent, allocator, writer)) orelse return null;
                    cursor.emitted += 1;
                    return item;
                },
                .drop => {
                    while (cursor.index < stage.count) : (cursor.index += 1) {
                        if ((try cursorNext(parent, allocator, writer)) == null) return null;
                    }
                    return cursorNext(parent, allocator, writer);
                },
                .zip => {
                    const item = (try cursorNext(parent, allocator, writer)) orelse return null;
                    const tuple = array.create(allocator) catch return error.OutOfMemory;
                    tuple.append(allocator, item) catch return error.OutOfMemory;
                    for (cursor.zip) |other| {
                        tuple.append(allocator, (try cursorNext(other, allocator, writer)) orelse .{ .nil = {} }) catch return error.OutOfMemory;
                    }
                    return .{ .array = tuple };
                },
            }
        },
        else => return error.TypeMismatch,
    }
}

fn evalEnumerableCall(receiver: Value, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (!enumerableSource(receiver)) return null;
    const is_lazy = receiver == .object and receiver.object.native_lazy != null;
    if (std.mem.eql(u8, n.method, "lazy")) {
        if (n.args.len != 0) return error.ArgumentError;
        return if (is_lazy) receiver else try makeLazy(env, allocator, .{ .source = receiver });
    }
    if (!is_lazy) return null;
    const method = n.method;
    var operation: ?value.Lazy.Operation = null;
    if (std.mem.eql(u8, method, "map") or std.mem.eql(u8, method, "collect")) operation = .map;
    if (std.mem.eql(u8, method, "select") or std.mem.eql(u8, method, "filter")) operation = .select;
    if (std.mem.eql(u8, method, "reject")) operation = .reject;
    if (std.mem.eql(u8, method, "flat_map") or std.mem.eql(u8, method, "collect_concat")) operation = .flat_map;
    if (std.mem.eql(u8, method, "take")) operation = .take;
    if (std.mem.eql(u8, method, "drop")) operation = .drop;
    if (std.mem.eql(u8, method, "zip")) operation = .zip;
    if (operation) |op| {
        var stage: value.Lazy = .{ .source = receiver, .operation = op };
        switch (op) {
            .map, .select, .reject, .flat_map => {
                if (n.args.len != 0) return error.ArgumentError;
                stage.block = (block orelse return error.NoBlockGiven).*;
            },
            .take, .drop => {
                if (n.args.len != 1) return error.ArgumentError;
                const count = try evalInt(n.args[0], env, allocator, writer);
                if (count < 0) return error.ArgumentError;
                stage.count = @intCast(count);
            },
            .zip => {
                if (n.args.len > 0) {
                    const sources = allocator.alloc(Value, n.args.len) catch return error.OutOfMemory;
                    for (n.args, 0..) |arg, i| {
                        sources[i] = try eval(arg, env, allocator, writer);
                        if (!enumerableSource(sources[i])) return error.TypeMismatch;
                    }
                    stage.zip_sources = sources;
                }
            },
            .source => unreachable,
        }
        return try makeLazy(env, allocator, stage);
    }
    if (std.mem.eql(u8, method, "first") or std.mem.eql(u8, method, "force") or std.mem.eql(u8, method, "to_a") or std.mem.eql(u8, method, "entries") or std.mem.eql(u8, method, "each")) {
        const first = std.mem.eql(u8, method, "first");
        const each = std.mem.eql(u8, method, "each");
        if ((!first and n.args.len != 0) or (first and n.args.len > 1)) return error.ArgumentError;
        var limit: ?usize = null;
        if (first) {
            if (n.args.len == 0) limit = 1 else {
                const count = try evalInt(n.args[0], env, allocator, writer);
                if (count < 0) return error.ArgumentError;
                limit = @intCast(count);
            }
        }
        if (each and block == null) return receiver;
        const cursor = try newCursor(receiver, allocator);
        defer freeCursor(cursor, allocator);
        const result = array.create(allocator) catch return error.OutOfMemory;
        while (limit == null or result.items.len < limit.?) {
            const item = (try cursorNext(cursor, allocator, writer)) orelse break;
            if (each) {
                _ = try invokeClosureValues(block.?, &.{item}, allocator, writer);
            } else result.append(allocator, item) catch return error.OutOfMemory;
        }
        if (each) return receiver;
        if (first and n.args.len == 0) return if (result.items.len == 0) .{ .nil = {} } else result.items[0];
        return .{ .array = result };
    }
    return null;
}

/// `Class` introspection special forms (`allocate`, `superclass`,
/// `ancestors`, `instance_method`, `instance_methods`, `method_defined?`) —
/// alongside `new`/`include`/`attr_*` in `evalReceiverCall`'s `.class`
/// branch, since (unlike the universal `Object` methods) these only make
/// sense on a class receiver. Returns `null` when `n.method` doesn't name one
/// of them.
fn evalClassIntrospection(class_obj: *value.Class, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const m = n.method;
    if (std.mem.eql(u8, m, "name")) {
        if (n.args.len != 0) return error.ArgumentError;
        return .{ .string = class_obj.name };
    }
    if (std.mem.eql(u8, m, "allocate")) {
        return .{ .object = try allocateInstance(class_obj, env, allocator) };
    }
    if (std.mem.eql(u8, m, "superclass")) {
        return if (class_obj.superclass) |sup| .{ .class = sup } else .{ .nil = {} };
    }
    if (std.mem.eql(u8, m, "ancestors")) {
        const list = array.create(allocator) catch return error.OutOfMemory;
        collectAncestors(class_obj, list, allocator) catch return error.OutOfMemory;
        return .{ .array = list };
    }
    if (std.mem.eql(u8, m, "instance_method")) {
        if (n.args.len != 1) return error.ArgumentError;
        const name = switch (try eval(n.args[0], env, allocator, writer)) {
            .string => |s| s,
            .symbol => |s| s,
            else => return error.TypeMismatch,
        };
        const func = findMethod(class_obj, name) orelse return error.UnknownMethod;
        const mo = allocator.create(value.MethodObject) catch return error.OutOfMemory;
        mo.* = .{ .func = func, .owner = class_obj, .receiver = null };
        return .{ .method = mo };
    }
    if (std.mem.eql(u8, m, "instance_methods")) {
        return .{ .array = try instanceMethodNames(class_obj, allocator) };
    }
    if (std.mem.eql(u8, m, "method_defined?")) {
        if (n.args.len != 1) return error.ArgumentError;
        const name = switch (try eval(n.args[0], env, allocator, writer)) {
            .string => |s| s,
            .symbol => |s| s,
            else => return error.TypeMismatch,
        };
        return .{ .boolean = findMethod(class_obj, name) != null or isObjectMethodName(name) };
    }
    return null;
}

/// Collect `class_obj`'s ancestors in method-resolution order (self, then
/// `included_modules` in reverse-append order, then `superclass`,
/// recursively — matching `findMethod`'s traversal), skipping a class
/// already present (diamond re-inclusion).
fn collectAncestors(class_obj: *value.Class, list: *value.Array, allocator: std.mem.Allocator) !void {
    for (list.items) |item| if (item.class == class_obj) return;
    try list.append(allocator, .{ .class = class_obj });
    var i = class_obj.included_modules.items.len;
    while (i > 0) {
        i -= 1;
        try collectAncestors(class_obj.included_modules.items[i], list, allocator);
    }
    if (class_obj.superclass) |sup| try collectAncestors(sup, list, allocator);
}

/// Look up `name` using single-inheritance method resolution order: the
/// receiver's class first, followed by each superclass up to the root.
/// Whether `class_obj` and everything it inherits or includes was defined by
/// the program, apart from the implicit `Object` superclass: no builtin
/// ancestor, FFI binding, or native extension can give its instances special
/// behavior, so `evalReceiverCall` may skip the builtin handlers for them.
fn isPlainUserClass(env: *Environment, class_obj: *value.Class) bool {
    if (env.root().native_extensions.items.len != 0) return false;
    var current: ?*value.Class = class_obj;
    while (current) |cls| : (current = cls.superclass) {
        if (cls.native_ffi != null) return false;
        if (cls.is_builtin) {
            if (cls.superclass == null and std.mem.eql(u8, cls.name, "Object")) return true;
            return false;
        }
        for (cls.included_modules.items) |module| if (module.is_builtin or module.native_ffi != null) return false;
    }
    return true;
}

fn hasNativePayload(obj: *value.Object) bool {
    return obj.native_ffi != null or obj.native_range != null or obj.native_lazy != null or
        obj.native_collection != null or obj.native_match_data != null or obj.native_thread != null or
        obj.native_actor != null or obj.native_mutex != null or obj.native_sync != null or obj.native_fiber != null;
}

fn findMethod(class_obj: *value.Class, name: []const u8) ?*value.UserFunction {
    if (class_obj.methods.get(name)) |func| return func;
    var i = class_obj.included_modules.items.len;
    while (i > 0) {
        i -= 1;
        if (findMethod(class_obj.included_modules.items[i], name)) |func| return func;
    }
    return if (class_obj.superclass) |superclass| findMethod(superclass, name) else null;
}

fn findMethodAfter(class_obj: *value.Class, owner: *value.Class, name: []const u8) ?*value.UserFunction {
    var found_owner = false;
    return findMethodAfterWalk(class_obj, owner, name, &found_owner);
}

fn findMethodAfterWalk(current: *value.Class, owner: *value.Class, name: []const u8, found_owner: *bool) ?*value.UserFunction {
    if (found_owner.*) {
        if (current.methods.get(name)) |func| return func;
    } else if (current == owner) found_owner.* = true;
    var i = current.included_modules.items.len;
    while (i > 0) {
        i -= 1;
        if (findMethodAfterWalk(current.included_modules.items[i], owner, name, found_owner)) |func| return func;
    }
    if (current.superclass) |superclass| return findMethodAfterWalk(superclass, owner, name, found_owner);
    return null;
}

fn evalInclude(target: *value.Class, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    for (n.args) |arg_node| {
        const included = switch (try eval(arg_node, env, allocator, writer)) {
            .class => |candidate| if (candidate.is_module) candidate else return error.TypeMismatch,
            else => return error.TypeMismatch,
        };
        if (included == target or containsModule(included, target)) return error.ArgumentError;
        for (target.included_modules.items) |existing| {
            if (existing == included) break;
        } else target.included_modules.append(allocator, included) catch return error.OutOfMemory;
    }
    return .{ .nil = {} };
}

fn containsModule(container: *value.Class, sought: *value.Class) bool {
    for (container.included_modules.items) |included| {
        if (included == sought or containsModule(included, sought)) return true;
    }
    return false;
}

//------------------------------------------------------------------------------
// Object base class (issue #13 part 2): universal methods available on every
// value — `class`, `singleton_class`, `nil?`, `is_a?`/`kind_of?`/
// `instance_of?`, `tap`/`then`/`yield_self`, `dup`/`clone`/`freeze`/
// `frozen?`, `methods`/`singleton_methods`/`instance_variables`, `send`/
// `__send__`/`public_send`/`respond_to?`. Checked in `evalReceiverCall` as a
// fallback after each receiver type's own native/user method lookup fails,
// so a real method of the same name always wins (matching Ruby, where these
// can be overridden). VM (`vm.zig`) parity beyond its pre-existing
// `instance_variable_get` special case is left for a follow-up ticket, since
// `vm.zig`'s dispatch is entirely separate from this file's.
//------------------------------------------------------------------------------

const object_method_names: []const []const u8 = &.{
    "class",              "singleton_class", "nil?",
    "is_a?",              "kind_of?",        "instance_of?",
    "tap",                "then",            "yield_self",
    "dup",                "clone",           "freeze",
    "frozen?",            "methods",         "singleton_methods",
    "instance_variables", "send",            "__send__",
    "public_send",        "respond_to?",     "method",
};

fn isObjectMethodName(name: []const u8) bool {
    for (object_method_names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

/// Dispatch table for the 20 universal Object methods. Returns `null` when
/// `n.method` doesn't name one of them, so callers fall through to
/// `error.UnknownMethod`.
fn evalObjectBuiltin(receiver: Value, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const m = n.method;
    if (receiver == .object and std.mem.eql(u8, receiver.object.class.name, "Thread::Backtrace::Location")) {
        if (n.args.len != 0) return error.ArgumentError;
        const key: ?[]const u8 = if (std.mem.eql(u8, m, "path") or std.mem.eql(u8, m, "absolute_path")) "@path" else if (std.mem.eql(u8, m, "lineno")) "@lineno" else if (std.mem.eql(u8, m, "label") or std.mem.eql(u8, m, "base_label")) "@label" else if (std.mem.eql(u8, m, "to_s")) "@to_s" else null;
        if (key) |k| return receiver.object.ivars.get(k);
    }
    if (receiver == .object and classInherits(receiver.object.class, try getBuiltinClass(env.root(), allocator, "Exception"))) {
        if (std.mem.eql(u8, m, "message") or std.mem.eql(u8, m, "to_s")) {
            if (n.args.len != 0) return error.ArgumentError;
            return receiver.object.ivars.get("@message") orelse Value{ .string = receiver.object.class.name };
        }
        if (std.mem.eql(u8, m, "backtrace")) {
            if (n.args.len != 0) return error.ArgumentError;
            return receiver.object.ivars.get("@backtrace") orelse Value{ .nil = {} };
        }
    }
    if (std.mem.eql(u8, m, "send") or std.mem.eql(u8, m, "__send__") or std.mem.eql(u8, m, "public_send")) {
        return try evalSend(receiver, n, env, allocator, writer);
    }
    if (std.mem.eql(u8, m, "class")) return try evalClassOf(receiver, env, allocator);
    if (std.mem.eql(u8, m, "singleton_class")) return try evalSingletonClass(receiver, env, allocator);
    if (std.mem.eql(u8, m, "nil?")) return .{ .boolean = switch (receiver) {
        .nil => true,
        else => false,
    } };
    if (std.mem.eql(u8, m, "is_a?") or std.mem.eql(u8, m, "kind_of?")) return try evalIsA(receiver, n, env, allocator, writer);
    if (std.mem.eql(u8, m, "instance_of?")) return try evalInstanceOf(receiver, n, env, allocator, writer);
    if (std.mem.eql(u8, m, "tap")) return try evalTap(receiver, n, env, allocator, writer);
    if (std.mem.eql(u8, m, "then") or std.mem.eql(u8, m, "yield_self")) return try evalThen(receiver, n, env, allocator, writer);
    if (std.mem.eql(u8, m, "dup")) return try evalDup(receiver, env, allocator, false);
    if (std.mem.eql(u8, m, "clone")) return try evalDup(receiver, env, allocator, true);
    if (std.mem.eql(u8, m, "freeze")) return try evalFreeze(receiver, env, allocator);
    if (std.mem.eql(u8, m, "frozen?")) return .{ .boolean = isFrozen(receiver, env) };
    if (std.mem.eql(u8, m, "equal?")) {
        if (n.args.len != 1) return error.ArgumentError;
        return .{ .boolean = valuesIdentical(receiver, try eval(n.args[0], env, allocator, writer)) };
    }
    if (std.mem.eql(u8, m, "methods")) return try evalMethodsList(receiver, allocator);
    if (std.mem.eql(u8, m, "singleton_methods")) return try evalSingletonMethodsList(receiver, allocator);
    if (std.mem.eql(u8, m, "instance_variables")) return try evalInstanceVariablesList(receiver, allocator);
    if (std.mem.eql(u8, m, "respond_to?")) return try evalRespondTo(receiver, n, env, allocator, writer);
    if (std.mem.eql(u8, m, "method")) return try evalMethodOf(receiver, n, env, allocator, writer);
    if (std.mem.eql(u8, m, "to_json")) return try evalToJson(receiver, n, env, allocator, writer);
    return null;
}

/// `Object#equal?`: identity, not `==`. Heap values are the same object when
/// they share a pointer; a String is the same object only when it is the
/// same slice; immediates (Integer, Float, Symbol, true/false/nil) by value.
fn valuesIdentical(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .integer => |x| x == b.integer,
        .float => |x| x == b.float,
        .boolean => |x| x == b.boolean,
        .nil => true,
        .symbol => |x| std.mem.eql(u8, x, b.symbol),
        .string => |x| x.ptr == b.string.ptr and x.len == b.string.len,
        .big_integer => |x| x == b.big_integer,
        .array => |x| x == b.array,
        .hash => |x| x == b.hash,
        .object => |x| x == b.object,
        .class => |x| x == b.class,
        .function => |x| x == b.function,
        .closure => |x| x == b.closure,
        .method => |x| x == b.method,
        .binding => |x| x == b.binding,
        .builtin => std.meta.eql(a.builtin, b.builtin),
    };
}

/// `Object#method(:name)`: a bound `Method` wrapping the receiver's instance
/// method (`.object`) or the class's singleton method (`.class`, e.g.
/// `SomeClass.method(:some_class_method)`). Native Array/Hash/String methods
/// and operators aren't backed by a `UserFunction`, so they can't be wrapped
/// this way — `method` on any other receiver is an `UnknownMethod`.
fn evalMethodOf(receiver: Value, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len != 1) return error.ArgumentError;
    const name = switch (try eval(n.args[0], env, allocator, writer)) {
        .string => |s| s,
        .symbol => |s| s,
        else => return error.TypeMismatch,
    };
    const found = switch (receiver) {
        .object => |o| .{ findMethod(o.class, name), o.class },
        .class => |c| .{ findSingletonMethod(c, name), c },
        else => return error.UnknownMethod,
    };
    const func = found[0] orelse return error.UnknownMethod;
    const mo = allocator.create(value.MethodObject) catch return error.OutOfMemory;
    mo.* = .{ .func = func, .owner = found[1], .receiver = receiver };
    return .{ .method = mo };
}

/// Dispatch a method call on a `Method`/`UnboundMethod` value (`m.receiver ==
/// null` for the latter): `call`, `unbind`, `bind`, `name`, `owner`,
/// `receiver`. Returns `error.UnknownMethod` for anything else, so
/// `evalReceiverCall` falls back to `evalObjectBuiltin` (letting `.class`/
/// `.is_a?`/etc. still work on a Method value).
fn evalMethodObjectCall(m: *value.MethodObject, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (std.mem.eql(u8, n.method, "call")) {
        const bound_receiver = m.receiver orelse return error.TypeMismatch;
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        return invokeFunctionValues(m.func, args, block, bound_receiver, env, allocator, writer);
    }
    if (std.mem.eql(u8, n.method, "unbind")) {
        const mo = allocator.create(value.MethodObject) catch return error.OutOfMemory;
        mo.* = .{ .func = m.func, .owner = m.owner, .receiver = null };
        return .{ .method = mo };
    }
    if (std.mem.eql(u8, n.method, "bind")) {
        if (n.args.len != 1) return error.ArgumentError;
        const obj = switch (try eval(n.args[0], env, allocator, writer)) {
            .object => |o| o,
            else => return error.TypeMismatch,
        };
        if (!classIsA(obj.class, m.owner)) return error.TypeMismatch;
        const mo = allocator.create(value.MethodObject) catch return error.OutOfMemory;
        mo.* = .{ .func = m.func, .owner = m.owner, .receiver = .{ .object = obj } };
        return .{ .method = mo };
    }
    if (std.mem.eql(u8, n.method, "name")) return .{ .symbol = m.func.name };
    if (std.mem.eql(u8, n.method, "owner")) return .{ .class = m.owner };
    if (std.mem.eql(u8, n.method, "receiver")) return m.receiver orelse error.TypeMismatch;
    return error.UnknownMethod;
}

/// `Kernel#binding`: captures the current scope into a new `Binding` value.
/// A `Binding` is meant to escape its capturing call (returned, stored, used
/// later) — but a method call's `Environment` (`invokeFunctionValues`'s
/// `call_env`) lives on that call's stack frame and is destroyed the moment
/// the call returns, so capturing a live pointer to it would dangle the
/// instant `binding`'s enclosing method returns. Instead this snapshots the
/// local variable names/values and `self` into a fresh, heap-allocated
/// `Environment` that outlives the call — a deliberate simplification
/// (mutations to locals after the snapshot aren't reflected back).
fn evalKernelBinding(env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    const snapshot = allocator.create(Environment) catch return error.OutOfMemory;
    snapshot.* = Environment.init(allocator, env.root());
    var it = env.vars.iterator();
    while (it.next()) |entry| snapshot.set(entry.key_ptr.*, entry.value_ptr.*) catch return error.OutOfMemory;
    snapshot.current_self = env.findSelf();
    snapshot.source_parser = env.root().source_parser;
    snapshot.script_path = env.root().script_path;
    snapshot.active_path = env.root().active_path;
    snapshot.debugger_hook = env.root().debugger_hook;

    const b = allocator.create(value.BindingObject) catch return error.OutOfMemory;
    b.* = .{ .env = @ptrCast(snapshot) };
    return .{ .binding = b };
}

/// Dispatch a method call on a `Binding` value: `local_variables` (the names
/// defined directly in the captured scope — not the full lexical parent
/// chain, since method-call scopes are parented on the root rather than the
/// caller's scope, so walking it would leak unrelated top-level variables
/// into a binding captured inside a method; a deliberate simplification) and
/// `receiver` (`self` at the point `binding` was called). Returns
/// `error.UnknownMethod` for anything else, falling back to
/// `evalObjectBuiltin`.
fn evalBindingCall(b: *value.BindingObject, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const captured: *Environment = @ptrCast(@alignCast(b.env));
    if (std.mem.eql(u8, n.method, "local_variables")) {
        const list = array.create(allocator) catch return error.OutOfMemory;
        var it = captured.vars.keyIterator();
        while (it.next()) |k| list.append(allocator, .{ .symbol = k.* }) catch return error.OutOfMemory;
        return .{ .array = list };
    }
    if (std.mem.eql(u8, n.method, "receiver")) return captured.findSelf() orelse .{ .nil = {} };
    if (std.mem.eql(u8, n.method, "eval")) {
        if (n.args.len != 1) return error.ArgumentError;
        const source = try eval(n.args[0], env, allocator, writer);
        if (source != .string) return error.TypeMismatch;
        return evalBindingSource(b, source.string, allocator, writer);
    }
    if (std.mem.eql(u8, n.method, "irb")) {
        if (n.args.len != 0) return error.ArgumentError;
        if (captured.debugger_hook) |hook| hook(b, writer);
        return .{ .binding = b };
    }
    return error.UnknownMethod;
}

/// Evaluate a line in a captured scope; embedders can use this to build a
/// debugger UI without importing the parser into the evaluator's module.
pub fn evalBindingSource(b: *value.BindingObject, source: []const u8, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const captured: *Environment = @ptrCast(@alignCast(b.env));
    const parser = captured.root().source_parser orelse return error.UnsupportedNode;
    const parsed = switch (parser(allocator, "(irb)", source) catch return error.OutOfMemory) {
        .parsed => |unit| unit,
        .syntax_error => |message| return raiseNamed(captured, allocator, "SyntaxError", message, null),
    };
    captured.parsed_sources.append(allocator, parsed) catch {
        parsed.release(parsed.context);
        return error.OutOfMemory;
    };
    const old_path = captured.active_path;
    captured.active_path = "(irb)";
    defer captured.active_path = old_path;
    return eval(parsed.root, captured, allocator, writer);
}

/// The command-line debugger's small line-oriented REPL. A hook remains
/// optional so tests and embedders can supply their own debugger UI.
pub fn debuggerRepl(b: *value.BindingObject, writer: *std.Io.Writer) void {
    const captured: *Environment = @ptrCast(@alignCast(b.env));
    var input_buffer: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(fileIo(captured), &input_buffer);
    while (true) {
        writer.writeAll("(fola) ") catch return;
        writer.flush() catch return;
        const line = reader.interface.takeDelimiter('\n') catch return orelse return;
        const command = std.mem.trim(u8, line, " \r\t");
        if (std.mem.eql(u8, command, "continue") or std.mem.eql(u8, command, "exit")) return;
        if (command.len == 0) continue;
        const result = evalBindingSource(b, command, captured.allocator, writer) catch |err| {
            writer.print("{s}\n", .{@errorName(err)}) catch return;
            continue;
        };
        writeValue(writer, result, captured.allocator) catch return;
        writer.writeAll("\n") catch return;
    }
}

/// `Object#class`: the receiver's real class for `.object`; a lazily-created,
/// cached pseudo-class (keyed by `Value.typeName()`) for everything else —
/// there is no actual `Class` object backing `Integer`/`String`/etc. today.
fn evalClassOf(receiver: Value, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    return switch (receiver) {
        .object => |o| .{ .class = o.class },
        else => .{ .class = try getBuiltinClass(env.root(), allocator, receiver.typeName()) },
    };
}

/// Lazily create (and cache, keyed by name) a pseudo-class for a builtin type
/// that has no real `*Class` of its own. Every pseudo-class other than
/// `"Object"` itself chains its `superclass` to the (also lazily-created)
/// Object pseudo-class, so `5.class.superclass`/`String.ancestors`/
/// `is_a?(Object)` are meaningful instead of stopping immediately.
pub fn getBuiltinClass(root: *Environment, allocator: std.mem.Allocator, name: []const u8) EvalError!*value.Class {
    if (root.builtin_classes.get(name)) |c| return c;
    const c = allocator.create(value.Class) catch return error.OutOfMemory;
    c.* = .{ .name = name, .is_builtin = true };
    // `Integer`/`Float` sit under the abstract `Numeric` class, matching
    // Ruby's numeric tower, rather than chaining straight to `Object`.
    if (std.mem.eql(u8, name, "FFI::NotFoundError")) {
        c.superclass = try getBuiltinClass(root, allocator, "LoadError");
    } else if (std.mem.eql(u8, name, "JS::Error")) {
        c.superclass = try getBuiltinClass(root, allocator, "StandardError");
    } else if (std.mem.eql(u8, name, "Integer") or std.mem.eql(u8, name, "Float") or std.mem.eql(u8, name, "Complex") or std.mem.eql(u8, name, "Rational")) {
        c.superclass = try getBuiltinClass(root, allocator, "Numeric");
    } else if (std.mem.eql(u8, name, "Enumerator::Lazy")) {
        c.superclass = try getBuiltinClass(root, allocator, "Enumerator");
    } else if (std.mem.eql(u8, name, "File")) {
        c.superclass = try getBuiltinClass(root, allocator, "IO");
    } else if (std.mem.eql(u8, name, "BasicSocket")) {
        c.superclass = try getBuiltinClass(root, allocator, "IO");
    } else if (std.mem.eql(u8, name, "IPSocket") or std.mem.eql(u8, name, "Socket")) {
        c.superclass = try getBuiltinClass(root, allocator, "BasicSocket");
    } else if (std.mem.eql(u8, name, "TCPSocket") or std.mem.eql(u8, name, "UDPSocket")) {
        c.superclass = try getBuiltinClass(root, allocator, "IPSocket");
    } else if (std.mem.eql(u8, name, "TCPServer")) {
        c.superclass = try getBuiltinClass(root, allocator, "TCPSocket");
    } else if (networkSuperclassName(name)) |superclass| {
        c.superclass = try getBuiltinClass(root, allocator, superclass);
    } else if (databaseSuperclassName(name)) |superclass| {
        c.superclass = try getBuiltinClass(root, allocator, superclass);
    } else if (webSuperclassName(name)) |superclass| {
        c.superclass = try getBuiltinClass(root, allocator, superclass);
    } else if (dbSuperclassName(name)) |superclass| {
        c.superclass = try getBuiltinClass(root, allocator, superclass);
    } else if (std.mem.eql(u8, name, "MinHeap") or std.mem.eql(u8, name, "MaxHeap")) {
        c.superclass = try getBuiltinClass(root, allocator, "Heap");
    } else if (std.mem.eql(u8, name, "SizedQueue")) {
        c.superclass = try getBuiltinClass(root, allocator, "Queue");
    } else if (std.mem.eql(u8, name, "DateTime")) {
        c.superclass = try getBuiltinClass(root, allocator, "Date");
    } else if (std.mem.eql(u8, name, "StandardError") or std.mem.eql(u8, name, "ScriptError") or std.mem.eql(u8, name, "SystemExit") or std.mem.eql(u8, name, "NoMemoryError") or std.mem.eql(u8, name, "SignalException") or std.mem.eql(u8, name, "SecurityError") or std.mem.eql(u8, name, "SystemStackError")) {
        c.superclass = try getBuiltinClass(root, allocator, "Exception");
    } else if (std.mem.eql(u8, name, "RuntimeError") or std.mem.eql(u8, name, "ArgumentError") or std.mem.eql(u8, name, "TypeError") or std.mem.eql(u8, name, "NameError") or std.mem.eql(u8, name, "IndexError") or std.mem.eql(u8, name, "IOError") or std.mem.eql(u8, name, "RangeError") or std.mem.eql(u8, name, "RegexpError") or std.mem.eql(u8, name, "ZeroDivisionError") or std.mem.eql(u8, name, "LocalJumpError") or std.mem.eql(u8, name, "SystemCallError") or std.mem.eql(u8, name, "ThreadError") or std.mem.eql(u8, name, "EncodingError")) {
        c.superclass = try getBuiltinClass(root, allocator, "StandardError");
    } else if (std.mem.eql(u8, name, "EOFError")) {
        c.superclass = try getBuiltinClass(root, allocator, "IOError");
    } else if (std.mem.eql(u8, name, "FrozenError")) {
        c.superclass = try getBuiltinClass(root, allocator, "RuntimeError");
    } else if (std.mem.eql(u8, name, "FloatDomainError")) {
        c.superclass = try getBuiltinClass(root, allocator, "RangeError");
    } else if (std.mem.eql(u8, name, "UncaughtThrowError")) {
        c.superclass = try getBuiltinClass(root, allocator, "ArgumentError");
    } else if (std.mem.eql(u8, name, "Interrupt")) {
        c.superclass = try getBuiltinClass(root, allocator, "SignalException");
    } else if (std.mem.eql(u8, name, "NoMethodError")) {
        c.superclass = try getBuiltinClass(root, allocator, "NameError");
    } else if (std.mem.eql(u8, name, "KeyError") or std.mem.eql(u8, name, "StopIteration")) {
        c.superclass = try getBuiltinClass(root, allocator, "IndexError");
    } else if (std.mem.eql(u8, name, "SyntaxError") or std.mem.eql(u8, name, "NotImplementedError") or std.mem.eql(u8, name, "LoadError")) {
        c.superclass = try getBuiltinClass(root, allocator, "ScriptError");
    } else if (std.mem.eql(u8, name, "Date::Error")) {
        c.superclass = try getBuiltinClass(root, allocator, "ArgumentError");
    } else if (std.mem.eql(u8, name, "JSON::JSONError") or std.mem.eql(u8, name, "ThreadError") or std.mem.eql(u8, name, "FiberError") or std.mem.eql(u8, name, "Ractor::IsolationError")) {
        c.superclass = try getBuiltinClass(root, allocator, "StandardError");
    } else if (std.mem.eql(u8, name, "JSON::ParserError") or std.mem.eql(u8, name, "JSON::GeneratorError")) {
        c.superclass = try getBuiltinClass(root, allocator, "JSON::JSONError");
    } else if (std.mem.eql(u8, name, "JSON::NestingError")) {
        c.superclass = try getBuiltinClass(root, allocator, "JSON::ParserError");
    } else if (std.mem.eql(u8, name, "FFI") or std.mem.eql(u8, name, "URI") or std.mem.eql(u8, name, "Net") or std.mem.eql(u8, name, "Process") or std.mem.eql(u8, name, "Signal") or std.mem.eql(u8, name, "JSON") or std.mem.eql(u8, name, "Marshal") or std.mem.eql(u8, name, "SQLite3") or std.mem.eql(u8, name, "YAML") or std.mem.eql(u8, name, "CSV") or std.mem.eql(u8, name, "INI") or std.mem.eql(u8, name, "WASI") or std.mem.eql(u8, name, "JS") or std.mem.eql(u8, name, "Profile") or std.mem.eql(u8, name, "Fola") or std.mem.eql(u8, name, "Fola::Web") or std.mem.eql(u8, name, "Fola::DB")) {
        c.is_module = true;
    } else if (std.mem.eql(u8, name, "FileTest") or std.mem.eql(u8, name, "FileUtils")) {
        // Modules, which have no superclass.
        c.is_module = true;
    } else if (!std.mem.eql(u8, name, "Object")) {
        c.superclass = try getBuiltinClass(root, allocator, "Object");
    }
    root.classes.append(allocator, c) catch return error.OutOfMemory;
    root.builtin_classes.put(allocator, name, c) catch return error.OutOfMemory;
    return c;
}

/// Every name `Value.typeName()` can produce, plus `"Object"` — the set of
/// bare constants that resolve to a lazily-created `getBuiltinClass` pseudo-
/// class instead of a user-defined one (e.g. `String.ancestors`,
/// `Integer.superclass`), checked by `.constant_read` in `eval()` after a
/// real constant lookup finds nothing.
fn isBuiltinClassName(name: []const u8) bool {
    const names: []const []const u8 = &.{
        "Object",           "Numeric",            "Integer",         "Float",         "String",           "Symbol",              "Boolean",
        "NilClass",         "Array",              "Hash",            "Class",         "Module",           "Proc",                "Builtin",
        "Random",           "Complex",            "Rational",        "IO",            "File",             "Dir",                 "FileTest",
        "FileUtils",        "Pathname",           "Tempfile",        "BasicSocket",   "IPSocket",         "TCPSocket",           "TCPServer",
        "UDPSocket",        "Socket",             "SocketError",     "URI",           "Net",              "Time",                "Date",
        "DateTime",         "Process",            "Signal",          "Enumerator",    "Heap",             "MinHeap",             "MaxHeap",
        "PriorityQueue",    "SortedSet",          "SortedMap",       "LRUCache",      "Trie",             "JSON",                "YAML",
        "CSV",              "INI",                "Regexp",          "MatchData",     "Marshal",          "DBM",                 "SDBM",
        "PStore",           "SQLite3",            "Redis",           "Thread",        "Mutex",            "ThreadError",         "Queue",
        "SizedQueue",       "ConditionVariable",  "Fiber",           "FiberError",    "Ractor",           "Actor",               "Ractor::IsolationError",
        "Exception",        "StandardError",      "RuntimeError",    "ArgumentError", "TypeError",        "NameError",           "NoMethodError",
        "IndexError",       "KeyError",           "IOError",         "RangeError",    "RegexpError",      "ZeroDivisionError",   "LocalJumpError",
        "LoadError",        "EOFError",           "SystemCallError", "ScriptError",   "SyntaxError",      "NotImplementedError", "SystemExit",
        "NoMemoryError",    "SignalException",    "StopIteration",   "SecurityError", "SystemStackError", "EncodingError",       "FrozenError",
        "FloatDomainError", "UncaughtThrowError", "Interrupt",       "FFI",           "WASI",             "JS",                  "Profile",
        "Fola",
    };
    for (names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

fn actorForbiddenClass(name: []const u8) bool {
    const names = [_][]const u8{ "Thread", "Mutex", "Queue", "SizedQueue", "ConditionVariable", "Fiber" };
    for (names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

/// `Object#singleton_class`: introspection only — there's no `def
/// obj.method` syntax to populate it, so this just returns a lazily-created,
/// cached class whose superclass is the receiver's own class. Primitive
/// types have no per-value identity to cache against, so they fall back to
/// `class`.
fn evalSingletonClass(receiver: Value, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    const root = env.root();
    switch (receiver) {
        .object => |o| {
            if (o.singleton_class) |sc| return .{ .class = sc };
            const sc = allocator.create(value.Class) catch return error.OutOfMemory;
            sc.* = .{ .name = o.class.name, .superclass = o.class };
            root.classes.append(allocator, sc) catch return error.OutOfMemory;
            o.singleton_class = sc;
            return .{ .class = sc };
        },
        .class => |c| {
            if (c.singleton_class) |sc| return .{ .class = sc };
            const sc = allocator.create(value.Class) catch return error.OutOfMemory;
            sc.* = .{ .name = c.name, .superclass = c.superclass };
            root.classes.append(allocator, sc) catch return error.OutOfMemory;
            c.singleton_class = sc;
            return .{ .class = sc };
        },
        else => return evalClassOf(receiver, env, allocator),
    }
}

/// `Object#is_a?`/`#kind_of?`: true for the receiver's own class, any of its
/// superclasses, or any included module. Every class's (and pseudo-class's)
/// `superclass` chain terminates at Object (see `getBuiltinClass`), so this
/// naturally covers `is_a?(Object)` for every value without a special case.
fn evalIsA(receiver: Value, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len != 1) return error.ArgumentError;
    const target = switch (try eval(n.args[0], env, allocator, writer)) {
        .class => |c| c,
        else => return error.TypeMismatch,
    };
    const own = switch (receiver) {
        .object => |o| o.class,
        else => switch (try evalClassOf(receiver, env, allocator)) {
            .class => |c| c,
            else => unreachable,
        },
    };
    return .{ .boolean = classIsA(own, target) };
}

fn classIsA(class_obj: *value.Class, target: *value.Class) bool {
    if (class_obj == target) return true;
    for (class_obj.included_modules.items) |m| {
        if (m == target or classIsA(m, target)) return true;
    }
    return if (class_obj.superclass) |sup| classIsA(sup, target) else false;
}

/// `Object#instance_of?`: exact class match only, no ancestry walk.
fn evalInstanceOf(receiver: Value, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len != 1) return error.ArgumentError;
    const target = switch (try eval(n.args[0], env, allocator, writer)) {
        .class => |c| c,
        else => return error.TypeMismatch,
    };
    const own = switch (try evalClassOf(receiver, env, allocator)) {
        .class => |c| c,
        else => unreachable,
    };
    return .{ .boolean = own == target };
}

/// `Object#tap`: yields the receiver to the (required) block, discards the
/// block's result, and returns the receiver.
fn evalTap(receiver: Value, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const block_node = n.block orelse return error.NoBlockGiven;
    if (block_node != .block) return error.UnsupportedNode;
    var closure = value.Closure{ .params = block_node.block.params, .body = block_node.block.body, .env = env };
    _ = try invokeClosureValues(&closure, &.{receiver}, allocator, writer);
    return receiver;
}

/// `Object#then`/`#yield_self`: yields the receiver to the (required) block
/// and returns the block's result.
fn evalThen(receiver: Value, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const block_node = n.block orelse return error.NoBlockGiven;
    if (block_node != .block) return error.UnsupportedNode;
    var closure = value.Closure{ .params = block_node.block.params, .body = block_node.block.body, .env = env };
    return try invokeClosureValues(&closure, &.{receiver}, allocator, writer);
}

/// `Object#dup`/`#clone`: value types (integers, strings, symbols, …) aren't
/// reference-shared, so a "copy" is a no-op returning the receiver itself,
/// matching Ruby's real behavior for immediates. `.array`/`.hash`/`.object`
/// allocate an independent shallow copy. `clone` additionally preserves
/// frozen status onto the copy; `dup` never does.
fn evalDup(receiver: Value, env: *Environment, allocator: std.mem.Allocator, preserve_frozen: bool) EvalError!Value {
    const root = env.root();
    const copy_val: Value = switch (receiver) {
        .array => |list| .{ .array = array.copy(allocator, list.items) catch return error.OutOfMemory },
        .hash => |table| .{ .hash = hash.copy(allocator, table) catch return error.OutOfMemory },
        .object => |o| blk: {
            const new_obj = allocator.create(value.Object) catch return error.OutOfMemory;
            new_obj.* = .{ .class = o.class, .ivars = .empty };
            var it = o.ivars.iterator();
            while (it.next()) |entry| new_obj.ivars.put(allocator, entry.key_ptr.*, entry.value_ptr.*) catch return error.OutOfMemory;
            root.registerObject(new_obj) catch return error.OutOfMemory;
            break :blk .{ .object = new_obj };
        },
        else => receiver,
    };
    if (preserve_frozen and isFrozen(receiver, env)) {
        markFrozen(copy_val, root, allocator) catch return error.OutOfMemory;
    }
    return copy_val;
}

/// The heap pointer backing `receiver`'s identity for `freeze`/`frozen?`
/// tracking, or `null` for value types (which report `frozen?` as always
/// `true` instead — see `isFrozen`).
fn frozenKey(v: Value) ?usize {
    return switch (v) {
        .array => |p| @intFromPtr(p),
        .hash => |p| @intFromPtr(p),
        .object => |p| @intFromPtr(p),
        .class => |p| @intFromPtr(p),
        else => null,
    };
}

fn isFrozen(v: Value, env: *Environment) bool {
    if (frozenKey(v)) |key| return env.root().frozen.contains(key);
    return true;
}

fn markFrozen(v: Value, root: *Environment, allocator: std.mem.Allocator) !void {
    if (frozenKey(v)) |key| try root.frozen.put(allocator, key, {});
}

/// `Object#freeze`: marks the receiver frozen (a no-op for value types,
/// which are already conceptually frozen in Ruby) and returns it.
fn evalFreeze(receiver: Value, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    markFrozen(receiver, env.root(), allocator) catch return error.OutOfMemory;
    return receiver;
}

/// The Array/Hash/String builtin method surface names, transcribed from
/// `arrayMethod`/`hashMethod`/`stringMethod`'s lookup tables — used only by
/// `Object#methods` to list them, since those functions take a name and
/// return an enum rather than exposing an enumerable name list.
const array_method_surface_names: []const []const u8 = &.{
    "[]",           "[]=",      "at",      "fetch",    "push",      "pop",     "shift",       "unshift",     "length",
    "size",         "empty?",   "each",    "map",      "select",    "reject",  "find",        "include?",    "index",
    "find_index",   "sort",     "sort!",   "reverse",  "reverse!",  "clear",   "uniq",        "join",        "split",
    "first",        "last",     "compact", "compact!", "reduce",    "inject",  "flatten",     "flatten!",    "uniq!",
    "intersection", "union",    "&",       "|",        "zip",       "product", "permutation", "combination", "sample",
    "shuffle",      "shuffle!", "rotate",  "rotate!",  "transpose", "sum",     "pack",
};
const hash_method_surface_names: []const []const u8 = &.{
    "[]",       "[]=",        "keys",     "values",   "each",
    "each_key", "each_value", "has_key?", "key?",     "has_value?",
    "value?",   "delete",     "clear",    "merge",    "merge!",
    "to_a",     "to_h",       "length",   "size",     "empty?",
    "fetch",    "dig",        "except",   "all?",     "any?",
    "none?",    "one?",       "count",    "group_by",
};
const string_method_surface_names: []const []const u8 = &.{
    "[]",          "[]=",       "length", "size",     "empty?",
    "bytes",       "bytesize",  "upcase", "downcase", "capitalize",
    "strip",       "lstrip",    "rstrip", "split",    "include?",
    "start_with?", "end_with?", "gsub",   "sub",      "scan",
    "match",       "match?",    "tr",     "tr!",      "squeeze",
    "reverse",     "to_i",      "to_f",   "clear",    "replace",
    "to_s",        "inspect",   "intern",
};

/// The instance methods callable on an instance of `class_obj` — its own
/// method table, its included modules', and its ancestors', unioned with the
/// 20 universal Object methods — as an array of symbols. Shared by
/// `Object#methods` (for `.object` receivers) and `Class#instance_methods`.
fn instanceMethodNames(class_obj: *value.Class, allocator: std.mem.Allocator) EvalError!*value.Array {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(allocator);
    collectMethods(class_obj, &names, allocator) catch return error.OutOfMemory;
    for (object_method_names) |nm| names.put(allocator, nm, {}) catch return error.OutOfMemory;

    const list = array.create(allocator) catch return error.OutOfMemory;
    var it = names.keyIterator();
    while (it.next()) |k| list.append(allocator, .{ .symbol = k.* }) catch return error.OutOfMemory;
    return list;
}

/// `Object#methods`: the receiver's callable method names (native + user +
/// universal), as an array of symbols.
pub fn evalMethodsList(receiver: Value, allocator: std.mem.Allocator) EvalError!Value {
    if (receiver == .object) {
        return .{ .array = try instanceMethodNames(receiver.object.class, allocator) };
    }

    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(allocator);
    switch (receiver) {
        .class => |c| {
            var it = c.singleton_methods.keyIterator();
            while (it.next()) |k| names.put(allocator, k.*, {}) catch return error.OutOfMemory;
        },
        .array => for (array_method_surface_names) |nm| {
            names.put(allocator, nm, {}) catch return error.OutOfMemory;
        },
        .hash => for (hash_method_surface_names) |nm| {
            names.put(allocator, nm, {}) catch return error.OutOfMemory;
        },
        .string => for (string_method_surface_names) |nm| {
            names.put(allocator, nm, {}) catch return error.OutOfMemory;
        },
        else => {},
    }
    for (object_method_names) |nm| names.put(allocator, nm, {}) catch return error.OutOfMemory;

    const list = array.create(allocator) catch return error.OutOfMemory;
    var it = names.keyIterator();
    while (it.next()) |k| list.append(allocator, .{ .symbol = k.* }) catch return error.OutOfMemory;
    return .{ .array = list };
}

fn collectMethods(class_obj: *value.Class, names: *std.StringHashMapUnmanaged(void), allocator: std.mem.Allocator) !void {
    var it = class_obj.methods.keyIterator();
    while (it.next()) |k| try names.put(allocator, k.*, {});
    for (class_obj.included_modules.items) |m| try collectMethods(m, names, allocator);
    if (class_obj.superclass) |sup| try collectMethods(sup, names, allocator);
}

/// `Object#singleton_methods`: a class's own `singleton_methods` table keys
/// only (no ancestor walk); everything else (including `.object`, which has
/// no per-instance singleton *method* storage — only the introspection-only
/// `singleton_class` above) returns an empty array.
fn evalSingletonMethodsList(receiver: Value, allocator: std.mem.Allocator) EvalError!Value {
    const list = array.create(allocator) catch return error.OutOfMemory;
    switch (receiver) {
        .class => |c| {
            var it = c.singleton_methods.keyIterator();
            while (it.next()) |k| list.append(allocator, .{ .symbol = k.* }) catch return error.OutOfMemory;
        },
        else => {},
    }
    return .{ .array = list };
}

/// `Object#instance_variables`: `.object`'s ivar names (already stored
/// `@`-prefixed, matching Ruby's `:@name` symbol format) as symbols;
/// everything else has no ivars, so an empty array.
fn evalInstanceVariablesList(receiver: Value, allocator: std.mem.Allocator) EvalError!Value {
    const list = array.create(allocator) catch return error.OutOfMemory;
    switch (receiver) {
        .object => |o| {
            var it = o.ivars.keyIterator();
            while (it.next()) |k| list.append(allocator, .{ .symbol = k.* }) catch return error.OutOfMemory;
        },
        else => {},
    }
    return .{ .array = list };
}

/// `Object#send`/`#__send__`/`#public_send`: dynamically dispatches to any
/// method — native, user-defined, or universal — by reusing the caller's
/// real argument *nodes* (not pre-evaluated values) in a synthetic
/// `CallNode` and recursing into `evalReceiverCall`. This means `send`
/// automatically reaches everything `evalReceiverCall` can, with no
/// duplicated dispatch logic. The language has no method-visibility
/// modifiers, so `__send__`/`public_send` are plain aliases.
fn evalSend(receiver: Value, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len == 0) return error.ArgumentError;
    const name = switch (try eval(n.args[0], env, allocator, writer)) {
        .string => |s| s,
        .symbol => |s| s,
        else => return error.TypeMismatch,
    };
    var synthetic = n.*;
    synthetic.method = name;
    synthetic.args = n.args[1..];
    return evalReceiverCall(receiver, &synthetic, env, allocator, writer);
}

/// `Object#respond_to?`: true if `name` is a universal method, a native
/// Array/Hash/String method, a user-defined instance/singleton method, or
/// one of `Class`'s special forms (`new`/`include`/`attr_*`).
fn evalRespondTo(receiver: Value, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len != 1) return error.ArgumentError;
    const name = switch (try eval(n.args[0], env, allocator, writer)) {
        .string => |s| s,
        .symbol => |s| s,
        else => return error.TypeMismatch,
    };
    if (isObjectMethodName(name)) return .{ .boolean = true };
    const known = switch (receiver) {
        .object => |o| findMethod(o.class, name) != null,
        .class => |c| findSingletonMethod(c, name) != null or
            std.mem.eql(u8, name, "new") or
            std.mem.eql(u8, name, "include") or
            std.mem.eql(u8, name, "attr_reader") or
            std.mem.eql(u8, name, "attr_writer") or
            std.mem.eql(u8, name, "attr_accessor") or
            std.mem.eql(u8, name, "allocate") or
            std.mem.eql(u8, name, "superclass") or
            std.mem.eql(u8, name, "ancestors") or
            std.mem.eql(u8, name, "instance_method") or
            std.mem.eql(u8, name, "instance_methods") or
            std.mem.eql(u8, name, "method_defined?"),
        .array => arrayMethod(name) != null,
        .hash => hashMethod(name) != null,
        .string => stringMethod(name) != null,
        else => false,
    };
    return .{ .boolean = known };
}

//------------------------------------------------------------------------------
// Array builtins
//------------------------------------------------------------------------------

/// The Array builtin methods, dispatched by `evalArrayCall`.
const ArrayMethod = enum {
    index_read, // []
    at,
    fetch,
    index_write, // []=
    append, // push
    pop,
    shift,
    unshift,
    length, // length / size
    empty, // empty?
    each,
    map,
    select,
    reject,
    find,
    includes, // include?
    index,
    find_index,
    sort,
    sort_mut,
    reverse,
    reverse_mut,
    clear,
    uniq,
    join,
    split,
    first,
    last,
    compact,
    reduce, // reduce / inject
    flatten,
    all,
    any,
    none,
    one,
    count,
    group_by,
    flatten_mut,
    compact_mut,
    uniq_mut,
    intersection,
    union_op,
    zip,
    product,
    permutation,
    combination,
    sample,
    shuffle,
    shuffle_mut,
    rotate,
    rotate_mut,
    transpose,
    sum,
    pack,
};

fn arrayMethod(name: []const u8) ?ArrayMethod {
    const map = .{
        .{ "[]", ArrayMethod.index_read },
        .{ "at", ArrayMethod.at },
        .{ "fetch", ArrayMethod.fetch },
        .{ "[]=", ArrayMethod.index_write },
        .{ "push", ArrayMethod.append },
        .{ "pop", ArrayMethod.pop },
        .{ "shift", ArrayMethod.shift },
        .{ "unshift", ArrayMethod.unshift },
        .{ "length", ArrayMethod.length },
        .{ "size", ArrayMethod.length },
        .{ "empty?", ArrayMethod.empty },
        .{ "each", ArrayMethod.each },
        .{ "map", ArrayMethod.map },
        .{ "select", ArrayMethod.select },
        .{ "reject", ArrayMethod.reject },
        .{ "find", ArrayMethod.find },
        .{ "include?", ArrayMethod.includes },
        .{ "index", ArrayMethod.index },
        .{ "find_index", ArrayMethod.find_index },
        .{ "sort", ArrayMethod.sort },
        .{ "sort!", ArrayMethod.sort_mut },
        .{ "reverse", ArrayMethod.reverse },
        .{ "reverse!", ArrayMethod.reverse_mut },
        .{ "clear", ArrayMethod.clear },
        .{ "uniq", ArrayMethod.uniq },
        .{ "join", ArrayMethod.join },
        .{ "split", ArrayMethod.split },
        .{ "first", ArrayMethod.first },
        .{ "last", ArrayMethod.last },
        .{ "compact", ArrayMethod.compact },
        .{ "reduce", ArrayMethod.reduce },
        .{ "inject", ArrayMethod.reduce },
        .{ "flatten", ArrayMethod.flatten },
        .{ "all?", ArrayMethod.all },
        .{ "any?", ArrayMethod.any },
        .{ "none?", ArrayMethod.none },
        .{ "one?", ArrayMethod.one },
        .{ "count", ArrayMethod.count },
        .{ "group_by", ArrayMethod.group_by },
        .{ "flatten!", ArrayMethod.flatten_mut },
        .{ "compact!", ArrayMethod.compact_mut },
        .{ "uniq!", ArrayMethod.uniq_mut },
        .{ "intersection", ArrayMethod.intersection },
        .{ "&", ArrayMethod.intersection },
        .{ "union", ArrayMethod.union_op },
        .{ "|", ArrayMethod.union_op },
        .{ "zip", ArrayMethod.zip },
        .{ "product", ArrayMethod.product },
        .{ "permutation", ArrayMethod.permutation },
        .{ "combination", ArrayMethod.combination },
        .{ "sample", ArrayMethod.sample },
        .{ "shuffle", ArrayMethod.shuffle },
        .{ "shuffle!", ArrayMethod.shuffle_mut },
        .{ "rotate", ArrayMethod.rotate },
        .{ "rotate!", ArrayMethod.rotate_mut },
        .{ "transpose", ArrayMethod.transpose },
        .{ "sum", ArrayMethod.sum },
        .{ "pack", ArrayMethod.pack },
    };
    inline for (map) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    return null;
}

/// Evaluate `node` and require an integer result (e.g. an array index).
fn evalInt(node: ast.Node, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!i64 {
    return switch (try eval(node, env, allocator, writer)) {
        .integer => |i| i,
        else => error.TypeMismatch,
    };
}

fn evalArrayList(node: ast.Node, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!*value.Array {
    return switch (try eval(node, env, allocator, writer)) {
        .array => |a| a,
        else => error.TypeMismatch,
    };
}

fn evalArrayLists(nodes: []ast.Node, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError![]*value.Array {
    const arrays = allocator.alloc(*value.Array, nodes.len) catch return error.OutOfMemory;
    for (nodes, 0..) |node, i| arrays[i] = try evalArrayList(node, env, allocator, writer);
    return arrays;
}

/// Dispatch an Array builtin method call (`arr.push(1)`, `arr.map { … }`,
/// `arr[0]`, …). Mutating methods (`push`, `[]=`, `shift`, `unshift`)
/// operate on the shared backing list in place — visible through every
/// alias, matching Ruby. Pure operations (`map`, `select`, `sort`, …)
/// return freshly allocated arrays. Blocks arrive as closures captured at
/// the call site and are invoked per element via `invokeClosureValues`.
fn evalArrayCall(list: *value.Array, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const method = arrayMethod(n.method) orelse return error.UnknownMethod;
    switch (method) {
        .index_read => {
            if (n.args.len != 1) return error.ArgumentError;
            return array.at(list.items, try evalInt(n.args[0], env, allocator, writer));
        },
        .at => {
            if (n.args.len != 1) return error.ArgumentError;
            return array.at(list.items, try evalInt(n.args[0], env, allocator, writer));
        },
        .fetch => {
            if (n.args.len < 1 or n.args.len > 2) return error.ArgumentError;
            const index = try evalInt(n.args[0], env, allocator, writer);
            if (array.normalizeIndex(list.items.len, index)) |i| return list.items[i];
            if (block) |b| {
                return invokeClosureValues(b, &.{.{ .integer = index }}, allocator, writer);
            }
            if (n.args.len == 2) return eval(n.args[1], env, allocator, writer);
            return error.IndexError;
        },
        .index_write => {
            if (n.args.len != 2) return error.ArgumentError;
            const index = try evalInt(n.args[0], env, allocator, writer);
            const val = try eval(n.args[1], env, allocator, writer);
            return array.set(list, allocator, index, val);
        },
        .append => {
            if (n.args.len == 0) return error.ArgumentError;
            const args = try evalArguments(n.args, env, allocator, writer);
            defer allocator.free(args);
            for (args) |arg| list.append(allocator, arg) catch return error.OutOfMemory;
            return .{ .array = list };
        },
        .pop => {
            if (n.args.len != 0) return error.ArgumentError;
            return list.pop() orelse .{ .nil = {} };
        },
        .shift => {
            if (n.args.len != 0) return error.ArgumentError;
            if (list.items.len == 0) return .{ .nil = {} };
            return list.orderedRemove(0);
        },
        .unshift => {
            const args = try evalArguments(n.args, env, allocator, writer);
            defer allocator.free(args);
            list.insertSlice(allocator, 0, args) catch return error.OutOfMemory;
            return .{ .array = list };
        },
        .length => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .integer = @intCast(list.items.len) };
        },
        .empty => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = list.items.len == 0 };
        },
        .each => {
            const b = block orelse return error.NoBlockGiven;
            for (list.items) |item| {
                _ = try invokeClosureValues(b, &.{item}, allocator, writer);
            }
            return .{ .array = list };
        },
        .map => {
            const b = block orelse return error.NoBlockGiven;
            const result = array.create(allocator) catch return error.OutOfMemory;
            for (list.items) |item| {
                const mapped = try invokeClosureValues(b, &.{item}, allocator, writer);
                result.append(allocator, mapped) catch return error.OutOfMemory;
            }
            return .{ .array = result };
        },
        .select => {
            const b = block orelse return error.NoBlockGiven;
            const result = array.create(allocator) catch return error.OutOfMemory;
            for (list.items) |item| {
                const keep = try invokeClosureValues(b, &.{item}, allocator, writer);
                if (keep.isTruthy()) result.append(allocator, item) catch return error.OutOfMemory;
            }
            return .{ .array = result };
        },
        .reject => {
            const b = block orelse return error.NoBlockGiven;
            const result = array.create(allocator) catch return error.OutOfMemory;
            for (list.items) |item| {
                const drop = try invokeClosureValues(b, &.{item}, allocator, writer);
                if (!drop.isTruthy()) result.append(allocator, item) catch return error.OutOfMemory;
            }
            return .{ .array = result };
        },
        .find => {
            const b = block orelse return error.NoBlockGiven;
            for (list.items) |item| {
                const found = try invokeClosureValues(b, &.{item}, allocator, writer);
                if (found.isTruthy()) return item;
            }
            return .{ .nil = {} };
        },
        .includes => {
            if (n.args.len != 1) return error.ArgumentError;
            const needle = try eval(n.args[0], env, allocator, writer);
            return .{ .boolean = array.includes(list.items, needle) };
        },
        .index => {
            if (block) |b| {
                for (list.items, 0..) |item, i| {
                    const matches = try invokeClosureValues(b, &.{item}, allocator, writer);
                    if (matches.isTruthy()) return .{ .integer = @intCast(i) };
                }
                return .{ .nil = {} };
            }
            if (n.args.len != 1) return error.ArgumentError;
            const needle = try eval(n.args[0], env, allocator, writer);
            const i = array.indexOf(list.items, needle) orelse return .{ .nil = {} };
            return .{ .integer = @intCast(i) };
        },
        .find_index => {
            if (block) |b| {
                for (list.items, 0..) |item, i| {
                    const matches = try invokeClosureValues(b, &.{item}, allocator, writer);
                    if (matches.isTruthy()) return .{ .integer = @intCast(i) };
                }
                return .{ .nil = {} };
            }
            if (n.args.len != 1) return error.ArgumentError;
            const needle = try eval(n.args[0], env, allocator, writer);
            const i = array.indexOf(list.items, needle) orelse return .{ .nil = {} };
            return .{ .integer = @intCast(i) };
        },
        .sort => {
            if (n.args.len != 0) return error.ArgumentError;
            const result = array.copy(allocator, list.items) catch return error.OutOfMemory;
            if (block) |b| {
                try sortWithBlock(result.items, b, allocator, writer);
            } else {
                array.sort(result.items) catch return error.TypeMismatch;
            }
            return .{ .array = result };
        },
        .sort_mut => {
            if (n.args.len != 0) return error.ArgumentError;
            if (block) |b| {
                try sortWithBlock(list.items, b, allocator, writer);
            } else {
                array.sort(list.items) catch return error.TypeMismatch;
            }
            return .{ .array = list };
        },
        .reverse => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .array = array.reverse(allocator, list.items) catch return error.OutOfMemory };
        },
        .reverse_mut => {
            if (n.args.len != 0) return error.ArgumentError;
            std.mem.reverse(Value, list.items);
            return .{ .array = list };
        },
        .clear => {
            if (n.args.len != 0) return error.ArgumentError;
            list.clearRetainingCapacity();
            return .{ .array = list };
        },
        .uniq => {
            if (n.args.len != 0) return error.ArgumentError;
            if (block) |b| {
                // With a block, deduplicate by the block's return value.
                const result = array.create(allocator) catch return error.OutOfMemory;
                const keys = array.create(allocator) catch return error.OutOfMemory;
                for (list.items) |item| {
                    const key = try invokeClosureValues(b, &.{item}, allocator, writer);
                    if (!array.includes(keys.items, key)) {
                        keys.append(allocator, key) catch return error.OutOfMemory;
                        result.append(allocator, item) catch return error.OutOfMemory;
                    }
                }
                return .{ .array = result };
            }
            return .{ .array = array.uniq(allocator, list.items) catch return error.OutOfMemory };
        },
        .join => {
            const separator: []const u8 = if (n.args.len == 0) "" else blk: {
                if (n.args.len != 1) return error.ArgumentError;
                break :blk switch (try eval(n.args[0], env, allocator, writer)) {
                    .string => |s| s,
                    else => return error.TypeMismatch,
                };
            };
            return array.join(allocator, list.items, separator) catch return error.OutOfMemory;
        },
        .split => {
            if (n.args.len != 1) return error.ArgumentError;
            const separator = try eval(n.args[0], env, allocator, writer);
            return .{ .array = array.split(allocator, list.items, separator) catch return error.OutOfMemory };
        },
        .first => return evalArrayFirstLast(list, n, true, env, allocator, writer),
        .last => return evalArrayFirstLast(list, n, false, env, allocator, writer),
        .compact => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .array = array.compact(allocator, list.items) catch return error.OutOfMemory };
        },
        .reduce => {
            if (block) |b| {
                if (n.args.len > 1) return error.ArgumentError;
                var start: usize = 0;
                var acc: Value = undefined;
                if (n.args.len == 1) {
                    acc = try eval(n.args[0], env, allocator, writer);
                } else {
                    if (list.items.len == 0) return .{ .nil = {} };
                    acc = list.items[0];
                    start = 1;
                }
                for (list.items[start..]) |item| acc = try invokeClosureValues(b, &.{ acc, item }, allocator, writer);
                return acc;
            }

            if (n.args.len < 1 or n.args.len > 2) return error.ArgumentError;
            const reducer_node: ast.Node = n.args[n.args.len - 1];
            var start: usize = 0;
            var acc: Value = undefined;
            if (n.args.len == 2) {
                acc = try eval(n.args[0], env, allocator, writer);
                start = 0;
            } else {
                if (list.items.len == 0) return .{ .nil = {} };
                acc = list.items[0];
                start = 1;
            }
            const reducer = switch (try eval(reducer_node, env, allocator, writer)) {
                .symbol => |name| name,
                else => return error.TypeMismatch,
            };
            for (list.items[start..]) |item| acc = try applySymbolReducer(reducer, acc, item, allocator);
            return acc;
        },
        .all => {
            if (n.args.len != 0) return error.ArgumentError;
            if (block) |b| {
                for (list.items) |item| if (!(try invokeClosureValues(b, &.{item}, allocator, writer)).isTruthy()) return .{ .boolean = false };
            } else {
                for (list.items) |item| if (!item.isTruthy()) return .{ .boolean = false };
            }
            return .{ .boolean = true };
        },
        .any => {
            if (n.args.len != 0) return error.ArgumentError;
            if (block) |b| {
                for (list.items) |item| if ((try invokeClosureValues(b, &.{item}, allocator, writer)).isTruthy()) return .{ .boolean = true };
            } else {
                for (list.items) |item| if (item.isTruthy()) return .{ .boolean = true };
            }
            return .{ .boolean = false };
        },
        .none => {
            if (n.args.len != 0) return error.ArgumentError;
            if (block) |b| {
                for (list.items) |item| if ((try invokeClosureValues(b, &.{item}, allocator, writer)).isTruthy()) return .{ .boolean = false };
            } else {
                for (list.items) |item| if (item.isTruthy()) return .{ .boolean = false };
            }
            return .{ .boolean = true };
        },
        .one => {
            if (n.args.len != 0) return error.ArgumentError;
            var matches: usize = 0;
            if (block) |b| {
                for (list.items) |item| {
                    if ((try invokeClosureValues(b, &.{item}, allocator, writer)).isTruthy()) matches += 1;
                }
            } else {
                for (list.items) |item| {
                    if (item.isTruthy()) matches += 1;
                }
            }
            return .{ .boolean = matches == 1 };
        },
        .count => {
            if (n.args.len > 1) return error.ArgumentError;
            if (block) |b| {
                var matches: i64 = 0;
                for (list.items) |item| {
                    if ((try invokeClosureValues(b, &.{item}, allocator, writer)).isTruthy()) matches += 1;
                }
                return .{ .integer = matches };
            }
            if (n.args.len == 0) return .{ .integer = @intCast(list.items.len) };
            const needle = try eval(n.args[0], env, allocator, writer);
            var matches: i64 = 0;
            for (list.items) |item| {
                if (item.equals(needle)) matches += 1;
            }
            return .{ .integer = matches };
        },
        .group_by => {
            const b = block orelse return error.NoBlockGiven;
            if (n.args.len != 0) return error.ArgumentError;
            const result = hash.create(allocator) catch return error.OutOfMemory;
            for (list.items) |item| {
                const key = try invokeClosureValues(b, &.{item}, allocator, writer);
                if (hash.get(result, allocator, key) catch |err| return mapHashError(err)) |existing| {
                    existing.array.append(allocator, item) catch return error.OutOfMemory;
                } else {
                    const bucket = array.create(allocator) catch return error.OutOfMemory;
                    bucket.append(allocator, item) catch return error.OutOfMemory;
                    _ = hash.set(result, allocator, key, .{ .array = bucket }) catch |err| return mapHashError(err);
                }
            }
            return .{ .hash = result };
        },
        .flatten => {
            const depth: i64 = if (n.args.len == 0) -1 else blk: {
                if (n.args.len != 1) return error.ArgumentError;
                break :blk try evalInt(n.args[0], env, allocator, writer);
            };
            const result = array.create(allocator) catch return error.OutOfMemory;
            array.flattenInto(result, allocator, list.items, depth) catch return error.OutOfMemory;
            return .{ .array = result };
        },
        .flatten_mut => {
            if (n.args.len > 1) return error.ArgumentError;
            const depth: i64 = if (n.args.len == 0) -1 else try evalInt(n.args[0], env, allocator, writer);
            const result = array.create(allocator) catch return error.OutOfMemory;
            array.flattenInto(result, allocator, list.items, depth) catch return error.OutOfMemory;
            list.clearRetainingCapacity();
            list.appendSlice(allocator, result.items) catch return error.OutOfMemory;
            return .{ .array = list };
        },
        .compact_mut => {
            if (n.args.len != 0) return error.ArgumentError;
            array.compactInPlace(list);
            return .{ .array = list };
        },
        .uniq_mut => {
            if (n.args.len != 0) return error.ArgumentError;
            array.uniqInPlace(list);
            return .{ .array = list };
        },
        .intersection, .union_op => {
            if (n.args.len != 1) return error.ArgumentError;
            const other = try evalArrayList(n.args[0], env, allocator, writer);
            const result = array.setOperation(allocator, list.items, other.items, method == .intersection) catch return error.OutOfMemory;
            return .{ .array = result };
        },
        .zip => {
            const others = try evalArrayLists(n.args, env, allocator, writer);
            const result = array.zip(allocator, list.items, others) catch return error.OutOfMemory;
            return .{ .array = result };
        },
        .product => {
            const others = try evalArrayLists(n.args, env, allocator, writer);
            const all = allocator.alloc(*value.Array, others.len + 1) catch return error.OutOfMemory;
            all[0] = list;
            @memcpy(all[1..], others);
            const result = array.product(allocator, all) catch return error.OutOfMemory;
            return .{ .array = result };
        },
        .permutation => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .array = array.permutation(allocator, list.items) catch return error.OutOfMemory };
        },
        .combination => {
            if (n.args.len != 1) return error.ArgumentError;
            return .{ .array = array.combination(allocator, list.items, try evalInt(n.args[0], env, allocator, writer)) catch return error.OutOfMemory };
        },
        .sample => {
            if (n.args.len > 1) return error.ArgumentError;
            if (n.args.len == 0) {
                if (list.items.len == 0) return .{ .nil = {} };
                return list.items[getRandom().intRangeLessThan(usize, 0, list.items.len)];
            }
            const count = try evalInt(n.args[0], env, allocator, writer);
            if (count < 0) return error.ArgumentError;
            const result = array.copy(allocator, list.items) catch return error.OutOfMemory;
            getRandom().shuffle(Value, result.items);
            result.items.len = @min(@as(usize, @intCast(count)), result.items.len);
            return .{ .array = result };
        },
        .shuffle => {
            if (n.args.len != 0) return error.ArgumentError;
            const result = array.copy(allocator, list.items) catch return error.OutOfMemory;
            getRandom().shuffle(Value, result.items);
            return .{ .array = result };
        },
        .shuffle_mut => {
            if (n.args.len != 0) return error.ArgumentError;
            getRandom().shuffle(Value, list.items);
            return .{ .array = list };
        },
        .rotate, .rotate_mut => {
            if (n.args.len > 1) return error.ArgumentError;
            const count: i64 = if (n.args.len == 0) 1 else try evalInt(n.args[0], env, allocator, writer);
            if (method == .rotate_mut) {
                const result = array.rotate(allocator, list.items, count) catch return error.OutOfMemory;
                list.clearRetainingCapacity();
                list.appendSlice(allocator, result.items) catch return error.OutOfMemory;
                return .{ .array = list };
            }
            return .{ .array = array.rotate(allocator, list.items, count) catch return error.OutOfMemory };
        },
        .transpose => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .array = array.transpose(allocator, list.items) catch |err| return if (err == error.ArgumentError) error.ArgumentError else error.OutOfMemory };
        },
        .sum => {
            if (n.args.len > 1) return error.ArgumentError;
            var total: Value = if (n.args.len == 1) try eval(n.args[0], env, allocator, writer) else .{ .integer = 0 };
            for (list.items) |item| total = total.add(item, allocator) catch return error.TypeMismatch;
            return total;
        },
        .pack => {
            if (n.args.len != 1) return error.ArgumentError;
            const format = switch (try eval(n.args[0], env, allocator, writer)) {
                .string => |s| s,
                else => return error.TypeMismatch,
            };
            return array.pack(allocator, list.items, format) catch return error.ArgumentError;
        },
    }
}

fn applySymbolReducer(name: []const u8, left: Value, right: Value, allocator: std.mem.Allocator) EvalError!Value {
    if (std.mem.eql(u8, name, "+")) return left.add(right, allocator) catch return error.TypeMismatch;
    if (std.mem.eql(u8, name, "-")) return left.sub(right, allocator) catch return error.TypeMismatch;
    if (std.mem.eql(u8, name, "*")) return left.mul(right, allocator) catch return error.TypeMismatch;
    if (std.mem.eql(u8, name, "/")) return left.div(right, allocator) catch return error.TypeMismatch;
    return error.UnknownMethod;
}

/// `first` / `last`: with no argument the single element from that end
/// (`nil` when empty); with a count, a new array of up to that many
/// elements from the respective end.
fn evalArrayFirstLast(list: *value.Array, n: *ast.CallNode, comptime is_first: bool, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len == 0) {
        if (list.items.len == 0) return .{ .nil = {} };
        return if (is_first) list.items[0] else list.items[list.items.len - 1];
    }
    if (n.args.len != 1) return error.ArgumentError;
    const count = try evalInt(n.args[0], env, allocator, writer);
    if (count < 0) return error.ArgumentError;
    const kept: usize = @min(@as(usize, @intCast(count)), list.items.len);
    const slice = if (is_first) list.items[0..kept] else list.items[list.items.len - kept ..];
    return .{ .array = array.copy(allocator, slice) catch return error.OutOfMemory };
}

/// Insertion sort using the block as a `<=>` comparator: it must return an
/// integer whose sign orders its two arguments.
fn sortWithBlock(items: []Value, closure: *value.Closure, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const key = items[i];
        var j = i;
        while (j > 0) {
            const order = try invokeClosureValues(closure, &.{ items[j - 1], key }, allocator, writer);
            const cmp = switch (order) {
                .integer => |v| v,
                else => return error.TypeMismatch,
            };
            if (cmp <= 0) break;
            items[j] = items[j - 1];
            j -= 1;
        }
        items[j] = key;
    }
}

//------------------------------------------------------------------------------
// Hash builtins
//------------------------------------------------------------------------------

/// The Hash builtin methods, dispatched by `evalHashCall`. Together these are
/// the 20 core Hash methods (see `fola_plan.md` Week 8).
const HashMethod = enum {
    index_read, // []
    index_write, // []=
    keys,
    values,
    each,
    each_key,
    each_value,
    has_key, // has_key? / key?
    has_value, // has_value? / value?
    delete,
    clear,
    merge,
    merge_in_place, // merge!
    to_a,
    to_h,
    length, // length / size
    empty, // empty?
    fetch,
    dig,
    except,
    all,
    any,
    none,
    one,
    count,
    group_by,
};

fn hashMethod(name: []const u8) ?HashMethod {
    const map = .{
        .{ "[]", HashMethod.index_read },
        .{ "[]=", HashMethod.index_write },
        .{ "keys", HashMethod.keys },
        .{ "values", HashMethod.values },
        .{ "each", HashMethod.each },
        .{ "each_key", HashMethod.each_key },
        .{ "each_value", HashMethod.each_value },
        .{ "has_key?", HashMethod.has_key },
        .{ "key?", HashMethod.has_key },
        .{ "has_value?", HashMethod.has_value },
        .{ "value?", HashMethod.has_value },
        .{ "delete", HashMethod.delete },
        .{ "clear", HashMethod.clear },
        .{ "merge", HashMethod.merge },
        .{ "merge!", HashMethod.merge_in_place },
        .{ "to_a", HashMethod.to_a },
        .{ "to_h", HashMethod.to_h },
        .{ "length", HashMethod.length },
        .{ "size", HashMethod.length },
        .{ "empty?", HashMethod.empty },
        .{ "fetch", HashMethod.fetch },
        .{ "dig", HashMethod.dig },
        .{ "except", HashMethod.except },
        .{ "all?", HashMethod.all },
        .{ "any?", HashMethod.any },
        .{ "none?", HashMethod.none },
        .{ "one?", HashMethod.one },
        .{ "count", HashMethod.count },
        .{ "group_by", HashMethod.group_by },
    };
    inline for (map) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    return null;
}

/// Translate a helper error from `hash.zig` (`hash.Error`) into the
/// evaluator's `EvalError` so it can propagate to the caller.
fn mapHashError(err: hash.Error) EvalError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TypeMismatch => error.TypeMismatch,
        error.ArgumentError => error.ArgumentError,
        error.KeyError => error.KeyError,
        error.IndexError => error.IndexError,
    };
}

/// Dispatch a Hash builtin method call (`h[:key]`, `h.keys`, `h.each { … }`,
/// `h.merge(other)`, …). Mutating methods (`[]=`, `delete`, `clear`, `merge!`)
/// operate on the shared backing map in place — visible through every alias,
/// matching Ruby. Pure operations (`keys`, `values`, `merge`, `to_a`, …)
/// return freshly allocated values. Blocks arrive as closures captured at the
/// call site and are invoked per entry via `invokeClosureValues`.
fn evalHashCall(table: *value.Hash, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const method = hashMethod(n.method) orelse return error.UnknownMethod;
    switch (method) {
        .index_read => {
            if (n.args.len != 1) return error.ArgumentError;
            const key = try eval(n.args[0], env, allocator, writer);
            const val = hash.get(table, allocator, key) catch |err| return mapHashError(err);
            return val orelse .{ .nil = {} };
        },
        .index_write => {
            if (n.args.len != 2) return error.ArgumentError;
            const key = try eval(n.args[0], env, allocator, writer);
            const val = try eval(n.args[1], env, allocator, writer);
            return hash.set(table, allocator, key, val) catch |err| return mapHashError(err);
        },
        .keys => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .array = hash.keys(allocator, table) catch return error.OutOfMemory };
        },
        .values => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .array = hash.values(allocator, table) catch return error.OutOfMemory };
        },
        .each => {
            const b = block orelse return error.NoBlockGiven;
            for (table.entries.keys(), table.entries.values()) |encoded, val| {
                _ = try invokeClosureValues(b, &.{ hash.decodeKey(encoded), val }, allocator, writer);
            }
            return .{ .hash = table };
        },
        .each_key => {
            const b = block orelse return error.NoBlockGiven;
            for (table.entries.keys()) |encoded| {
                _ = try invokeClosureValues(b, &.{hash.decodeKey(encoded)}, allocator, writer);
            }
            return .{ .hash = table };
        },
        .each_value => {
            const b = block orelse return error.NoBlockGiven;
            for (table.entries.values()) |val| {
                _ = try invokeClosureValues(b, &.{val}, allocator, writer);
            }
            return .{ .hash = table };
        },
        .has_key => {
            if (n.args.len != 1) return error.ArgumentError;
            const key = try eval(n.args[0], env, allocator, writer);
            return .{ .boolean = hash.hasKey(table, allocator, key) catch |err| return mapHashError(err) };
        },
        .has_value => {
            if (n.args.len != 1) return error.ArgumentError;
            const needle = try eval(n.args[0], env, allocator, writer);
            return .{ .boolean = hash.hasValue(table, needle) };
        },
        .delete => {
            if (n.args.len != 1) return error.ArgumentError;
            const key = try eval(n.args[0], env, allocator, writer);
            const val = hash.delete(table, allocator, key) catch |err| return mapHashError(err);
            return val orelse .{ .nil = {} };
        },
        .clear => {
            if (n.args.len != 0) return error.ArgumentError;
            hash.clear(table, allocator);
            return .{ .hash = table };
        },
        .merge => {
            if (n.args.len == 0) return error.ArgumentError;
            if (block) |b| {
                if (n.args.len != 1) return error.ArgumentError;
                return hashMergeWithBlock(table, n.args[0], b, env, allocator, writer);
            }
            var result: ?*value.Hash = null;
            for (n.args) |arg_node| {
                const other = switch (try eval(arg_node, env, allocator, writer)) {
                    .hash => |t| t,
                    else => return error.TypeMismatch,
                };
                if (result) |r| {
                    result = hash.merge(allocator, r, other) catch return error.OutOfMemory;
                } else {
                    result = hash.merge(allocator, table, other) catch return error.OutOfMemory;
                }
            }
            return .{ .hash = result.? };
        },
        .merge_in_place => {
            if (n.args.len == 0) return error.ArgumentError;
            if (block) |b| {
                if (n.args.len != 1) return error.ArgumentError;
                try hashMergeInPlaceWithBlock(table, n.args[0], b, env, allocator, writer);
                return .{ .hash = table };
            }
            for (n.args) |arg_node| {
                const other = switch (try eval(arg_node, env, allocator, writer)) {
                    .hash => |t| t,
                    else => return error.TypeMismatch,
                };
                hash.mergeInPlace(table, allocator, other) catch return error.OutOfMemory;
            }
            return .{ .hash = table };
        },
        .to_a => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .array = hash.toArray(allocator, table) catch return error.OutOfMemory };
        },
        .to_h => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .hash = table };
        },
        .length => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .integer = @intCast(hash.length(table)) };
        },
        .empty => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = hash.isEmpty(table) };
        },
        .fetch => {
            if (n.args.len == 0 or n.args.len > 2) return error.ArgumentError;
            const key = try eval(n.args[0], env, allocator, writer);
            const found = hash.get(table, allocator, key) catch |err| return mapHashError(err);
            if (found) |f| return f;
            if (block) |b| return invokeClosureValues(b, &.{key}, allocator, writer);
            if (n.args.len == 2) return try eval(n.args[1], env, allocator, writer);
            return hash.fetch(table, allocator, key) catch |err| return mapHashError(err);
        },
        .except => {
            const excluded = try evalArguments(n.args, env, allocator, writer);
            defer allocator.free(excluded);
            const result = hash.create(allocator) catch return error.OutOfMemory;
            for (table.entries.keys(), table.entries.values()) |encoded, val| {
                const key = hash.decodeKey(encoded);
                var skip = false;
                for (excluded) |candidate| if (key.equals(candidate)) {
                    skip = true;
                    break;
                };
                if (!skip) _ = hash.set(result, allocator, key, val) catch |err| return mapHashError(err);
            }
            return .{ .hash = result };
        },
        .all, .any, .none, .one => {
            if (n.args.len != 0) return error.ArgumentError;
            if (block) |b| {
                var matches: usize = 0;
                for (table.entries.keys(), table.entries.values()) |encoded, val| {
                    if ((try invokeClosureValues(b, &.{ hash.decodeKey(encoded), val }, allocator, writer)).isTruthy()) matches += 1;
                }
                return .{ .boolean = switch (method) {
                    .all => matches == table.entries.count(),
                    .any => matches > 0,
                    .none => matches == 0,
                    .one => matches == 1,
                    else => unreachable,
                } };
            }
            return .{ .boolean = switch (method) {
                .all => true,
                .any => table.entries.count() > 0,
                .none => table.entries.count() == 0,
                .one => table.entries.count() == 1,
                else => unreachable,
            } };
        },
        .count => {
            if (n.args.len != 0) return error.ArgumentError;
            if (block) |b| {
                var matches: i64 = 0;
                for (table.entries.keys(), table.entries.values()) |encoded, val| {
                    if ((try invokeClosureValues(b, &.{ hash.decodeKey(encoded), val }, allocator, writer)).isTruthy()) matches += 1;
                }
                return .{ .integer = matches };
            }
            return .{ .integer = @intCast(table.entries.count()) };
        },
        .group_by => {
            const b = block orelse return error.NoBlockGiven;
            if (n.args.len != 0) return error.ArgumentError;
            const result = hash.create(allocator) catch return error.OutOfMemory;
            for (table.entries.keys(), table.entries.values()) |encoded, val| {
                const key = try invokeClosureValues(b, &.{ hash.decodeKey(encoded), val }, allocator, writer);
                if (hash.get(result, allocator, key) catch |err| return mapHashError(err)) |existing| {
                    existing.array.append(allocator, .{ .array = try array.copy(allocator, &.{ hash.decodeKey(encoded), val }) }) catch return error.OutOfMemory;
                } else {
                    const bucket = array.create(allocator) catch return error.OutOfMemory;
                    bucket.append(allocator, .{ .array = try array.copy(allocator, &.{ hash.decodeKey(encoded), val }) }) catch return error.OutOfMemory;
                    _ = hash.set(result, allocator, key, .{ .array = bucket }) catch |err| return mapHashError(err);
                }
            }
            return .{ .hash = result };
        },
        .dig => {
            if (n.args.len == 0) return error.ArgumentError;
            const args = try evalArguments(n.args, env, allocator, writer);
            defer allocator.free(args);
            const val = hash.dig(allocator, table, args) catch |err| return mapHashError(err);
            return val orelse .{ .nil = {} };
        },
    }
}

/// `hash.merge(other) { |key, old, new| … }`: combine the two hashes with a
/// block that resolves conflicts (the block's result becomes the merged
/// value). Neither input is modified.
fn hashMergeWithBlock(table: *value.Hash, other_node: ast.Node, b: *value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const other = switch (try eval(other_node, env, allocator, writer)) {
        .hash => |t| t,
        else => return error.TypeMismatch,
    };
    const result = hash.create(allocator) catch return error.OutOfMemory;
    var it = table.entries.iterator();
    while (it.next()) |entry| {
        _ = hash.set(result, allocator, hash.decodeKey(entry.key_ptr.*), entry.value_ptr.*) catch |err| return mapHashError(err);
    }
    var other_it = other.entries.iterator();
    while (other_it.next()) |entry| {
        const key = hash.decodeKey(entry.key_ptr.*);
        const oldval = hash.get(result, allocator, key) catch |err| return mapHashError(err);
        const merged = if (oldval) |o| try invokeClosureValues(b, &.{ key, o, entry.value_ptr.* }, allocator, writer) else entry.value_ptr.*;
        _ = hash.set(result, allocator, key, merged) catch |err| return mapHashError(err);
    }
    return .{ .hash = result };
}

/// `hash.merge!(other) { |key, old, new| … }`: merge `other` into this hash in
/// place, using the block to resolve conflicts.
fn hashMergeInPlaceWithBlock(table: *value.Hash, other_node: ast.Node, b: *value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    const other = switch (try eval(other_node, env, allocator, writer)) {
        .hash => |t| t,
        else => return error.TypeMismatch,
    };
    var other_it = other.entries.iterator();
    while (other_it.next()) |entry| {
        const key = hash.decodeKey(entry.key_ptr.*);
        const oldval = hash.get(table, allocator, key) catch |err| return mapHashError(err);
        const merged = if (oldval) |o| try invokeClosureValues(b, &.{ key, o, entry.value_ptr.* }, allocator, writer) else entry.value_ptr.*;
        _ = hash.set(table, allocator, key, merged) catch |err| return mapHashError(err);
    }
}

//------------------------------------------------------------------------------
// String builtins
//------------------------------------------------------------------------------

/// The String builtin methods, dispatched by `evalStringCall`. Together these
/// are the 25 core String methods (see `fola_plan.md` Week 8). Strings are
/// immutable `[]const u8` slices, so every transforming method allocates a
/// fresh buffer; the `strip` family and `[]` reads return sub-slices.
const StringMethod = enum {
    index_read, // []
    index_write, // []=
    length, // length / size
    empty, // empty?
    bytes,
    bytesize,
    upcase,
    downcase,
    capitalize,
    strip,
    lstrip,
    rstrip,
    split,
    includes, // include?
    starts_with, // start_with?
    ends_with, // end_with?
    gsub,
    sub,
    scan,
    match,
    matches,
    match_index,
    tr,
    squeeze,
    reverse,
    clear,
    replace,
    to_i,
    to_f,
    to_s,
    inspect,
    intern,
    to_sym,
};

fn stringMethod(name: []const u8) ?StringMethod {
    const map = .{
        .{ "[]", StringMethod.index_read },
        .{ "[]=", StringMethod.index_write },
        .{ "length", StringMethod.length },
        .{ "size", StringMethod.length },
        .{ "empty?", StringMethod.empty },
        .{ "bytes", StringMethod.bytes },
        .{ "bytesize", StringMethod.bytesize },
        .{ "upcase", StringMethod.upcase },
        .{ "downcase", StringMethod.downcase },
        .{ "capitalize", StringMethod.capitalize },
        .{ "strip", StringMethod.strip },
        .{ "lstrip", StringMethod.lstrip },
        .{ "rstrip", StringMethod.rstrip },
        .{ "split", StringMethod.split },
        .{ "include?", StringMethod.includes },
        .{ "start_with?", StringMethod.starts_with },
        .{ "end_with?", StringMethod.ends_with },
        .{ "gsub", StringMethod.gsub },
        .{ "sub", StringMethod.sub },
        .{ "scan", StringMethod.scan },
        .{ "match", StringMethod.match },
        .{ "match?", StringMethod.matches },
        .{ "=~", StringMethod.match_index },
        .{ "tr", StringMethod.tr },
        .{ "tr!", StringMethod.tr },
        .{ "squeeze", StringMethod.squeeze },
        .{ "reverse", StringMethod.reverse },
        .{ "clear", StringMethod.clear },
        .{ "replace", StringMethod.replace },
        .{ "to_i", StringMethod.to_i },
        .{ "to_f", StringMethod.to_f },
        .{ "to_s", StringMethod.to_s },
        .{ "inspect", StringMethod.inspect },
        .{ "intern", StringMethod.intern },
        .{ "to_sym", StringMethod.to_sym },
    };
    inline for (map) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    return null;
}

fn mapStringError(err: string.Error) EvalError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TypeMismatch => error.TypeMismatch,
        error.ArgumentError => error.ArgumentError,
        error.IndexError => error.IndexError,
    };
}

/// Evaluate a string argument, or fail on a non-string value.
fn evalStringArg(node: ast.Node, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError![]const u8 {
    return switch (try eval(node, env, allocator, writer)) {
        .string => |s| s,
        else => error.TypeMismatch,
    };
}

/// Dispatch a String builtin method call (`"abc".upcase`, `"a,b".split(",")`,
/// `s[0]`, `s.gsub("o", "0") { … }`, …). Pure transforms allocate new
/// buffers; `strip`/`lstrip`/`rstrip` and `[]` reads return sub-slices into
/// the receiver; `gsub`/`sub` accept a string replacement or a block.
fn evalStringCall(s: []const u8, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (std.mem.eql(u8, n.method, "<=>")) {
        if (n.args.len != 1) return error.ArgumentError;
        const other = try eval(n.args[0], env, allocator, writer);
        return .{ .integer = switch ((Value{ .string = s }).compare(other) catch return error.TypeMismatch) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        } };
    }
    const method = stringMethod(n.method) orelse return error.UnknownMethod;
    switch (method) {
        .index_read => {
            if (n.args.len == 1) {
                const index = try evalInt(n.args[0], env, allocator, writer);
                const ch = string.charAt(s, index) orelse return .{ .nil = {} };
                return .{ .string = ch };
            }
            if (n.args.len == 2) {
                const start = try evalInt(n.args[0], env, allocator, writer);
                const count = try evalInt(n.args[1], env, allocator, writer);
                const region = string.slice(s, start, count) orelse return .{ .nil = {} };
                return .{ .string = region };
            }
            return error.ArgumentError;
        },
        .index_write => {
            // `s[i] = v` (2 args) or `s[start, len] = v` (3 args). The
            // receiver is immutable, so the rebuilt string is discarded and
            // the expression evaluates to the assigned value, matching Ruby.
            if (n.args.len == 2) {
                const index = try evalInt(n.args[0], env, allocator, writer);
                const val = try evalStringArg(n.args[1], env, allocator, writer);
                const buf = string.sliceSet(allocator, s, index, 1, val) catch |err| return mapStringError(err);
                allocator.free(buf);
                return .{ .string = val };
            }
            if (n.args.len == 3) {
                const start = try evalInt(n.args[0], env, allocator, writer);
                const count = try evalInt(n.args[1], env, allocator, writer);
                const val = try evalStringArg(n.args[2], env, allocator, writer);
                const buf = string.sliceSet(allocator, s, start, count, val) catch |err| return mapStringError(err);
                allocator.free(buf);
                return .{ .string = val };
            }
            return error.ArgumentError;
        },
        .length => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .integer = @intCast(string.length(s)) };
        },
        .empty => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = string.isEmpty(s) };
        },
        .bytes => {
            if (n.args.len != 0) return error.ArgumentError;
            const result = string.bytes(allocator, s) catch |err| return mapStringError(err);
            return .{ .array = result };
        },
        .bytesize => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .integer = @intCast(string.bytesize(s)) };
        },
        .upcase => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .string = string.upcase(allocator, s) catch return error.OutOfMemory };
        },
        .downcase => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .string = string.downcase(allocator, s) catch return error.OutOfMemory };
        },
        .capitalize => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .string = string.capitalize(allocator, s) catch return error.OutOfMemory };
        },
        .strip => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .string = string.strip(s) };
        },
        .lstrip => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .string = string.lstrip(s) };
        },
        .rstrip => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .string = string.rstrip(s) };
        },
        .split => {
            if (n.args.len > 2) return error.ArgumentError;
            var separator: ?[]const u8 = null;
            if (n.args.len >= 1) {
                separator = switch (try eval(n.args[0], env, allocator, writer)) {
                    .string => |sep| sep,
                    .nil => null,
                    else => return error.TypeMismatch,
                };
            }
            var limit: i64 = 0;
            if (n.args.len == 2) {
                limit = switch (try eval(n.args[1], env, allocator, writer)) {
                    .integer => |v| v,
                    else => return error.TypeMismatch,
                };
            }
            const result = string.split(allocator, s, separator, limit) catch |err| return mapStringError(err);
            return .{ .array = result };
        },
        .includes => {
            if (n.args.len != 1) return error.ArgumentError;
            const needle = try evalStringArg(n.args[0], env, allocator, writer);
            return .{ .boolean = string.includes(s, needle) };
        },
        .starts_with => {
            // `"abc".start_with?` (no args) is `false`, matching Ruby.
            if (n.args.len == 0) return .{ .boolean = false };
            const args = try evalArguments(n.args, env, allocator, writer);
            defer allocator.free(args);
            for (args) |a| {
                const prefix = switch (a) {
                    .string => |v| v,
                    else => return error.TypeMismatch,
                };
                if (string.startsWith(s, prefix)) return .{ .boolean = true };
            }
            return .{ .boolean = false };
        },
        .ends_with => {
            if (n.args.len == 0) return .{ .boolean = false };
            const args = try evalArguments(n.args, env, allocator, writer);
            defer allocator.free(args);
            for (args) |a| {
                const suffix = switch (a) {
                    .string => |v| v,
                    else => return error.TypeMismatch,
                };
                if (string.endsWith(s, suffix)) return .{ .boolean = true };
            }
            return .{ .boolean = false };
        },
        .gsub => {
            if (n.args.len == 0 or n.args.len > 2) return error.ArgumentError;
            const pattern_value = try eval(n.args[0], env, allocator, writer);
            const pattern = try regexpPattern(pattern_value, env);
            if (pattern_value == .object) {
                if (block) |b| return regexGsubWithBlock(s, pattern, b, allocator, writer);
                if (n.args.len != 2) return error.ArgumentError;
                const replacement = try evalStringArg(n.args[1], env, allocator, writer);
                return .{ .string = try regexGsub(s, pattern, replacement, allocator) };
            }
            if (block) |b| return gsubWithBlock(s, pattern, b, allocator, writer);
            if (n.args.len != 2) return error.ArgumentError;
            const replacement = try evalStringArg(n.args[1], env, allocator, writer);
            const buf = string.gsub(allocator, s, pattern, replacement) catch |err| return mapStringError(err);
            return .{ .string = buf };
        },
        .scan => {
            if (n.args.len != 1) return error.ArgumentError;
            const pattern = try evalStringArg(n.args[0], env, allocator, writer);
            const result = string.scan(allocator, s, pattern) catch return error.OutOfMemory;
            if (block != null) {
                const b = block.?;
                var i: usize = 0;
                while (i < result.items.len) : (i += 1) _ = try invokeClosureValues(b, &.{result.items[i]}, allocator, writer);
                return .{ .string = s };
            }
            return .{ .array = result };
        },
        .match => {
            if (n.args.len != 1) return error.ArgumentError;
            const pattern = try regexpPattern(try eval(n.args[0], env, allocator, writer), env);
            const found = regexp.Regexp.init(pattern).matchData(s) orelse return .{ .nil = {} };
            return try makeMatchData(found, env, allocator);
        },
        .matches => {
            if (n.args.len != 1) return error.ArgumentError;
            const pattern = try regexpPattern(try eval(n.args[0], env, allocator, writer), env);
            return .{ .boolean = regexp.Regexp.init(pattern).matches(s) };
        },
        .match_index => {
            if (n.args.len != 1) return error.ArgumentError;
            const pattern = try regexpPattern(try eval(n.args[0], env, allocator, writer), env);
            const found = regexp.Regexp.init(pattern).matchData(s) orelse return .{ .nil = {} };
            return .{ .integer = @intCast(found.begin(0).?) };
        },
        .tr => {
            if (n.args.len != 2) return error.ArgumentError;
            const from = try evalStringArg(n.args[0], env, allocator, writer);
            const to = try evalStringArg(n.args[1], env, allocator, writer);
            return .{ .string = string.tr(allocator, s, from, to) catch return error.OutOfMemory };
        },
        .squeeze => {
            if (n.args.len > 1) return error.ArgumentError;
            const chars = if (n.args.len == 1) try evalStringArg(n.args[0], env, allocator, writer) else null;
            return .{ .string = string.squeeze(allocator, s, chars) catch return error.OutOfMemory };
        },
        .sub => {
            if (n.args.len == 0 or n.args.len > 2) return error.ArgumentError;
            const pattern = try evalStringArg(n.args[0], env, allocator, writer);
            if (block) |b| return subWithBlock(s, pattern, b, allocator, writer);
            if (n.args.len != 2) return error.ArgumentError;
            const replacement = try evalStringArg(n.args[1], env, allocator, writer);
            const buf = string.sub(allocator, s, pattern, replacement) catch |err| return mapStringError(err);
            return .{ .string = buf };
        },
        .reverse => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .string = string.reverse(allocator, s) catch return error.OutOfMemory };
        },
        .clear => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .string = string.clear(s) };
        },
        .replace => {
            if (n.args.len != 1) return error.ArgumentError;
            const replacement = try evalStringArg(n.args[0], env, allocator, writer);
            return .{ .string = string.replace(s, replacement) };
        },
        .to_i => {
            if (n.args.len > 1) return error.ArgumentError;
            var base: ?i64 = null;
            if (n.args.len == 1) {
                base = switch (try eval(n.args[0], env, allocator, writer)) {
                    .integer => |v| v,
                    else => return error.TypeMismatch,
                };
                if (base.? < 0 or base.? > 36) return error.ArgumentError;
            }
            return .{ .integer = string.toInt(s, base) };
        },
        .to_f => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .float = string.toFloat(s) };
        },
        .to_s => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .string = s };
        },
        .inspect => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .string = string.inspect(allocator, s) catch return error.OutOfMemory };
        },
        .intern => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .symbol = s };
        },
        .to_sym => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .symbol = s };
        },
    }
}

fn evalSymbolCall(s: []const u8, n: *ast.CallNode) EvalError!Value {
    if (n.args.len != 0) return error.ArgumentError;
    if (std.mem.eql(u8, n.method, "to_s") or std.mem.eql(u8, n.method, "to_str")) return .{ .string = s };
    if (std.mem.eql(u8, n.method, "to_sym") or std.mem.eql(u8, n.method, "intern")) return .{ .symbol = s };
    return error.UnknownMethod;
}

/// `s.gsub(pattern) { |m| … }`: replace every occurrence of the literal
/// `pattern` with the block's (string) result.
fn gsubWithBlock(s: []const u8, pattern: []const u8, b: *value.Closure, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (pattern.len == 0) return error.ArgumentError;
    var out: std.Io.Writer.Allocating = .init(allocator);
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, s, start, pattern)) |found| {
        out.writer.writeAll(s[start..found]) catch return error.OutOfMemory;
        const rep = try invokeClosureValues(b, &.{.{ .string = s[found .. found + pattern.len] }}, allocator, writer);
        const rep_s: []const u8 = switch (rep) {
            .string => |v| v,
            else => return error.TypeMismatch,
        };
        out.writer.writeAll(rep_s) catch return error.OutOfMemory;
        start = found + pattern.len;
    }
    out.writer.writeAll(s[start..]) catch return error.OutOfMemory;
    const buf = out.toOwnedSlice() catch return error.OutOfMemory;
    return .{ .string = buf };
}

fn regexGsub(s: []const u8, pattern: []const u8, replacement: []const u8, allocator: std.mem.Allocator) EvalError![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    var cursor: usize = 0;
    var search: usize = 0;
    while (search <= s.len) {
        const data = regexp.Regexp.init(pattern).matchFrom(s, search) orelse break;
        const start = data.begin(0).?;
        const end = data.end(0).?;
        out.writer.writeAll(s[cursor..start]) catch return error.OutOfMemory;
        var i: usize = 0;
        while (i < replacement.len) : (i += 1) {
            if (replacement[i] == '\\' and i + 1 < replacement.len) {
                i += 1;
                if (replacement[i] >= '0' and replacement[i] <= '9') {
                    out.writer.writeAll(data.get(replacement[i] - '0') orelse "") catch return error.OutOfMemory;
                } else {
                    out.writer.writeByte(replacement[i]) catch return error.OutOfMemory;
                }
            } else out.writer.writeByte(replacement[i]) catch return error.OutOfMemory;
        }
        cursor = end;
        search = if (end == start) end + 1 else end;
    }
    out.writer.writeAll(s[cursor..]) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn regexGsubWithBlock(s: []const u8, pattern: []const u8, block: *value.Closure, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    var out: std.Io.Writer.Allocating = .init(allocator);
    var cursor: usize = 0;
    var search: usize = 0;
    while (search <= s.len) {
        const data = regexp.Regexp.init(pattern).matchFrom(s, search) orelse break;
        const start = data.begin(0).?;
        const end = data.end(0).?;
        out.writer.writeAll(s[cursor..start]) catch return error.OutOfMemory;
        const rep = try invokeClosureValues(block, &.{.{ .string = data.get(0).? }}, allocator, writer);
        if (rep != .string) return error.TypeMismatch;
        out.writer.writeAll(rep.string) catch return error.OutOfMemory;
        cursor = end;
        search = if (end == start) end + 1 else end;
    }
    out.writer.writeAll(s[cursor..]) catch return error.OutOfMemory;
    return .{ .string = out.toOwnedSlice() catch return error.OutOfMemory };
}

/// `s.sub(pattern) { |m| … }`: replace only the first occurrence with the
/// block's (string) result. No match leaves the receiver untouched.
fn subWithBlock(s: []const u8, pattern: []const u8, b: *value.Closure, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (pattern.len == 0) return error.ArgumentError;
    const found = std.mem.indexOf(u8, s, pattern) orelse return .{ .string = s };
    const rep = try invokeClosureValues(b, &.{.{ .string = s[found .. found + pattern.len] }}, allocator, writer);
    const rep_s: []const u8 = switch (rep) {
        .string => |v| v,
        else => return error.TypeMismatch,
    };
    const buf = try allocator.alloc(u8, s.len - pattern.len + rep_s.len);
    @memcpy(buf[0..found], s[0..found]);
    @memcpy(buf[found .. found + rep_s.len], rep_s);
    @memcpy(buf[found + rep_s.len ..], s[found + pattern.len ..]);
    return .{ .string = buf };
}

const IntegerMethod = enum {
    to_i,
    to_f,
    to_s,
    to_sym,
    chr,
    ord,
    ceil,
    floor,
    truncate,
    round,
    abs,
    even,
    odd,
    zero,
    nonzero,
    positive,
    negative,
    finite,
    infinite,
    nan,
    succ,
    pred,
    upto,
    downto,
    times,
    step,
    gcd,
    lcm,
    divmod,
    fdiv,
    modulo,
    remainder,
    div,
};

fn integerMethod(name: []const u8) ?IntegerMethod {
    const map = .{
        .{ "to_i", IntegerMethod.to_i },
        .{ "to_int", IntegerMethod.to_i },
        .{ "to_f", IntegerMethod.to_f },
        .{ "to_s", IntegerMethod.to_s },
        .{ "to_sym", IntegerMethod.to_sym },
        .{ "chr", IntegerMethod.chr },
        .{ "ord", IntegerMethod.ord },
        .{ "ceil", IntegerMethod.ceil },
        .{ "floor", IntegerMethod.floor },
        .{ "truncate", IntegerMethod.truncate },
        .{ "round", IntegerMethod.round },
        .{ "abs", IntegerMethod.abs },
        .{ "magnitude", IntegerMethod.abs },
        .{ "even?", IntegerMethod.even },
        .{ "odd?", IntegerMethod.odd },
        .{ "zero?", IntegerMethod.zero },
        .{ "nonzero?", IntegerMethod.nonzero },
        .{ "positive?", IntegerMethod.positive },
        .{ "negative?", IntegerMethod.negative },
        .{ "finite?", IntegerMethod.finite },
        .{ "infinite?", IntegerMethod.infinite },
        .{ "nan?", IntegerMethod.nan },
        .{ "succ", IntegerMethod.succ },
        .{ "next", IntegerMethod.succ },
        .{ "pred", IntegerMethod.pred },
        .{ "upto", IntegerMethod.upto },
        .{ "downto", IntegerMethod.downto },
        .{ "times", IntegerMethod.times },
        .{ "step", IntegerMethod.step },
        .{ "gcd", IntegerMethod.gcd },
        .{ "lcm", IntegerMethod.lcm },
        .{ "divmod", IntegerMethod.divmod },
        .{ "fdiv", IntegerMethod.fdiv },
        .{ "modulo", IntegerMethod.modulo },
        .{ "remainder", IntegerMethod.remainder },
        .{ "div", IntegerMethod.div },
    };
    inline for (map) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    return null;
}

const RoundMode = enum { ceil, floor, truncate, round };

/// `ceil`/`floor`/`truncate`/`round` with an optional negative `ndigits`
/// (e.g. `1234.round(-2) == 1200`). A non-negative `ndigits` is a no-op —
/// an Integer has no fractional digits to round away.
fn evalIntegerRound(v: i64, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer, mode: RoundMode) EvalError!Value {
    if (n.args.len > 1) return error.ArgumentError;
    const ndigits: i64 = if (n.args.len == 1) try evalInt(n.args[0], env, allocator, writer) else 0;
    if (ndigits >= 0) return .{ .integer = v };
    const digits: u6 = @intCast(-ndigits);
    const p = std.math.pow(i64, 10, digits);
    const q = @divFloor(v, p);
    const rem = v - q * p; // 0 <= rem < p
    const result: i64 = switch (mode) {
        .floor => q * p,
        .ceil => if (rem == 0) q * p else (q + 1) * p,
        .truncate => if (v < 0) (if (rem == 0) q * p else (q + 1) * p) else q * p,
        .round => if (rem * 2 >= p) (q + 1) * p else q * p,
    };
    return .{ .integer = result };
}

/// `to_s`/`to_s(base)`: base defaults to 10 (plain decimal formatting);
/// any other base 2-36 goes through `intToStringBase`.
fn evalIntegerToS(v: i64, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (n.args.len > 1) return error.ArgumentError;
    const base: u8 = if (n.args.len == 1) blk: {
        const b = try evalInt(n.args[0], env, allocator, writer);
        if (b < 2 or b > 36) return error.ArgumentError;
        break :blk @intCast(b);
    } else 10;
    if (base == 10) {
        const s = std.fmt.allocPrint(allocator, "{d}", .{v}) catch return error.OutOfMemory;
        return .{ .string = s };
    }
    return .{ .string = intToStringBase(allocator, v, base) catch return error.OutOfMemory };
}

fn intToStringBase(allocator: std.mem.Allocator, v: i64, base: u8) ![]u8 {
    const digits = "0123456789abcdefghijklmnopqrstuvwxyz";
    var buf: [70]u8 = undefined;
    var i: usize = buf.len;
    var rest: u64 = @abs(v);
    if (rest == 0) {
        i -= 1;
        buf[i] = '0';
    }
    while (rest > 0) {
        i -= 1;
        buf[i] = digits[@intCast(rest % base)];
        rest /= base;
    }
    if (v < 0) {
        i -= 1;
        buf[i] = '-';
    }
    return allocator.dupe(u8, buf[i..]);
}

/// Dispatch an Integer builtin method call (`5.times { … }`, `10.gcd(4)`,
/// `(-3).abs`, …). `receiver` is either `.integer` or `.big_integer`; the
/// latter only supports the subset that doesn't need i64-range arithmetic
/// (see `evalBigIntegerCall`).
fn evalIntegerCall(receiver: Value, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (std.mem.eql(u8, n.method, "<=>")) {
        if (n.args.len != 1) return error.ArgumentError;
        const other = try eval(n.args[0], env, allocator, writer);
        return .{ .integer = switch (receiver.compare(other) catch return error.TypeMismatch) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        } };
    }
    const method = integerMethod(n.method) orelse return error.UnknownMethod;
    if (receiver == .big_integer) return evalBigIntegerCall(receiver.big_integer, method, n, allocator);
    const v = receiver.integer;

    switch (method) {
        .to_i => return .{ .integer = v },
        .to_f => return .{ .float = @floatFromInt(v) },
        .to_s => return evalIntegerToS(v, n, env, allocator, writer),
        .to_sym => {
            if (n.args.len != 0) return error.ArgumentError;
            const s = std.fmt.allocPrint(allocator, "{d}", .{v}) catch return error.OutOfMemory;
            return .{ .symbol = s };
        },
        .chr => {
            if (n.args.len != 0) return error.ArgumentError;
            if (v < 0 or v > 255) return error.ArgumentError;
            const buf = allocator.alloc(u8, 1) catch return error.OutOfMemory;
            buf[0] = @intCast(v);
            return .{ .string = buf };
        },
        .ord => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .integer = v };
        },
        .ceil => return evalIntegerRound(v, n, env, allocator, writer, .ceil),
        .floor => return evalIntegerRound(v, n, env, allocator, writer, .floor),
        .truncate => return evalIntegerRound(v, n, env, allocator, writer, .truncate),
        .round => return evalIntegerRound(v, n, env, allocator, writer, .round),
        .abs => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .integer = if (v < 0) -v else v };
        },
        .even => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = @mod(v, 2) == 0 };
        },
        .odd => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = @mod(v, 2) != 0 };
        },
        .zero => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = v == 0 };
        },
        .nonzero => {
            if (n.args.len != 0) return error.ArgumentError;
            return if (v == 0) .{ .nil = {} } else .{ .integer = v };
        },
        .positive => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = v > 0 };
        },
        .negative => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = v < 0 };
        },
        .finite => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = true };
        },
        .infinite => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .nil = {} };
        },
        .nan => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = false };
        },
        .succ => return (Value{ .integer = v }).add(.{ .integer = 1 }, allocator) catch |err| mapOpError(err),
        .pred => return (Value{ .integer = v }).sub(.{ .integer = 1 }, allocator) catch |err| mapOpError(err),
        .upto => {
            if (n.args.len != 1) return error.ArgumentError;
            const limit = try evalInt(n.args[0], env, allocator, writer);
            const b = block orelse return error.NoBlockGiven;
            var i = v;
            while (i <= limit) : (i += 1) _ = try invokeClosureValues(b, &.{.{ .integer = i }}, allocator, writer);
            return .{ .integer = v };
        },
        .downto => {
            if (n.args.len != 1) return error.ArgumentError;
            const limit = try evalInt(n.args[0], env, allocator, writer);
            const b = block orelse return error.NoBlockGiven;
            var i = v;
            while (i >= limit) : (i -= 1) _ = try invokeClosureValues(b, &.{.{ .integer = i }}, allocator, writer);
            return .{ .integer = v };
        },
        .times => {
            if (n.args.len != 0) return error.ArgumentError;
            const b = block orelse {
                // Without a block, `n.times` enumerates `0...n`; there is no
                // general Enumerator, so hand back the Array it would yield.
                const list = array.create(allocator) catch return error.OutOfMemory;
                var i: i64 = 0;
                while (i < v) : (i += 1) list.append(allocator, .{ .integer = i }) catch return error.OutOfMemory;
                return .{ .array = list };
            };
            var i: i64 = 0;
            while (i < v) : (i += 1) _ = try invokeClosureValues(b, &.{.{ .integer = i }}, allocator, writer);
            return .{ .integer = v };
        },
        .step => {
            if (n.args.len < 1 or n.args.len > 2) return error.ArgumentError;
            const limit = try evalInt(n.args[0], env, allocator, writer);
            const stride: i64 = if (n.args.len == 2) try evalInt(n.args[1], env, allocator, writer) else 1;
            if (stride == 0) return error.ArgumentError;
            const b = block orelse return error.NoBlockGiven;
            var i = v;
            if (stride > 0) {
                while (i <= limit) : (i += stride) _ = try invokeClosureValues(b, &.{.{ .integer = i }}, allocator, writer);
            } else {
                while (i >= limit) : (i += stride) _ = try invokeClosureValues(b, &.{.{ .integer = i }}, allocator, writer);
            }
            return .{ .integer = v };
        },
        .gcd => {
            if (n.args.len != 1) return error.ArgumentError;
            const other = try evalInt(n.args[0], env, allocator, writer);
            const g: u64 = std.math.gcd(@abs(v), @abs(other));
            return .{ .integer = @intCast(g) };
        },
        .lcm => {
            if (n.args.len != 1) return error.ArgumentError;
            const other = try evalInt(n.args[0], env, allocator, writer);
            if (v == 0 or other == 0) return .{ .integer = 0 };
            const av: u64 = @abs(v);
            const ao: u64 = @abs(other);
            const g: u64 = std.math.gcd(av, ao);
            return .{ .integer = @intCast((av / g) * ao) };
        },
        .divmod => {
            if (n.args.len != 1) return error.ArgumentError;
            const other = try evalInt(n.args[0], env, allocator, writer);
            if (other == 0) return error.DivisionByZero;
            const q = @divFloor(v, other);
            const r = @mod(v, other);
            const result = array.create(allocator) catch return error.OutOfMemory;
            result.append(allocator, .{ .integer = q }) catch return error.OutOfMemory;
            result.append(allocator, .{ .integer = r }) catch return error.OutOfMemory;
            return .{ .array = result };
        },
        .fdiv => {
            if (n.args.len != 1) return error.ArgumentError;
            const other = try eval(n.args[0], env, allocator, writer);
            const other_f: f64 = switch (other) {
                .integer => |o| @floatFromInt(o),
                .float => |o| o,
                else => return error.TypeMismatch,
            };
            return .{ .float = @as(f64, @floatFromInt(v)) / other_f };
        },
        .modulo => {
            if (n.args.len != 1) return error.ArgumentError;
            const other = try eval(n.args[0], env, allocator, writer);
            return (Value{ .integer = v }).mod(other, allocator) catch |err| mapOpError(err);
        },
        .remainder => {
            if (n.args.len != 1) return error.ArgumentError;
            const other = try evalInt(n.args[0], env, allocator, writer);
            if (other == 0) return error.DivisionByZero;
            return .{ .integer = @rem(v, other) };
        },
        .div => {
            if (n.args.len != 1) return error.ArgumentError;
            const other = try evalInt(n.args[0], env, allocator, writer);
            if (other == 0) return error.DivisionByZero;
            return .{ .integer = @divFloor(v, other) };
        },
    }
}

/// The `big_integer` subset of Integer methods: everything that doesn't
/// require i64-range arithmetic (iteration, bitwise-adjacent helpers like
/// `chr`/`gcd`/`lcm`, …, which are astronomically unlikely to matter once a
/// value has overflowed into a bignum). Anything else reports
/// `UnknownMethod` so `evalReceiverCall` can still fall back to `Object`
/// builtins.
fn evalBigIntegerCall(bi: *value.BigInteger, method: IntegerMethod, n: *ast.CallNode, allocator: std.mem.Allocator) EvalError!Value {
    switch (method) {
        .to_i => return .{ .big_integer = bi },
        .to_f => {
            const f, _ = bi.managed.toFloat(f64, .nearest_even);
            return .{ .float = f };
        },
        .to_s => {
            if (n.args.len != 0) return error.ArgumentError;
            const s = bi.managed.toString(allocator, 10, .lower) catch return error.OutOfMemory;
            return .{ .string = s };
        },
        .abs => {
            if (n.args.len != 0) return error.ArgumentError;
            const result = allocator.create(value.BigInteger) catch return error.OutOfMemory;
            result.managed = std.math.big.int.Managed.init(allocator) catch return error.OutOfMemory;
            result.managed.copy(bi.managed.toConst()) catch return error.OutOfMemory;
            result.managed.abs();
            return .{ .big_integer = result };
        },
        .even => return .{ .boolean = bi.managed.isEven() },
        .odd => return .{ .boolean = bi.managed.isOdd() },
        .zero => return .{ .boolean = bi.managed.eqlZero() },
        .nonzero => return if (bi.managed.eqlZero()) .{ .nil = {} } else .{ .big_integer = bi },
        .positive => return .{ .boolean = !bi.managed.eqlZero() and bi.managed.isPositive() },
        .negative => return .{ .boolean = !bi.managed.eqlZero() and !bi.managed.isPositive() },
        .finite => return .{ .boolean = true },
        .infinite => return .{ .nil = {} },
        .nan => return .{ .boolean = false },
        .succ => return (Value{ .big_integer = bi }).add(.{ .integer = 1 }, allocator) catch |err| mapOpError(err),
        .pred => return (Value{ .big_integer = bi }).sub(.{ .integer = 1 }, allocator) catch |err| mapOpError(err),
        else => return error.UnknownMethod,
    }
}

const FloatMethod = enum {
    to_i,
    to_f,
    to_s,
    to_r,
    ceil,
    floor,
    truncate,
    round,
    abs,
    finite,
    infinite,
    nan,
    zero,
    nonzero,
    positive,
    negative,
    divmod,
    modulo,
    quo,
};

fn floatMethod(name: []const u8) ?FloatMethod {
    const map = .{
        .{ "to_i", FloatMethod.to_i },
        .{ "to_int", FloatMethod.to_i },
        .{ "to_f", FloatMethod.to_f },
        .{ "to_s", FloatMethod.to_s },
        .{ "to_r", FloatMethod.to_r },
        .{ "ceil", FloatMethod.ceil },
        .{ "floor", FloatMethod.floor },
        .{ "truncate", FloatMethod.truncate },
        .{ "round", FloatMethod.round },
        .{ "abs", FloatMethod.abs },
        .{ "magnitude", FloatMethod.abs },
        .{ "finite?", FloatMethod.finite },
        .{ "infinite?", FloatMethod.infinite },
        .{ "nan?", FloatMethod.nan },
        .{ "zero?", FloatMethod.zero },
        .{ "nonzero?", FloatMethod.nonzero },
        .{ "positive?", FloatMethod.positive },
        .{ "negative?", FloatMethod.negative },
        .{ "divmod", FloatMethod.divmod },
        .{ "modulo", FloatMethod.modulo },
        .{ "quo", FloatMethod.quo },
        .{ "fdiv", FloatMethod.quo },
    };
    inline for (map) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    return null;
}

fn applyRoundMode(x: f64, mode: RoundMode) f64 {
    return switch (mode) {
        .ceil => @ceil(x),
        .floor => @floor(x),
        .truncate => @trunc(x),
        .round => @round(x),
    };
}

/// `ceil`/`floor`/`truncate`/`round` with an optional `ndigits`. A
/// non-positive `ndigits` (the default) rounds to a whole number and
/// returns an `Integer`, matching Ruby; a positive `ndigits` rounds to that
/// many fractional digits and returns a `Float`.
fn evalFloatRound(v: f64, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer, mode: RoundMode) EvalError!Value {
    if (n.args.len > 1) return error.ArgumentError;
    const ndigits: i64 = if (n.args.len == 1) try evalInt(n.args[0], env, allocator, writer) else 0;
    if (ndigits <= 0) {
        var scaled = v;
        if (ndigits < 0) {
            const p = std.math.pow(f64, 10, @as(f64, @floatFromInt(-ndigits)));
            scaled = applyRoundMode(v / p, mode) * p;
        } else {
            scaled = applyRoundMode(v, mode);
        }
        if (!std.math.isFinite(scaled)) return error.TypeMismatch;
        return .{ .integer = @intFromFloat(@round(scaled)) };
    }
    const p = std.math.pow(f64, 10, @as(f64, @floatFromInt(ndigits)));
    return .{ .float = applyRoundMode(v * p, mode) / p };
}

/// `to_s`: always includes a decimal point (`5.0`, not `5`, matching Ruby),
/// with `Infinity`/`-Infinity`/`NaN` for the non-finite cases. `puts`/`print`
/// go through `writeValue` instead (which prints the shorter `"5"` form) —
/// see `writeValue` in this file for why that's left alone.
fn evalFloatToS(v: f64, allocator: std.mem.Allocator) EvalError!Value {
    if (std.math.isNan(v)) return .{ .string = "NaN" };
    if (std.math.isPositiveInf(v)) return .{ .string = "Infinity" };
    if (std.math.isNegativeInf(v)) return .{ .string = "-Infinity" };
    const digits = std.fmt.allocPrint(allocator, "{d}", .{v}) catch return error.OutOfMemory;
    if (std.mem.indexOfScalar(u8, digits, '.') != null) return .{ .string = digits };
    defer allocator.free(digits);
    return .{ .string = std.fmt.allocPrint(allocator, "{s}.0", .{digits}) catch return error.OutOfMemory };
}

/// `to_r`: the exact rational equal to `v`'s IEEE-754 bit pattern, as a
/// 2-element `[numerator, denominator]` `Array` (there's no dedicated
/// `Rational` value type yet). Every finite `f64` is exactly
/// `mantissa * 2^exponent` for some integer mantissa and (once reduced)
/// non-negative power-of-two denominator; `frexp` recovers that
/// decomposition directly. Denominators requiring more than 62 bits
/// (subnormal-adjacent values) aren't representable in an `i64` and report
/// `TypeMismatch`.
fn evalFloatToR(v: f64, allocator: std.mem.Allocator) EvalError!Value {
    if (!std.math.isFinite(v)) return error.TypeMismatch;
    const result = array.create(allocator) catch return error.OutOfMemory;
    if (v == @trunc(v) and @abs(v) < 9.0e18) {
        const iv: i64 = @intFromFloat(v);
        result.append(allocator, .{ .integer = iv }) catch return error.OutOfMemory;
        result.append(allocator, .{ .integer = 1 }) catch return error.OutOfMemory;
        return .{ .array = result };
    }
    const fr = std.math.frexp(v);
    var mantissa: i64 = @intFromFloat(fr.significand * @as(f64, @floatFromInt(@as(i64, 1) << 53)));
    var shift: i64 = 53 - @as(i64, fr.exponent);
    while (mantissa != 0 and @mod(mantissa, 2) == 0 and shift > 0) {
        mantissa = @divExact(mantissa, 2);
        shift -= 1;
    }
    if (shift > 62 or shift < 0) return error.TypeMismatch;
    const denominator: i64 = @as(i64, 1) << @as(u6, @intCast(shift));
    result.append(allocator, .{ .integer = mantissa }) catch return error.OutOfMemory;
    result.append(allocator, .{ .integer = denominator }) catch return error.OutOfMemory;
    return .{ .array = result };
}

/// Dispatch a Float builtin method call (`3.5.ceil`, `1.0.fdiv(3)`,
/// `Float::INFINITY.infinite?`, …).
fn evalFloatCall(v: f64, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (std.mem.eql(u8, n.method, "<=>")) {
        if (n.args.len != 1) return error.ArgumentError;
        const other = try eval(n.args[0], env, allocator, writer);
        return .{ .integer = switch ((Value{ .float = v }).compare(other) catch return error.TypeMismatch) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        } };
    }
    const method = floatMethod(n.method) orelse return error.UnknownMethod;
    switch (method) {
        .to_i => {
            if (n.args.len != 0) return error.ArgumentError;
            if (!std.math.isFinite(v)) return error.TypeMismatch;
            return .{ .integer = @intFromFloat(@trunc(v)) };
        },
        .to_f => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .float = v };
        },
        .to_s => {
            if (n.args.len != 0) return error.ArgumentError;
            return evalFloatToS(v, allocator);
        },
        .to_r => {
            if (n.args.len != 0) return error.ArgumentError;
            return evalFloatToR(v, allocator);
        },
        .ceil => return evalFloatRound(v, n, env, allocator, writer, .ceil),
        .floor => return evalFloatRound(v, n, env, allocator, writer, .floor),
        .truncate => return evalFloatRound(v, n, env, allocator, writer, .truncate),
        .round => return evalFloatRound(v, n, env, allocator, writer, .round),
        .abs => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .float = @abs(v) };
        },
        .finite => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = std.math.isFinite(v) };
        },
        .infinite => {
            if (n.args.len != 0) return error.ArgumentError;
            if (std.math.isPositiveInf(v)) return .{ .integer = 1 };
            if (std.math.isNegativeInf(v)) return .{ .integer = -1 };
            return .{ .nil = {} };
        },
        .nan => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = std.math.isNan(v) };
        },
        .zero => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = v == 0 };
        },
        .nonzero => {
            if (n.args.len != 0) return error.ArgumentError;
            return if (v == 0) .{ .nil = {} } else .{ .float = v };
        },
        .positive => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = v > 0 };
        },
        .negative => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = v < 0 };
        },
        .divmod => {
            if (n.args.len != 1) return error.ArgumentError;
            const other = try evalNumericArg(n.args[0], env, allocator, writer);
            if (other == 0) return error.DivisionByZero;
            const q = @floor(v / other);
            const r = v - q * other;
            const result = array.create(allocator) catch return error.OutOfMemory;
            result.append(allocator, .{ .integer = @intFromFloat(q) }) catch return error.OutOfMemory;
            result.append(allocator, .{ .float = r }) catch return error.OutOfMemory;
            return .{ .array = result };
        },
        .modulo => {
            if (n.args.len != 1) return error.ArgumentError;
            const other = try eval(n.args[0], env, allocator, writer);
            return (Value{ .float = v }).mod(other, allocator) catch |err| mapOpError(err);
        },
        .quo => {
            if (n.args.len != 1) return error.ArgumentError;
            const other = try evalNumericArg(n.args[0], env, allocator, writer);
            if (other == 0) return error.DivisionByZero;
            return .{ .float = v / other };
        },
    }
}

fn findSingletonMethod(class_obj: *value.Class, name: []const u8) ?*value.UserFunction {
    var current: ?*value.Class = class_obj;
    while (current) |cls| {
        if (cls.singleton_methods.get(name)) |func| return func;
        current = cls.superclass;
    }
    return null;
}

fn findMethodByKind(class_obj: *value.Class, name: []const u8, kind: ast.MethodKind) ?*value.UserFunction {
    return if (kind == .singleton) findSingletonMethod(class_obj, name) else findMethod(class_obj, name);
}

/// Implement `Class.new`: allocate an instance (owned by the root
/// environment), invoke its `initialize` method if one is defined, and return
/// the new object. The return value of `initialize` is discarded — `new`
/// always yields the instance, matching Ruby.
fn evalNew(class_obj: *value.Class, n: *ast.CallNode, env: *Environment, block: ?*value.Closure, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (classInherits(class_obj, try getBuiltinClass(env.root(), allocator, "Exception"))) {
        if (n.args.len > 1) return error.ArgumentError;
        const message: []const u8 = if (n.args.len == 1) blk: {
            const arg = try eval(n.args[0], env, allocator, writer);
            if (arg != .string) return error.TypeMismatch;
            break :blk arg.string;
        } else class_obj.name;
        return buildException(env, allocator, class_obj, message);
    }
    const obj = try allocateInstance(class_obj, env, allocator);
    if (findMethod(class_obj, "initialize")) |init| {
        _ = try invokeFunction(init, n.args, block, .{ .object = obj }, env, allocator, writer);
    } else {
        var native_init = n.*;
        native_init.method = "initialize";
        _ = try evalExtensionCall(.{ .object = obj }, &native_init, env, allocator, writer);
    }
    return .{ .object = obj };
}

/// Allocate a bare instance of `class_obj`, owned by the root environment,
/// without invoking `initialize` — the part of `Class.new` that
/// `Class.allocate` needs on its own (see `evalClassIntrospection`).
fn allocateInstance(class_obj: *value.Class, env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Object {
    const obj = allocator.create(value.Object) catch return error.OutOfMemory;
    obj.* = .{ .class = class_obj, .ivars = .empty };
    env.root().registerObject(obj) catch return error.OutOfMemory;
    return obj;
}

/// Implement the `attr_reader`/`attr_writer`/`attr_accessor` macros called on
/// a class body: each symbol argument registers a synthesized getter and/or
/// setter method on the class's method table. Ruby's `attr_*` return value is
/// `nil`, matching Ruby.
fn evalAttrAccessor(class_obj: *value.Class, n: *ast.CallNode, allocator: std.mem.Allocator) EvalError!Value {
    const reader = std.mem.eql(u8, n.method, "attr_reader");
    const writer = std.mem.eql(u8, n.method, "attr_writer");
    const accessor = std.mem.eql(u8, n.method, "attr_accessor");

    for (n.args) |arg| {
        const name = switch (arg) {
            .symbol_literal => |sym| sym.value,
            else => return error.ArgumentError,
        };
        if (reader or accessor) {
            installAccessorGetter(class_obj, name, allocator) catch return error.OutOfMemory;
        }
        if (writer or accessor) {
            installAccessorSetter(class_obj, name, allocator) catch return error.OutOfMemory;
        }
    }
    return .{ .nil = {} };
}

/// The parameter name used by synthesized setters; shared (and never freed)
/// because it is a static slice.
const setter_param_name: []const u8 = "value";

/// Register the getter method `name` (no params, body reads `@name`) on
/// `class_node`'s method table. Owns the ivar name and body node via the
/// class's accessor lists.
fn installAccessorGetter(class_node: *value.Class, name: []const u8, allocator: std.mem.Allocator) !void {
    const ivar_key = std.fmt.allocPrint(allocator, "@{s}", .{name}) catch return error.OutOfMemory;
    try class_node.accessor_keys.append(allocator, ivar_key);

    const read_node = allocator.create(ast.InstanceVariableReadNode) catch return error.OutOfMemory;
    read_node.* = .{ .loc = ast.Location.none(), .name = ivar_key };
    try class_node.accessor_bodies.append(allocator, .{ .instance_variable_read = read_node });

    const func = allocator.create(value.UserFunction) catch return error.OutOfMemory;
    func.* = .{ .name = name, .params = &.{}, .body = .{ .instance_variable_read = read_node }, .owner = class_node };
    try class_node.methods.put(allocator, name, func);
}

/// Register the setter method `name=` (one param, body writes `@name`) on
/// `class_obj`'s method table. Owns the ivar name, setter method name, param
/// slice, and body nodes via the class's accessor lists.
fn installAccessorSetter(class_node: *value.Class, name: []const u8, allocator: std.mem.Allocator) !void {
    const ivar_key = std.fmt.allocPrint(allocator, "@{s}", .{name}) catch return error.OutOfMemory;
    try class_node.accessor_keys.append(allocator, ivar_key);
    const setter_key = std.fmt.allocPrint(allocator, "{s}=", .{name}) catch return error.OutOfMemory;
    try class_node.accessor_keys.append(allocator, setter_key);

    const params = allocator.alloc(ast.ParameterNode, 1) catch return error.OutOfMemory;
    params[0] = .{ .loc = ast.Location.none(), .name = setter_param_name, .default_value = null, .kind = .positional };
    try class_node.accessor_params.append(allocator, params);

    const param_read = allocator.create(ast.LocalVariableReadNode) catch return error.OutOfMemory;
    param_read.* = .{ .loc = ast.Location.none(), .name = setter_param_name };
    try class_node.accessor_bodies.append(allocator, .{ .local_variable_read = param_read });

    const write_node = allocator.create(ast.InstanceVariableWriteNode) catch return error.OutOfMemory;
    write_node.* = .{ .loc = ast.Location.none(), .name = ivar_key, .value = .{ .local_variable_read = param_read } };
    try class_node.accessor_bodies.append(allocator, .{ .instance_variable_write = write_node });

    const func = allocator.create(value.UserFunction) catch return error.OutOfMemory;
    func.* = .{ .name = setter_key, .params = params, .body = .{ .instance_variable_write = write_node }, .owner = class_node };
    try class_node.methods.put(allocator, setter_key, func);
}

/// Bind `arg_nodes` (evaluated against the caller's `env`) to `func`'s
/// positional parameters — falling back to each parameter's default value
/// when an argument is missing — then evaluate the method body in a fresh
/// scope parented on the root environment (methods don't close over the
/// caller's locals). `self_value`, if given, is exposed to the body as `self`
/// (enabling `@ivar` access). `block`, if given, is exposed to the method body
/// via `yield`. A `return` executed anywhere in the body (directly, or via a
/// non-local return from a yielded block) unwinds here and becomes the
/// call's result instead of propagating further.
fn invokeFunction(func: *value.UserFunction, arg_nodes: []ast.Node, block: ?*value.Closure, self_value: ?Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    // Most calls pass a few arguments: evaluate them into a stack buffer
    // instead of allocating. `args` only has to outlive this call either way.
    var buffer: [8]Value = undefined;
    if (arg_nodes.len <= buffer.len) {
        const args = buffer[0..arg_nodes.len];
        for (arg_nodes, 0..) |arg, i| args[i] = try eval(arg, env, allocator, writer);
        return invokeFunctionValues(func, args, block, self_value, env, allocator, writer);
    }
    const args = try evalArguments(arg_nodes, env, allocator, writer);
    defer allocator.free(args);
    return invokeFunctionValues(func, args, block, self_value, env, allocator, writer);
}

pub fn evalArguments(arg_nodes: []ast.Node, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError![]Value {
    const args = allocator.alloc(Value, arg_nodes.len) catch return error.OutOfMemory;
    errdefer allocator.free(args);
    for (arg_nodes, 0..) |arg, i| args[i] = try eval(arg, env, allocator, writer);
    return args;
}

fn invokeFunctionValues(func: *value.UserFunction, args: []const Value, block: ?*value.Closure, self_value: ?Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (args.len > func.params.len) return error.ArgumentError;
    const profile_token = profiler.enter(@intFromPtr(func), ProfileFunctionLabel{ .func = func });
    defer profiler.exit(profile_token);

    const call_env = Environment.create(allocator, env.root()) catch return error.OutOfMemory;
    defer call_env.release();
    call_env.call_frame = env.call_frame;

    var return_value: Value = .{ .nil = {} };
    call_env.return_slot = &return_value;
    call_env.current_block = block;
    call_env.current_function = func;
    call_env.current_args = args;
    if (self_value) |self_v| call_env.current_self = self_v;

    for (func.params, 0..) |param, i| {
        if (i < args.len) {
            call_env.set(param.name, args[i]) catch return error.OutOfMemory;
        } else if (param.default_value) |default| {
            const val = try eval(default, call_env, allocator, writer);
            call_env.set(param.name, val) catch return error.OutOfMemory;
        } else {
            return error.ArgumentError;
        }
    }

    if (eval(func.body, call_env, allocator, writer)) |v| {
        return v;
    } else |err| {
        if (err == error.Return) {
            const root_env = call_env.root();
            if (root_env.pending_return_target == &return_value) {
                root_env.pending_return_target = null;
                return return_value;
            }
        }
        return err;
    }
}

/// Invoke a block/closure: evaluate `arg_nodes` against the caller's `env`
/// and delegate to `invokeClosureValues`.
fn invokeClosure(closure: *value.Closure, arg_nodes: []ast.Node, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    var buffer: [8]Value = undefined;
    if (arg_nodes.len <= buffer.len) {
        const args = buffer[0..arg_nodes.len];
        for (arg_nodes, 0..) |arg, i| args[i] = try eval(arg, env, allocator, writer);
        return invokeClosureValues(closure, args, allocator, writer);
    }
    const args = try evalArguments(arg_nodes, env, allocator, writer);
    defer allocator.free(args);
    return invokeClosureValues(closure, args, allocator, writer);
}

/// Invoke a block/closure with already-evaluated argument values (used by
/// `yield` via `invokeClosure`, and by the Array iteration builtins which
/// yield runtime elements). Bind the values to the block's parameters —
/// Ruby blocks are arity-lenient, so missing arguments become `nil` (or
/// their default) and extra arguments are simply ignored — then evaluate
/// the block body in a fresh scope parented on the block's *captured*
/// lexical environment, making it a true closure over the locals visible
/// where the block literal was written.
pub fn invokeClosureValues(closure: *value.Closure, args: []const Value, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    return invokeClosureScoped(closure, args, null, null, allocator, writer);
}

/// `invokeClosureValues`, with `return_slot` (if any) receiving a `return`
/// from the block instead of the enclosing method's, and `self_value` (if
/// any) as `self` in the block, like `instance_exec`.
fn invokeClosureScoped(closure: *value.Closure, args: []const Value, self_value: ?Value, return_slot: ?*Value, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const captured_env: *Environment = @ptrCast(@alignCast(closure.env));
    const profile_token = profiler.enter(nodeKey(closure.body), ProfileBlockLabel{ .closure = closure, .env = captured_env });
    defer profiler.exit(profile_token);
    const block_env = Environment.create(allocator, captured_env) catch return error.OutOfMemory;
    defer block_env.release();
    block_env.call_frame = captured_env.call_frame;
    block_env.is_block = true;
    block_env.return_slot = return_slot;
    if (self_value) |self_v| block_env.current_self = self_v;

    for (closure.params, 0..) |param, i| {
        if (i < args.len) {
            block_env.set(param.name, args[i]) catch return error.OutOfMemory;
        } else if (param.default_value) |default| {
            const val = try eval(default, block_env, allocator, writer);
            block_env.set(param.name, val) catch return error.OutOfMemory;
        } else {
            block_env.set(param.name, .{ .nil = {} }) catch return error.OutOfMemory;
        }
    }

    return eval(closure.body, block_env, allocator, writer);
}

fn writeValue(writer: *std.Io.Writer, val: Value, allocator: std.mem.Allocator) !void {
    var status_buf: [64]u8 = undefined;
    switch (val) {
        .integer => |v| try writer.print("{d}", .{v}),
        .big_integer => |v| {
            const s = v.managed.toString(allocator, 10, .lower) catch return error.OutOfMemory;
            defer allocator.free(s);
            try writer.writeAll(s);
        },
        .float => |v| try writer.print("{d}", .{v}),
        .string => |v| try writer.writeAll(v),
        .symbol => |v| try writer.writeAll(v),
        .boolean => |v| try writer.writeAll(if (v) "true" else "false"),
        .nil => try writer.writeAll(""),
        .array => |list| try writeArrayValue(writer, list.items, allocator),
        .hash => |table| try writeHashValue(writer, table, allocator),
        .object => |o| if (jsRefOf(o)) |h|
            try writeJsText(writer, h, allocator, false)
        else if (pathnamePath(o)) |path|
            try writer.writeAll(path)
        else if (try uriObjectString(o, allocator)) |text|
            try writer.writeAll(text)
        else if (timeOf(o)) |m|
            try writer.writeAll(try times.toString(allocator, m, false))
        else if (dateOf(o)) |d|
            try writer.writeAll(try dateToString(allocator, d))
        else if (rationalOf(o)) |r|
            try writer.print("{d}/{d}", .{ r.numerator, r.denominator })
        else if (processStatusOf(o)) |status|
            try writer.writeAll(status.describe(&status_buf))
        else if (envTableOf(o) != null)
            try writer.writeAll("ENV")
        else if (try writeCollection(writer, o, allocator)) {} else try writer.print("#<{s}>", .{val.typeName()}),
        else => try writer.print("#<{s}>", .{val.typeName()}),
    }
}

/// Ruby-style array rendering for `puts`/`print` (e.g. `[1, "a", nil]`):
/// elements appear in `inspect` form — strings quoted, symbols
/// colon-prefixed, `nil` spelled out, nested arrays recursive.
fn writeArrayValue(writer: *std.Io.Writer, items: []const Value, allocator: std.mem.Allocator) error{ WriteFailed, OutOfMemory }!void {
    try writer.writeAll("[");
    for (items, 0..) |item, i| {
        if (i > 0) try writer.writeAll(", ");
        try writeInspectValue(writer, item, allocator);
    }
    try writer.writeAll("]");
}

pub fn writeInspectValue(writer: *std.Io.Writer, val: Value, allocator: std.mem.Allocator) error{ WriteFailed, OutOfMemory }!void {
    var status_buf: [64]u8 = undefined;
    switch (val) {
        .string => |v| try writer.print("\"{s}\"", .{v}),
        .symbol => |v| try writer.print(":{s}", .{v}),
        .nil => try writer.writeAll("nil"),
        .array => |list| try writeArrayValue(writer, list.items, allocator),
        .hash => |table| try writeHashValue(writer, table, allocator),
        .object => |o| if (jsRefOf(o)) |h|
            try writeJsText(writer, h, allocator, true)
        else if (pathnamePath(o)) |path|
            try writer.print("#<Pathname:{s}>", .{path})
        else if (try uriObjectString(o, allocator)) |text|
            try writer.print("#<{s} {s}>", .{ o.class.name, text })
        else if (try httpMessageInspect(o, allocator)) |text|
            try writer.writeAll(text)
        else if (try webInspect(o, allocator)) |text|
            try writer.writeAll(text)
        else if (try dbInspect(o, allocator)) |text|
            try writer.writeAll(text)
        else if (timeOf(o)) |m|
            try writer.writeAll(try times.toString(allocator, m, true))
        else if (dateOf(o)) |d|
            try writer.writeAll(try dateInspect(allocator, d))
        else if (rationalOf(o)) |r|
            try writer.print("({d}/{d})", .{ r.numerator, r.denominator })
        else if (processStatusOf(o)) |status|
            try writer.print("#<Process::Status: {s}>", .{status.describe(&status_buf)})
        else if (envTableOf(o)) |table|
            try writeHashValue(writer, table, allocator)
        else if (try writeCollection(writer, o, allocator)) {} else try writeValue(writer, val, allocator),
        else => try writeValue(writer, val, allocator),
    }
}

/// Ruby-style hash rendering for `puts`/`print` (e.g. `{:a=>1, "b"=>2}`):
/// each key and value appears in `inspect` form, pairs joined with `=>`, in
/// insertion order, with nested hashes/arrays rendering recursively.
fn writeHashValue(writer: *std.Io.Writer, table: *value.Hash, allocator: std.mem.Allocator) error{ WriteFailed, OutOfMemory }!void {
    try writer.writeAll("{");
    var it = table.entries.iterator();
    var first = true;
    while (it.next()) |entry| {
        if (!first) try writer.writeAll(", ");
        first = false;
        try writeInspectValue(writer, hash.decodeKey(entry.key_ptr.*), allocator);
        try writer.writeAll("=>");
        try writeInspectValue(writer, entry.value_ptr.*, allocator);
    }
    try writer.writeAll("}");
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

test "eval: if takes then branch when condition is truthy" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const node = ast.makeIf(arena, ast.makeTrue(arena), ast.makeString(arena, "yes"), &.{}, ast.makeString(arena, "no"));
    try std.testing.expectEqualStrings("yes", (try eval(node, &env, alloc, &w)).string);
}

test "eval: if falls through to else branch when condition is falsy" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const node = ast.makeIf(arena, ast.makeFalse(arena), ast.makeString(arena, "yes"), &.{}, ast.makeString(arena, "no"));
    try std.testing.expectEqualStrings("no", (try eval(node, &env, alloc, &w)).string);
}

test "eval: if with no else and falsy condition returns nil" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const node = ast.makeIf(arena, ast.makeNil(arena), ast.makeString(arena, "yes"), &.{}, null);
    try std.testing.expect((try eval(node, &env, alloc, &w)) == .nil);
}

test "eval: 1 > 0 acceptance case evaluates to yes" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const condition = ast.makeBinary(arena, .gt, ast.makeInteger(arena, 1), ast.makeInteger(arena, 0));
    const node = ast.makeIf(arena, condition, ast.makeString(arena, "yes"), &.{}, ast.makeString(arena, "no"));
    try std.testing.expectEqualStrings("yes", (try eval(node, &env, alloc, &w)).string);
}

test "eval: elsif chain picks the first truthy branch" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const elsif_branches = arena.alloc(ast.ElsifBranch, 2);
    elsif_branches[0] = .{ .loc = ast.Location.none(), .condition = ast.makeFalse(arena), .body = ast.makeInteger(arena, 1) };
    elsif_branches[1] = .{ .loc = ast.Location.none(), .condition = ast.makeTrue(arena), .body = ast.makeInteger(arena, 2) };

    const node = ast.makeIf(arena, ast.makeFalse(arena), ast.makeInteger(arena, 0), elsif_branches, ast.makeInteger(arena, 3));
    try std.testing.expectEqual(@as(i64, 2), (try eval(node, &env, alloc, &w)).integer);
}

test "eval: nested if inside an if branch" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const inner = ast.makeIf(arena, ast.makeTrue(arena), ast.makeString(arena, "inner-yes"), &.{}, ast.makeString(arena, "inner-no"));
    const outer = ast.makeIf(arena, ast.makeTrue(arena), inner, &.{}, ast.makeString(arena, "outer-no"));
    try std.testing.expectEqualStrings("inner-yes", (try eval(outer, &env, alloc, &w)).string);
}

test "eval: unless takes then branch when condition is falsy" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const node = ast.makeUnless(arena, ast.makeNil(arena), ast.makeString(arena, "yes"), ast.makeString(arena, "no"));
    try std.testing.expectEqualStrings("yes", (try eval(node, &env, alloc, &w)).string);
}

test "eval: unless falls through to else when condition is truthy" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const node = ast.makeUnless(arena, ast.makeTrue(arena), ast.makeString(arena, "yes"), ast.makeString(arena, "no"));
    try std.testing.expectEqualStrings("no", (try eval(node, &env, alloc, &w)).string);
}

test "eval: truthiness in if condition treats 0 and empty string as truthy" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const zero_if = ast.makeIf(arena, ast.makeInteger(arena, 0), ast.makeString(arena, "yes"), &.{}, ast.makeString(arena, "no"));
    try std.testing.expectEqualStrings("yes", (try eval(zero_if, &env, alloc, &w)).string);

    const empty_string_if = ast.makeIf(arena, ast.makeString(arena, ""), ast.makeString(arena, "yes"), &.{}, ast.makeString(arena, "no"));
    try std.testing.expectEqualStrings("yes", (try eval(empty_string_if, &env, alloc, &w)).string);

    const nil_if = ast.makeIf(arena, ast.makeNil(arena), ast.makeString(arena, "yes"), &.{}, ast.makeString(arena, "no"));
    try std.testing.expectEqualStrings("no", (try eval(nil_if, &env, alloc, &w)).string);

    const false_if = ast.makeIf(arena, ast.makeFalse(arena), ast.makeString(arena, "yes"), &.{}, ast.makeString(arena, "no"));
    try std.testing.expectEqualStrings("no", (try eval(false_if, &env, alloc, &w)).string);
}

test "eval: while loop mutates a counter until condition is falsy" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const init_write = ast.makeLocalVarWrite(arena, "i", ast.makeInteger(arena, 0));
    _ = try eval(init_write, &env, alloc, &w);

    const condition = ast.makeBinary(arena, .lt, ast.makeLocalVarRead(arena, "i"), ast.makeInteger(arena, 3));
    const increment = ast.makeBinary(arena, .add, ast.makeLocalVarRead(arena, "i"), ast.makeInteger(arena, 1));
    const body = ast.makeLocalVarWrite(arena, "i", increment);
    const while_node = ast.makeWhile(arena, condition, body);

    _ = try eval(while_node, &env, alloc, &w);
    try std.testing.expectEqual(@as(i64, 3), env.get("i").?.integer);
}

test "eval: nested if inside a while loop body" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    _ = try eval(ast.makeLocalVarWrite(arena, "i", ast.makeInteger(arena, 0)), &env, alloc, &w);
    _ = try eval(ast.makeLocalVarWrite(arena, "evens", ast.makeInteger(arena, 0)), &env, alloc, &w);

    const condition = ast.makeBinary(arena, .lt, ast.makeLocalVarRead(arena, "i"), ast.makeInteger(arena, 4));
    const is_even = ast.makeBinary(arena, .eq, ast.makeBinary(arena, .mod, ast.makeLocalVarRead(arena, "i"), ast.makeInteger(arena, 2)), ast.makeInteger(arena, 0));
    const bump_evens = ast.makeLocalVarWrite(arena, "evens", ast.makeBinary(arena, .add, ast.makeLocalVarRead(arena, "evens"), ast.makeInteger(arena, 1)));
    const inner_if = ast.makeIf(arena, is_even, bump_evens, &.{}, null);
    const increment = ast.makeLocalVarWrite(arena, "i", ast.makeBinary(arena, .add, ast.makeLocalVarRead(arena, "i"), ast.makeInteger(arena, 1)));

    const body_statements = arena.alloc(ast.Node, 2);
    body_statements[0] = inner_if;
    body_statements[1] = increment;
    const body = ast.makeStatements(arena, body_statements);

    const while_node = ast.makeWhile(arena, condition, body);
    _ = try eval(while_node, &env, alloc, &w);

    try std.testing.expectEqual(@as(i64, 4), env.get("i").?.integer);
    try std.testing.expectEqual(@as(i64, 2), env.get("evens").?.integer);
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

test "acceptance: def add(a, b); a + b; end; add(2, 3) evaluates to 5" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const params = arena.alloc(ast.ParameterNode, 2);
    params[0] = .{ .loc = ast.Location.none(), .name = "a", .default_value = null, .kind = .positional };
    params[1] = .{ .loc = ast.Location.none(), .name = "b", .default_value = null, .kind = .positional };
    const body = ast.makeBinary(arena, .add, ast.makeLocalVarRead(arena, "a"), ast.makeLocalVarRead(arena, "b"));
    const def_node = ast.makeDef(arena, "add", params, body);
    _ = try eval(def_node, &env, alloc, &w);

    const args = arena.alloc(ast.Node, 2);
    args[0] = ast.makeInteger(arena, 2);
    args[1] = ast.makeInteger(arena, 3);
    const call_node = ast.makeCall(arena, null, "add", args, null);

    try std.testing.expectEqual(@as(i64, 5), (try eval(call_node, &env, alloc, &w)).integer);
}

test "eval: def with no parameters" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const def_node = ast.makeDef(arena, "greet", &.{}, ast.makeString(arena, "hi"));
    _ = try eval(def_node, &env, alloc, &w);

    const call_node = ast.makeCall(arena, null, "greet", &.{}, null);
    try std.testing.expectEqualStrings("hi", (try eval(call_node, &env, alloc, &w)).string);
}

test "eval: def with a default parameter value used when arg omitted" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const params = arena.alloc(ast.ParameterNode, 2);
    params[0] = .{ .loc = ast.Location.none(), .name = "a", .default_value = null, .kind = .positional };
    params[1] = .{ .loc = ast.Location.none(), .name = "b", .default_value = ast.makeInteger(arena, 10), .kind = .positional };
    const body = ast.makeBinary(arena, .add, ast.makeLocalVarRead(arena, "a"), ast.makeLocalVarRead(arena, "b"));
    const def_node = ast.makeDef(arena, "add_with_default", params, body);
    _ = try eval(def_node, &env, alloc, &w);

    const one_arg = arena.alloc(ast.Node, 1);
    one_arg[0] = ast.makeInteger(arena, 5);
    const call_default = ast.makeCall(arena, null, "add_with_default", one_arg, null);
    try std.testing.expectEqual(@as(i64, 15), (try eval(call_default, &env, alloc, &w)).integer);

    const two_args = arena.alloc(ast.Node, 2);
    two_args[0] = ast.makeInteger(arena, 5);
    two_args[1] = ast.makeInteger(arena, 100);
    const call_override = ast.makeCall(arena, null, "add_with_default", two_args, null);
    try std.testing.expectEqual(@as(i64, 105), (try eval(call_override, &env, alloc, &w)).integer);
}

test "eval: calling a method with too few args and no default errors ArgumentError" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const params = arena.alloc(ast.ParameterNode, 2);
    params[0] = .{ .loc = ast.Location.none(), .name = "a", .default_value = null, .kind = .positional };
    params[1] = .{ .loc = ast.Location.none(), .name = "b", .default_value = null, .kind = .positional };
    const body = ast.makeBinary(arena, .add, ast.makeLocalVarRead(arena, "a"), ast.makeLocalVarRead(arena, "b"));
    const def_node = ast.makeDef(arena, "add", params, body);
    _ = try eval(def_node, &env, alloc, &w);

    const args = arena.alloc(ast.Node, 1);
    args[0] = ast.makeInteger(arena, 2);
    const call_node = ast.makeCall(arena, null, "add", args, null);
    try std.testing.expectError(error.ArgumentError, eval(call_node, &env, alloc, &w));
}

test "eval: calling a method with too many args errors ArgumentError" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const params = arena.alloc(ast.ParameterNode, 1);
    params[0] = .{ .loc = ast.Location.none(), .name = "a", .default_value = null, .kind = .positional };
    const def_node = ast.makeDef(arena, "identity", params, ast.makeLocalVarRead(arena, "a"));
    _ = try eval(def_node, &env, alloc, &w);

    const args = arena.alloc(ast.Node, 2);
    args[0] = ast.makeInteger(arena, 1);
    args[1] = ast.makeInteger(arena, 2);
    const call_node = ast.makeCall(arena, null, "identity", args, null);
    try std.testing.expectError(error.ArgumentError, eval(call_node, &env, alloc, &w));
}

test "eval: recursive method call (factorial)" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // def fact(n)
    //   if n <= 1
    //     1
    //   else
    //     n * fact(n - 1)
    //   end
    // end
    const params = arena.alloc(ast.ParameterNode, 1);
    params[0] = .{ .loc = ast.Location.none(), .name = "n", .default_value = null, .kind = .positional };

    const condition = ast.makeBinary(arena, .leq, ast.makeLocalVarRead(arena, "n"), ast.makeInteger(arena, 1));
    const recurse_args = arena.alloc(ast.Node, 1);
    recurse_args[0] = ast.makeBinary(arena, .sub, ast.makeLocalVarRead(arena, "n"), ast.makeInteger(arena, 1));
    const recurse_call = ast.makeCall(arena, null, "fact", recurse_args, null);
    const else_branch = ast.makeBinary(arena, .mul, ast.makeLocalVarRead(arena, "n"), recurse_call);
    const body = ast.makeIf(arena, condition, ast.makeInteger(arena, 1), &.{}, else_branch);

    const def_node = ast.makeDef(arena, "fact", params, body);
    _ = try eval(def_node, &env, alloc, &w);

    const call_args = arena.alloc(ast.Node, 1);
    call_args[0] = ast.makeInteger(arena, 5);
    const call_node = ast.makeCall(arena, null, "fact", call_args, null);
    try std.testing.expectEqual(@as(i64, 120), (try eval(call_node, &env, alloc, &w)).integer);
}

test "acceptance: def foo; return 42; 100; end; foo evaluates to 42" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const return_stmt = ast.makeReturn(arena, ast.makeInteger(arena, 42));
    const body_statements = arena.alloc(ast.Node, 2);
    body_statements[0] = return_stmt;
    body_statements[1] = ast.makeInteger(arena, 100);
    const body = ast.makeStatements(arena, body_statements);

    const def_node = ast.makeDef(arena, "foo", &.{}, body);
    _ = try eval(def_node, &env, alloc, &w);

    const call_node = ast.makeCall(arena, null, "foo", &.{}, null);
    try std.testing.expectEqual(@as(i64, 42), (try eval(call_node, &env, alloc, &w)).integer);
}

test "eval: return with no value evaluates to nil" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const def_node = ast.makeDef(arena, "foo", &.{}, ast.makeReturn(arena, null));
    _ = try eval(def_node, &env, alloc, &w);

    const call_node = ast.makeCall(arena, null, "foo", &.{}, null);
    try std.testing.expect((try eval(call_node, &env, alloc, &w)) == .nil);
}

test "eval: return inside an if branch exits the method early" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // def check(n)
    //   if n > 0
    //     return "positive"
    //   end
    //   "non-positive"
    // end
    const params = arena.alloc(ast.ParameterNode, 1);
    params[0] = .{ .loc = ast.Location.none(), .name = "n", .default_value = null, .kind = .positional };

    const condition = ast.makeBinary(arena, .gt, ast.makeLocalVarRead(arena, "n"), ast.makeInteger(arena, 0));
    const early_return = ast.makeIf(arena, condition, ast.makeReturn(arena, ast.makeString(arena, "positive")), &.{}, null);

    const body_statements = arena.alloc(ast.Node, 2);
    body_statements[0] = early_return;
    body_statements[1] = ast.makeString(arena, "non-positive");
    const body = ast.makeStatements(arena, body_statements);

    const def_node = ast.makeDef(arena, "check", params, body);
    _ = try eval(def_node, &env, alloc, &w);

    const pos_args = arena.alloc(ast.Node, 1);
    pos_args[0] = ast.makeInteger(arena, 5);
    const pos_call = ast.makeCall(arena, null, "check", pos_args, null);
    try std.testing.expectEqualStrings("positive", (try eval(pos_call, &env, alloc, &w)).string);

    const neg_args = arena.alloc(ast.Node, 1);
    neg_args[0] = ast.makeInteger(arena, -5);
    const neg_call = ast.makeCall(arena, null, "check", neg_args, null);
    try std.testing.expectEqualStrings("non-positive", (try eval(neg_call, &env, alloc, &w)).string);
}

test "eval: block passed to a method invoked via yield, with block parameters" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // def apply(x)
    //   yield x
    // end
    // apply(5) { |y| y * 2 }
    const params = arena.alloc(ast.ParameterNode, 1);
    params[0] = .{ .loc = ast.Location.none(), .name = "x", .default_value = null, .kind = .positional };
    const yield_args = arena.alloc(ast.Node, 1);
    yield_args[0] = ast.makeLocalVarRead(arena, "x");
    const def_node = ast.makeDef(arena, "apply", params, ast.makeYield(arena, yield_args));
    _ = try eval(def_node, &env, alloc, &w);

    const block_params = arena.alloc(ast.ParameterNode, 1);
    block_params[0] = .{ .loc = ast.Location.none(), .name = "y", .default_value = null, .kind = .positional };
    const block_body = ast.makeBinary(arena, .mul, ast.makeLocalVarRead(arena, "y"), ast.makeInteger(arena, 2));
    const block_node = ast.makeBlock(arena, block_params, block_body);

    const call_args = arena.alloc(ast.Node, 1);
    call_args[0] = ast.makeInteger(arena, 5);
    const call_node = ast.makeCall(arena, null, "apply", call_args, block_node);

    try std.testing.expectEqual(@as(i64, 10), (try eval(call_node, &env, alloc, &w)).integer);
}

test "eval: yield without a block given errors NoBlockGiven" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const def_node = ast.makeDef(arena, "needs_block", &.{}, ast.makeYield(arena, &.{}));
    _ = try eval(def_node, &env, alloc, &w);

    const call_node = ast.makeCall(arena, null, "needs_block", &.{}, null);
    try std.testing.expectError(error.NoBlockGiven, eval(call_node, &env, alloc, &w));
}

test "eval: block captures the lexical scope where it was written" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // n = 10
    // def use_block
    //   yield 5
    // end
    // use_block { |y| y + n }   # block closes over the caller's `n`
    _ = try eval(ast.makeLocalVarWrite(arena, "n", ast.makeInteger(arena, 10)), &env, alloc, &w);

    const yield_args = arena.alloc(ast.Node, 1);
    yield_args[0] = ast.makeInteger(arena, 5);
    const def_node = ast.makeDef(arena, "use_block", &.{}, ast.makeYield(arena, yield_args));
    _ = try eval(def_node, &env, alloc, &w);

    const block_params = arena.alloc(ast.ParameterNode, 1);
    block_params[0] = .{ .loc = ast.Location.none(), .name = "y", .default_value = null, .kind = .positional };
    const block_body = ast.makeBinary(arena, .add, ast.makeLocalVarRead(arena, "y"), ast.makeLocalVarRead(arena, "n"));
    const block_node = ast.makeBlock(arena, block_params, block_body);

    const call_node = ast.makeCall(arena, null, "use_block", &.{}, block_node);
    try std.testing.expectEqual(@as(i64, 15), (try eval(call_node, &env, alloc, &w)).integer);
}

test "eval: block parameter falls back to its default value when omitted" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // def call_it
    //   yield
    // end
    // call_it { |a = 7| a }
    const def_node = ast.makeDef(arena, "call_it", &.{}, ast.makeYield(arena, &.{}));
    _ = try eval(def_node, &env, alloc, &w);

    const block_params = arena.alloc(ast.ParameterNode, 1);
    block_params[0] = .{ .loc = ast.Location.none(), .name = "a", .default_value = ast.makeInteger(arena, 7), .kind = .positional };
    const block_node = ast.makeBlock(arena, block_params, ast.makeLocalVarRead(arena, "a"));

    const call_node = ast.makeCall(arena, null, "call_it", &.{}, block_node);
    try std.testing.expectEqual(@as(i64, 7), (try eval(call_node, &env, alloc, &w)).integer);
}

test "eval: non-local return from a block exits the enclosing method, past an intermediate call" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // def helper
    //   yield
    //   50            # must never be reached once the block returns
    // end
    // def outer
    //   helper { return 7 }
    //   999           # must never be reached: the block's return exits outer too
    // end
    // outer evaluates to 7
    const helper_body_statements = arena.alloc(ast.Node, 2);
    helper_body_statements[0] = ast.makeYield(arena, &.{});
    helper_body_statements[1] = ast.makeInteger(arena, 50);
    const helper_body = ast.makeStatements(arena, helper_body_statements);
    const helper_def = ast.makeDef(arena, "helper", &.{}, helper_body);
    _ = try eval(helper_def, &env, alloc, &w);

    const block_node = ast.makeBlock(arena, &.{}, ast.makeReturn(arena, ast.makeInteger(arena, 7)));
    const helper_call = ast.makeCall(arena, null, "helper", &.{}, block_node);

    const outer_body_statements = arena.alloc(ast.Node, 2);
    outer_body_statements[0] = helper_call;
    outer_body_statements[1] = ast.makeInteger(arena, 999);
    const outer_body = ast.makeStatements(arena, outer_body_statements);
    const outer_def = ast.makeDef(arena, "outer", &.{}, outer_body);
    _ = try eval(outer_def, &env, alloc, &w);

    const outer_call = ast.makeCall(arena, null, "outer", &.{}, null);
    try std.testing.expectEqual(@as(i64, 7), (try eval(outer_call, &env, alloc, &w)).integer);
}

//------------------------------------------------------------------------------
// Objects & Classes — Part 1
//------------------------------------------------------------------------------

test "eval: class definition creates a class object and registers a constant" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const class_def = ast.makeClassDef(arena, "Point", null, ast.makeNil(arena));
    const result = try eval(class_def, &env, alloc, &w);

    try std.testing.expect(result == .class);
    try std.testing.expectEqualStrings("Point", result.class.name);

    const constant = env.getConstant("Point") orelse return error.TestUnexpectedResult;
    try std.testing.expect(constant == .class);
    try std.testing.expectEqualStrings("Point", constant.class.name);
}

test "eval: reading an undefined constant errors UndefinedConstant" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const node = ast.makeConstantRead(arena, "Missing");
    try std.testing.expectError(error.UndefinedConstant, eval(node, &env, alloc, &w));
}

test "eval: Math.sqrt computes the square root of an integer argument" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const args = arena.alloc(ast.Node, 1);
    args[0] = ast.makeInteger(arena, 9);
    const call = ast.makeCall(arena, ast.makeConstantRead(arena, "Math"), "sqrt", args, null);
    const result = try eval(call, &env, alloc, &w);
    try std.testing.expect(result == .float);
    try std.testing.expectApproxEqRel(@as(f64, 3.0), result.float, @as(f64, 1e-9));
}

test "eval: Math.sqrt accepts a float argument" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const args = arena.alloc(ast.Node, 1);
    args[0] = ast.makeFloat(arena, 16.0);
    const call = ast.makeCall(arena, ast.makeConstantRead(arena, "Math"), "sqrt", args, null);
    const result = try eval(call, &env, alloc, &w);
    try std.testing.expect(result == .float);
    try std.testing.expectApproxEqRel(@as(f64, 4.0), result.float, @as(f64, 1e-9));
}

test "eval: Math.sqrt with a non-numeric argument errors TypeMismatch" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const args = arena.alloc(ast.Node, 1);
    args[0] = ast.makeString(arena, "x");
    const call = ast.makeCall(arena, ast.makeConstantRead(arena, "Math"), "sqrt", args, null);
    try std.testing.expectError(error.TypeMismatch, eval(call, &env, alloc, &w));
}

test "eval: Math.sqrt with arity != 1 errors ArgumentError" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const call = ast.makeCall(arena, ast.makeConstantRead(arena, "Math"), "sqrt", &.{}, null);
    try std.testing.expectError(error.ArgumentError, eval(call, &env, alloc, &w));
}

test "eval: calling a method on an undefined class errors UnknownMethod" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const call = ast.makeCall(arena, ast.makeConstantRead(arena, "Missing"), "new", &.{}, null);
    try std.testing.expectError(error.UndefinedConstant, eval(call, &env, alloc, &w));
}

test "eval: Point.new(1, 2) creates a Point instance with instance variables" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // def initialize(x, y)
    //   @x = x
    //   @y = y
    // end
    const params = arena.alloc(ast.ParameterNode, 2);
    params[0] = .{ .loc = ast.Location.none(), .name = "x", .default_value = null, .kind = .positional };
    params[1] = .{ .loc = ast.Location.none(), .name = "y", .default_value = null, .kind = .positional };

    const init_body = arena.alloc(ast.Node, 2);
    init_body[0] = ast.makeInstanceVarWrite(arena, "@x", ast.makeLocalVarRead(arena, "x"));
    init_body[1] = ast.makeInstanceVarWrite(arena, "@y", ast.makeLocalVarRead(arena, "y"));
    const init_def = ast.makeDef(arena, "initialize", params, ast.makeStatements(arena, init_body));

    const class_body = arena.alloc(ast.Node, 1);
    class_body[0] = init_def;
    _ = try eval(ast.makeClassDef(arena, "Point", null, ast.makeStatements(arena, class_body)), &env, alloc, &w);

    const new_args = arena.alloc(ast.Node, 2);
    new_args[0] = ast.makeInteger(arena, 1);
    new_args[1] = ast.makeInteger(arena, 2);
    const new_call = ast.makeCall(arena, ast.makeConstantRead(arena, "Point"), "new", new_args, null);

    const result = try eval(new_call, &env, alloc, &w);
    try std.testing.expect(result == .object);
    try std.testing.expectEqualStrings("Point", result.object.class.name);
    try std.testing.expectEqual(@as(i64, 1), result.object.ivars.get("@x").?.integer);
    try std.testing.expectEqual(@as(i64, 2), result.object.ivars.get("@y").?.integer);
}

test "eval: new returns the instance even when initialize returns another value" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // def initialize
    //   42
    // end
    const init_def = ast.makeDef(arena, "initialize", &.{}, ast.makeInteger(arena, 42));
    const class_body = arena.alloc(ast.Node, 1);
    class_body[0] = init_def;
    _ = try eval(ast.makeClassDef(arena, "Foo", null, ast.makeStatements(arena, class_body)), &env, alloc, &w);

    const result = try eval(ast.makeCall(arena, ast.makeConstantRead(arena, "Foo"), "new", &.{}, null), &env, alloc, &w);
    try std.testing.expect(result == .object);
    try std.testing.expectEqualStrings("Foo", result.object.class.name);
}

test "eval: new on a class without initialize still returns an instance" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    _ = try eval(ast.makeClassDef(arena, "Bar", null, ast.makeNil(arena)), &env, alloc, &w);

    const result = try eval(ast.makeCall(arena, ast.makeConstantRead(arena, "Bar"), "new", &.{}, null), &env, alloc, &w);
    try std.testing.expect(result == .object);
    try std.testing.expectEqualStrings("Bar", result.object.class.name);
}

test "eval: each instance keeps its own instance variables" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // def initialize(v)
    //   @value = v
    // end
    const params = arena.alloc(ast.ParameterNode, 1);
    params[0] = .{ .loc = ast.Location.none(), .name = "v", .default_value = null, .kind = .positional };
    const init_body = ast.makeInstanceVarWrite(arena, "@value", ast.makeLocalVarRead(arena, "v"));
    const init_def = ast.makeDef(arena, "initialize", params, init_body);
    const class_body = arena.alloc(ast.Node, 1);
    class_body[0] = init_def;
    _ = try eval(ast.makeClassDef(arena, "Box", null, ast.makeStatements(arena, class_body)), &env, alloc, &w);

    var args = arena.alloc(ast.Node, 1);
    args[0] = ast.makeInteger(arena, 10);
    const a = try eval(ast.makeCall(arena, ast.makeConstantRead(arena, "Box"), "new", args, null), &env, alloc, &w);
    args = arena.alloc(ast.Node, 1);
    args[0] = ast.makeInteger(arena, 20);
    const b = try eval(ast.makeCall(arena, ast.makeConstantRead(arena, "Box"), "new", args, null), &env, alloc, &w);

    try std.testing.expectEqual(@as(i64, 10), a.object.ivars.get("@value").?.integer);
    try std.testing.expectEqual(@as(i64, 20), b.object.ivars.get("@value").?.integer);
}

test "eval: instance method reads its own ivars via self" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // def initialize(v)
    //   @value = v
    // end
    // def read
    //   @value
    // end
    const init_params = arena.alloc(ast.ParameterNode, 1);
    init_params[0] = .{ .loc = ast.Location.none(), .name = "v", .default_value = null, .kind = .positional };
    const init_body = ast.makeInstanceVarWrite(arena, "@value", ast.makeLocalVarRead(arena, "v"));
    const init_def = ast.makeDef(arena, "initialize", init_params, init_body);
    const read_def = ast.makeDef(arena, "read", &.{}, ast.makeInstanceVarRead(arena, "@value"));

    const class_body = arena.alloc(ast.Node, 2);
    class_body[0] = init_def;
    class_body[1] = read_def;
    _ = try eval(ast.makeClassDef(arena, "Reader", null, ast.makeStatements(arena, class_body)), &env, alloc, &w);

    const new_args = arena.alloc(ast.Node, 1);
    new_args[0] = ast.makeInteger(arena, 7);
    const new_call = ast.makeCall(arena, ast.makeConstantRead(arena, "Reader"), "new", new_args, null);
    const read_call = ast.makeCall(arena, new_call, "read", &.{}, null);

    try std.testing.expectEqual(@as(i64, 7), (try eval(read_call, &env, alloc, &w)).integer);
}

test "eval: uninitialized instance variable reads as nil" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const read_def = ast.makeDef(arena, "read", &.{}, ast.makeInstanceVarRead(arena, "@never_set"));
    const class_body = arena.alloc(ast.Node, 1);
    class_body[0] = read_def;
    _ = try eval(ast.makeClassDef(arena, "Blank", null, ast.makeStatements(arena, class_body)), &env, alloc, &w);

    const new_call = ast.makeCall(arena, ast.makeConstantRead(arena, "Blank"), "new", &.{}, null);
    const read_call = ast.makeCall(arena, new_call, "read", &.{}, null);

    try std.testing.expect((try eval(read_call, &env, alloc, &w)) == .nil);
}

test "eval: implicit self dispatch routes to a sibling instance method" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // def answer
    //   helper
    // end
    // def helper
    //   42
    // end
    const answer_def = ast.makeDef(arena, "answer", &.{}, ast.makeCall(arena, null, "helper", &.{}, null));
    const helper_def = ast.makeDef(arena, "helper", &.{}, ast.makeInteger(arena, 42));
    const class_body = arena.alloc(ast.Node, 2);
    class_body[0] = answer_def;
    class_body[1] = helper_def;
    _ = try eval(ast.makeClassDef(arena, "Sender", null, ast.makeStatements(arena, class_body)), &env, alloc, &w);

    const new_call = ast.makeCall(arena, ast.makeConstantRead(arena, "Sender"), "new", &.{}, null);
    const answer_call = ast.makeCall(arena, new_call, "answer", &.{}, null);

    try std.testing.expectEqual(@as(i64, 42), (try eval(answer_call, &env, alloc, &w)).integer);
}

test "eval: self inside an instance method resolves to an object of the class" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const me_def = ast.makeDef(arena, "me", &.{}, ast.makeSelf(arena));
    const class_body = arena.alloc(ast.Node, 1);
    class_body[0] = me_def;
    _ = try eval(ast.makeClassDef(arena, "Ego", null, ast.makeStatements(arena, class_body)), &env, alloc, &w);

    const new_call = ast.makeCall(arena, ast.makeConstantRead(arena, "Ego"), "new", &.{}, null);
    const me_call = ast.makeCall(arena, new_call, "me", &.{}, null);

    const result = try eval(me_call, &env, alloc, &w);
    try std.testing.expect(result == .object);
    try std.testing.expectEqualStrings("Ego", result.object.class.name);
}

test "eval: calling an undefined method on an object errors UnknownMethod" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    _ = try eval(ast.makeClassDef(arena, "Foo", null, ast.makeNil(arena)), &env, alloc, &w);

    const new_call = ast.makeCall(arena, ast.makeConstantRead(arena, "Foo"), "new", &.{}, null);
    const call = ast.makeCall(arena, new_call, "no_such_method", &.{}, null);

    try std.testing.expectError(error.UnknownMethod, eval(call, &env, alloc, &w));
}

test "eval: calling an undefined class method on a class errors UnknownMethod" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const class_def = ast.makeClassDef(arena, "Foo", null, ast.makeNil(arena));
    _ = try eval(class_def, &env, alloc, &w);

    const call = ast.makeCall(arena, ast.makeConstantRead(arena, "Foo"), "explode", &.{}, null);
    try std.testing.expectError(error.UnknownMethod, eval(call, &env, alloc, &w));
}

test "eval: attr_reader generates a getter method for an instance variable" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // class Box
    //   attr_reader :value
    //   def initialize(v)
    //     @value = v
    //   end
    // end
    // Box.new(5).value
    const attr_args = arena.alloc(ast.Node, 1);
    attr_args[0] = ast.makeSymbol(arena, "value");
    const attr_reader_call = ast.makeCall(arena, null, "attr_reader", attr_args, null);

    const init_params = arena.alloc(ast.ParameterNode, 1);
    init_params[0] = .{ .loc = ast.Location.none(), .name = "v", .default_value = null, .kind = .positional };
    const init_body = ast.makeInstanceVarWrite(arena, "@value", ast.makeLocalVarRead(arena, "v"));
    const init_def = ast.makeDef(arena, "initialize", init_params, init_body);

    const class_body = arena.alloc(ast.Node, 2);
    class_body[0] = attr_reader_call;
    class_body[1] = init_def;
    _ = try eval(ast.makeClassDef(arena, "Box", null, ast.makeStatements(arena, class_body)), &env, alloc, &w);

    const new_args = arena.alloc(ast.Node, 1);
    new_args[0] = ast.makeInteger(arena, 5);
    const new_call = ast.makeCall(arena, ast.makeConstantRead(arena, "Box"), "new", new_args, null);
    const getter_call = ast.makeCall(arena, new_call, "value", &.{}, null);

    try std.testing.expectEqual(@as(i64, 5), (try eval(getter_call, &env, alloc, &w)).integer);
}

test "eval: attr_writer generates a setter method for an instance variable" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // class Box
    //   attr_writer :value
    //   def initialize(v)
    //     @value = v
    //   end
    // end
    // b = Box.new(1)
    // b.value = 9
    const attr_args = arena.alloc(ast.Node, 1);
    attr_args[0] = ast.makeSymbol(arena, "value");
    const attr_writer_call = ast.makeCall(arena, null, "attr_writer", attr_args, null);

    const init_params = arena.alloc(ast.ParameterNode, 1);
    init_params[0] = .{ .loc = ast.Location.none(), .name = "v", .default_value = null, .kind = .positional };
    const init_def = ast.makeDef(arena, "initialize", init_params, ast.makeInstanceVarWrite(arena, "@value", ast.makeLocalVarRead(arena, "v")));

    const class_body = arena.alloc(ast.Node, 2);
    class_body[0] = attr_writer_call;
    class_body[1] = init_def;
    _ = try eval(ast.makeClassDef(arena, "Box", null, ast.makeStatements(arena, class_body)), &env, alloc, &w);

    const init_args = arena.alloc(ast.Node, 1);
    init_args[0] = ast.makeInteger(arena, 1);
    const new_call = ast.makeCall(arena, ast.makeConstantRead(arena, "Box"), "new", init_args, null);
    _ = try eval(ast.makeLocalVarWrite(arena, "b", new_call), &env, alloc, &w);

    const set_args = arena.alloc(ast.Node, 1);
    set_args[0] = ast.makeInteger(arena, 9);
    const setter_call = ast.makeCall(arena, ast.makeLocalVarRead(arena, "b"), "value=", set_args, null);
    _ = try eval(setter_call, &env, alloc, &w);

    try std.testing.expectEqual(@as(i64, 9), env.get("b").?.object.ivars.get("@value").?.integer);
}

test "eval: attr_accessor generates both getter and setter methods" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // class Box
    //   attr_accessor :value
    //   def initialize(v)
    //     @value = v
    //   end
    // end
    // b = Box.new(3)
    // b.value = 42
    // b.value
    const attr_args = arena.alloc(ast.Node, 1);
    attr_args[0] = ast.makeSymbol(arena, "value");
    const attr_call = ast.makeCall(arena, null, "attr_accessor", attr_args, null);

    const init_params = arena.alloc(ast.ParameterNode, 1);
    init_params[0] = .{ .loc = ast.Location.none(), .name = "v", .default_value = null, .kind = .positional };
    const init_def = ast.makeDef(arena, "initialize", init_params, ast.makeInstanceVarWrite(arena, "@value", ast.makeLocalVarRead(arena, "v")));

    const class_body = arena.alloc(ast.Node, 2);
    class_body[0] = attr_call;
    class_body[1] = init_def;
    _ = try eval(ast.makeClassDef(arena, "Box", null, ast.makeStatements(arena, class_body)), &env, alloc, &w);

    const init_args = arena.alloc(ast.Node, 1);
    init_args[0] = ast.makeInteger(arena, 3);
    const new_call = ast.makeCall(arena, ast.makeConstantRead(arena, "Box"), "new", init_args, null);
    _ = try eval(ast.makeLocalVarWrite(arena, "b", new_call), &env, alloc, &w);

    const set_args = arena.alloc(ast.Node, 1);
    set_args[0] = ast.makeInteger(arena, 42);
    const setter_call = ast.makeCall(arena, ast.makeLocalVarRead(arena, "b"), "value=", set_args, null);
    _ = try eval(setter_call, &env, alloc, &w);

    const getter_call = ast.makeCall(arena, ast.makeLocalVarRead(arena, "b"), "value", &.{}, null);
    try std.testing.expectEqual(@as(i64, 42), (try eval(getter_call, &env, alloc, &w)).integer);
}

test "eval: attr_reader getter reads an uninitialized instance variable as nil" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const attr_args = arena.alloc(ast.Node, 1);
    attr_args[0] = ast.makeSymbol(arena, "never_set");
    const class_body = arena.alloc(ast.Node, 1);
    class_body[0] = ast.makeCall(arena, null, "attr_reader", attr_args, null);
    _ = try eval(ast.makeClassDef(arena, "Blank", null, ast.makeStatements(arena, class_body)), &env, alloc, &w);

    const new_call = ast.makeCall(arena, ast.makeConstantRead(arena, "Blank"), "new", &.{}, null);
    const getter_call = ast.makeCall(arena, new_call, "never_set", &.{}, null);

    try std.testing.expect((try eval(getter_call, &env, alloc, &w)) == .nil);
}

test "eval: attr_accessor registers getters and setters for multiple names" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const attr_args = arena.alloc(ast.Node, 2);
    attr_args[0] = ast.makeSymbol(arena, "a");
    attr_args[1] = ast.makeSymbol(arena, "b");
    const class_body = arena.alloc(ast.Node, 1);
    class_body[0] = ast.makeCall(arena, null, "attr_accessor", attr_args, null);
    _ = try eval(ast.makeClassDef(arena, "Pair", null, ast.makeStatements(arena, class_body)), &env, alloc, &w);

    const new_call = ast.makeCall(arena, ast.makeConstantRead(arena, "Pair"), "new", &.{}, null);
    _ = try eval(ast.makeLocalVarWrite(arena, "p", new_call), &env, alloc, &w);

    const a_set_args = arena.alloc(ast.Node, 1);
    a_set_args[0] = ast.makeInteger(arena, 10);
    const b_set_args = arena.alloc(ast.Node, 1);
    b_set_args[0] = ast.makeInteger(arena, 20);
    _ = try eval(ast.makeCall(arena, ast.makeLocalVarRead(arena, "p"), "a=", a_set_args, null), &env, alloc, &w);
    _ = try eval(ast.makeCall(arena, ast.makeLocalVarRead(arena, "p"), "b=", b_set_args, null), &env, alloc, &w);

    try std.testing.expectEqual(@as(i64, 10), (try eval(ast.makeCall(arena, ast.makeLocalVarRead(arena, "p"), "a", &.{}, null), &env, alloc, &w)).integer);
    try std.testing.expectEqual(@as(i64, 20), (try eval(ast.makeCall(arena, ast.makeLocalVarRead(arena, "p"), "b", &.{}, null), &env, alloc, &w)).integer);
}

test "eval: attr_accessor with a non-symbol argument errors ArgumentError" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const attr_args = arena.alloc(ast.Node, 1);
    attr_args[0] = ast.makeInteger(arena, 5);
    const class_body = arena.alloc(ast.Node, 1);
    class_body[0] = ast.makeCall(arena, null, "attr_accessor", attr_args, null);

    try std.testing.expectError(error.ArgumentError, eval(ast.makeClassDef(arena, "Bad", null, ast.makeStatements(arena, class_body)), &env, alloc, &w));
}

test "eval: self.attr_reader with an explicit receiver installs a getter" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = std.testing.allocator;

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // class Box
    //   self.attr_reader :value
    //   def initialize(v)
    //     @value = v
    //   end
    // end
    const attr_args = arena.alloc(ast.Node, 1);
    attr_args[0] = ast.makeSymbol(arena, "value");
    const attr_call = ast.makeCall(arena, ast.makeSelf(arena), "attr_reader", attr_args, null);

    const init_params = arena.alloc(ast.ParameterNode, 1);
    init_params[0] = .{ .loc = ast.Location.none(), .name = "v", .default_value = null, .kind = .positional };
    const init_def = ast.makeDef(arena, "initialize", init_params, ast.makeInstanceVarWrite(arena, "@value", ast.makeLocalVarRead(arena, "v")));

    const class_body = arena.alloc(ast.Node, 2);
    class_body[0] = attr_call;
    class_body[1] = init_def;
    _ = try eval(ast.makeClassDef(arena, "Box", null, ast.makeStatements(arena, class_body)), &env, alloc, &w);

    const new_args = arena.alloc(ast.Node, 1);
    new_args[0] = ast.makeInteger(arena, 7);
    const new_call = ast.makeCall(arena, ast.makeConstantRead(arena, "Box"), "new", new_args, null);
    const getter_call = ast.makeCall(arena, new_call, "value", &.{}, null);

    try std.testing.expectEqual(@as(i64, 7), (try eval(getter_call, &env, alloc, &w)).integer);
}

//------------------------------------------------------------------------------
// Array builtins
//
// Runtime values are backed by an ArenaAllocator: array storage is
// heap-allocated and shared by reference, and `Value` has no `deinit`, so
// the arena reclaims everything in one shot.
//------------------------------------------------------------------------------

/// Allocate a single-element node slice for hand-built call/array nodes.
fn oneNode(arena: ast.AstArena, node: ast.Node) []ast.Node {
    const slice = arena.alloc(ast.Node, 1);
    slice[0] = node;
    return slice;
}

test "eval: array literal evaluates its elements" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = arena_impl.allocator();

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const elements = arena.alloc(ast.Node, 3);
    elements[0] = ast.makeInteger(arena, 1);
    elements[1] = ast.makeBinary(arena, .add, ast.makeInteger(arena, 1), ast.makeInteger(arena, 1));
    elements[2] = ast.makeString(arena, "three");

    const result = try eval(ast.makeArray(arena, elements), &env, alloc, &w);
    try std.testing.expectEqual(@as(usize, 3), result.array.items.len);
    try std.testing.expectEqual(@as(i64, 1), result.array.items[0].integer);
    try std.testing.expectEqual(@as(i64, 2), result.array.items[1].integer);
    try std.testing.expectEqualStrings("three", result.array.items[2].string);
}

test "acceptance: array indexing, assignment, and out-of-bounds" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = arena_impl.allocator();

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // arr = [1, 2, 3]
    const elements = arena.alloc(ast.Node, 3);
    elements[0] = ast.makeInteger(arena, 1);
    elements[1] = ast.makeInteger(arena, 2);
    elements[2] = ast.makeInteger(arena, 3);
    _ = try eval(ast.makeLocalVarWrite(arena, "arr", ast.makeArray(arena, elements)), &env, alloc, &w);

    // arr[0] / arr[-1] / arr[9]
    const read0 = ast.makeCall(arena, ast.makeLocalVarRead(arena, "arr"), "[]", oneNode(arena, ast.makeInteger(arena, 0)), null);
    try std.testing.expectEqual(@as(i64, 1), (try eval(read0, &env, alloc, &w)).integer);
    const read_neg = ast.makeCall(arena, ast.makeLocalVarRead(arena, "arr"), "[]", oneNode(arena, ast.makeInteger(arena, -1)), null);
    try std.testing.expectEqual(@as(i64, 3), (try eval(read_neg, &env, alloc, &w)).integer);
    const read_oob = ast.makeCall(arena, ast.makeLocalVarRead(arena, "arr"), "[]", oneNode(arena, ast.makeInteger(arena, 9)), null);
    try std.testing.expect((try eval(read_oob, &env, alloc, &w)) == .nil);

    // arr[1] = 9; arr[4] = 5 (grows with a nil hole)
    const write_args = arena.alloc(ast.Node, 2);
    write_args[0] = ast.makeInteger(arena, 1);
    write_args[1] = ast.makeInteger(arena, 9);
    const write = ast.makeCall(arena, ast.makeLocalVarRead(arena, "arr"), "[]=", write_args, null);
    try std.testing.expectEqual(@as(i64, 9), (try eval(write, &env, alloc, &w)).integer);

    const grow_args = arena.alloc(ast.Node, 2);
    grow_args[0] = ast.makeInteger(arena, 4);
    grow_args[1] = ast.makeInteger(arena, 5);
    const grow = ast.makeCall(arena, ast.makeLocalVarRead(arena, "arr"), "[]=", grow_args, null);
    _ = try eval(grow, &env, alloc, &w);

    const arr = env.get("arr").?.array;
    try std.testing.expectEqual(@as(usize, 5), arr.items.len);
    try std.testing.expectEqual(@as(i64, 1), arr.items[0].integer);
    try std.testing.expectEqual(@as(i64, 9), arr.items[1].integer);
    try std.testing.expectEqual(@as(i64, 3), arr.items[2].integer);
    try std.testing.expect(arr.items[3] == .nil);
    try std.testing.expectEqual(@as(i64, 5), arr.items[4].integer);
}

test "acceptance: push, <<, pop, shift, unshift mutate the shared list" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = arena_impl.allocator();

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // arr = [2]; arr.push(3); arr << 4; arr.unshift(1)
    _ = try eval(ast.makeLocalVarWrite(arena, "arr", ast.makeArray(arena, oneNode(arena, ast.makeInteger(arena, 2)))), &env, alloc, &w);
    const push_args = arena.alloc(ast.Node, 1);
    push_args[0] = ast.makeInteger(arena, 3);
    _ = try eval(ast.makeCall(arena, ast.makeLocalVarRead(arena, "arr"), "push", push_args, null), &env, alloc, &w);
    _ = try eval(ast.makeBinary(arena, .lshift, ast.makeLocalVarRead(arena, "arr"), ast.makeInteger(arena, 4)), &env, alloc, &w);
    const unshift_args = arena.alloc(ast.Node, 1);
    unshift_args[0] = ast.makeInteger(arena, 1);
    _ = try eval(ast.makeCall(arena, ast.makeLocalVarRead(arena, "arr"), "unshift", unshift_args, null), &env, alloc, &w);

    // alias = arr; alias.push(5) — mutation is visible through the alias.
    _ = try eval(ast.makeLocalVarWrite(arena, "alias", ast.makeLocalVarRead(arena, "arr")), &env, alloc, &w);
    const alias_args = arena.alloc(ast.Node, 1);
    alias_args[0] = ast.makeInteger(arena, 5);
    _ = try eval(ast.makeCall(arena, ast.makeLocalVarRead(arena, "alias"), "push", alias_args, null), &env, alloc, &w);

    const arr = env.get("arr").?.array;
    try std.testing.expectEqual(@as(usize, 5), arr.items.len);
    for (arr.items, 0..) |item, i| {
        try std.testing.expectEqual(@as(i64, @intCast(i + 1)), item.integer);
    }

    // arr.pop / arr.shift
    const popped = try eval(ast.makeCall(arena, ast.makeLocalVarRead(arena, "arr"), "pop", &.{}, null), &env, alloc, &w);
    try std.testing.expectEqual(@as(i64, 5), popped.integer);
    const shifted = try eval(ast.makeCall(arena, ast.makeLocalVarRead(arena, "arr"), "shift", &.{}, null), &env, alloc, &w);
    try std.testing.expectEqual(@as(i64, 1), shifted.integer);
    try std.testing.expectEqual(@as(usize, 3), arr.items.len);
}

test "acceptance: map, select, and reduce iterate with a block" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = arena_impl.allocator();

    var env = Environment.init(alloc, null);
    defer env.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    // arr = [1, 2, 3, 4]
    const elements = arena.alloc(ast.Node, 4);
    for (elements, 0..) |*el, i| el.* = ast.makeInteger(arena, @intCast(i + 1));
    _ = try eval(ast.makeLocalVarWrite(arena, "arr", ast.makeArray(arena, elements)), &env, alloc, &w);

    // arr.map { |n| n * 2 }
    const map_params = arena.alloc(ast.ParameterNode, 1);
    map_params[0] = .{ .loc = ast.Location.none(), .name = "n", .default_value = null, .kind = .positional };
    const map_block = ast.makeBlock(arena, map_params, ast.makeBinary(arena, .mul, ast.makeLocalVarRead(arena, "n"), ast.makeInteger(arena, 2)));
    const mapped = try eval(ast.makeCall(arena, ast.makeLocalVarRead(arena, "arr"), "map", &.{}, map_block), &env, alloc, &w);
    try std.testing.expectEqual(@as(usize, 4), mapped.array.items.len);
    for (mapped.array.items, 0..) |item, i| {
        try std.testing.expectEqual(@as(i64, @intCast((i + 1) * 2)), item.integer);
    }

    // arr.select { |n| n > 2 }
    const gt_params = arena.alloc(ast.ParameterNode, 1);
    gt_params[0] = .{ .loc = ast.Location.none(), .name = "n", .default_value = null, .kind = .positional };
    const gt_block = ast.makeBlock(arena, gt_params, ast.makeBinary(arena, .gt, ast.makeLocalVarRead(arena, "n"), ast.makeInteger(arena, 2)));
    const selected = try eval(ast.makeCall(arena, ast.makeLocalVarRead(arena, "arr"), "select", &.{}, gt_block), &env, alloc, &w);
    try std.testing.expectEqual(@as(usize, 2), selected.array.items.len);
    try std.testing.expectEqual(@as(i64, 3), selected.array.items[0].integer);
    try std.testing.expectEqual(@as(i64, 4), selected.array.items[1].integer);

    // arr.reduce(0) { |acc, n| acc + n }
    const reduce_params = arena.alloc(ast.ParameterNode, 2);
    reduce_params[0] = .{ .loc = ast.Location.none(), .name = "acc", .default_value = null, .kind = .positional };
    reduce_params[1] = .{ .loc = ast.Location.none(), .name = "n", .default_value = null, .kind = .positional };
    const reduce_block = ast.makeBlock(arena, reduce_params, ast.makeBinary(arena, .add, ast.makeLocalVarRead(arena, "acc"), ast.makeLocalVarRead(arena, "n")));
    const sum_args = arena.alloc(ast.Node, 1);
    sum_args[0] = ast.makeInteger(arena, 0);
    const sum = try eval(ast.makeCall(arena, ast.makeLocalVarRead(arena, "arr"), "reduce", sum_args, reduce_block), &env, alloc, &w);
    try std.testing.expectEqual(@as(i64, 10), sum.integer);
}

test "eval: symbol reducers" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = ast.AstArena.init(arena_impl.allocator());
    const alloc = arena_impl.allocator();
    var env = Environment.init(alloc, null);
    defer env.deinit();
    var output: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&output);
    const elements = arena.alloc(ast.Node, 3);
    elements[0] = ast.makeInteger(arena, 1);
    elements[1] = ast.makeInteger(arena, 2);
    elements[2] = ast.makeInteger(arena, 3);
    const reducer_args = arena.alloc(ast.Node, 1);
    reducer_args[0] = ast.makeSymbol(arena, "+");
    const reduced = try eval(ast.makeCall(arena, ast.makeArray(arena, elements), "reduce", reducer_args, null), &env, alloc, &writer);
    try std.testing.expectEqual(@as(i64, 6), reduced.integer);
    const initial_args = arena.alloc(ast.Node, 2);
    initial_args[0] = ast.makeInteger(arena, 10);
    initial_args[1] = ast.makeSymbol(arena, "+");
    const with_initial = try eval(ast.makeCall(arena, ast.makeArray(arena, elements), "reduce", initial_args, null), &env, alloc, &writer);
    try std.testing.expectEqual(@as(i64, 16), with_initial.integer);
    const empty_args = arena.alloc(ast.Node, 1);
    empty_args[0] = ast.makeSymbol(arena, "+");
    const empty = try eval(ast.makeCall(arena, ast.makeArray(arena, &.{}), "reduce", empty_args, null), &env, alloc, &writer);
    try std.testing.expect(empty == .nil);
}

// C FFI. Class state owns libraries/signatures; instances own aligned buffers.
fn ffiCallError(err: EvalError, env: *Environment, allocator: std.mem.Allocator) EvalError {
    return switch (err) {
        error.ArgumentError => raiseNamed(env, allocator, "ArgumentError", "invalid FFI signature or arguments", null),
        error.TypeMismatch => raiseNamed(env, allocator, "TypeError", "incompatible FFI value", null),
        else => err,
    };
}
const FfiMemory = struct {
    words: []usize,
    size: usize,
    strings: std.heap.ArenaAllocator,
    fn destroy(raw: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *FfiMemory = @ptrCast(@alignCast(raw));
        allocator.free(self.words);
        self.strings.deinit();
        allocator.destroy(self);
    }
};
fn ffiState(cls: *value.Class, allocator: std.mem.Allocator) EvalError!*ffi.Library {
    if (cls.native_ffi) |raw| return @ptrCast(@alignCast(raw));
    const state = allocator.create(ffi.Library) catch return error.OutOfMemory;
    state.* = .{};
    cls.native_ffi = state;
    cls.native_ffi_deinit = ffi.Library.destroy;
    return state;
}
fn ffiType(v: Value) EvalError!ffi.Type {
    if (v != .symbol) return error.TypeMismatch;
    return std.meta.stringToEnum(ffi.Type, v.symbol) orelse error.ArgumentError;
}
fn ffiName(v: Value) EvalError![]const u8 {
    return switch (v) {
        .symbol => v.symbol,
        .string => v.string,
        else => error.TypeMismatch,
    };
}
fn ffiFailure(err: ffi.Error, env: *Environment, allocator: std.mem.Allocator) EvalError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.LibraryNotFound => raiseNamed(env, allocator, "LoadError", "FFI shared library could not be loaded", null),
        error.MissingSymbol => raiseNamed(env, allocator, "FFI::NotFoundError", "FFI function symbol was not found in loaded libraries", null),
        else => error.ArgumentError,
    };
}
fn ffiPointer(v: Value, env: *Environment) EvalError!?*anyopaque {
    if (v == .nil) return null;
    if (v != .object) return error.TypeMismatch;
    if (isBuiltinClass(env, v.object.class, "FFI::Function")) {
        const callback: *FfiCallback = @ptrCast(@alignCast(v.object.native_ffi orelse return error.TypeMismatch));
        return callback.code;
    }
    if (v.object.native_ffi) |raw| {
        const mem: *FfiMemory = @ptrCast(@alignCast(raw));
        return mem.words.ptr;
    }
    if (!isBuiltinClass(env, v.object.class, "FFI::Pointer")) return error.TypeMismatch;
    const address = v.object.ivars.get("@address") orelse return error.TypeMismatch;
    if (address != .integer) return error.TypeMismatch;
    return @ptrFromInt(@as(usize, @truncate(@as(u64, @bitCast(address.integer)))));
}
fn ffiSlot(kind: ffi.Type, v: Value, env: *Environment, allocator: std.mem.Allocator) EvalError!ffi.Slot {
    return switch (kind) {
        .int => .{ .integer = std.math.cast(c_int, try expectInteger(v)) orelse return error.ArgumentError },
        .pointer => .{ .pointer = try ffiPointer(v, env) },
        .string => .{ .pointer = if (v == .nil) null else blk: {
            const text = try stringArg(v);
            if (std.mem.indexOfScalar(u8, text, 0) != null) return error.ArgumentError;
            break :blk @ptrCast(allocator.dupeZ(u8, text) catch return error.OutOfMemory);
        } },
        .int_array, .string_array => .{ .pointer = if (v == .nil) null else blk: {
            if (v != .array) return error.TypeMismatch;
            const items = v.array.items;
            if (kind == .int_array) {
                const data = allocator.alloc(c_int, @max(1, items.len)) catch return error.OutOfMemory;
                for (items, 0..) |item, i| data[i] = (try ffiSlot(.int, item, env, allocator)).integer;
                break :blk @ptrCast(data.ptr);
            }
            const data = allocator.alloc(?*anyopaque, items.len + 1) catch return error.OutOfMemory;
            for (items, 0..) |item, i| data[i] = (try ffiSlot(.string, item, env, allocator)).pointer;
            data[items.len] = null;
            break :blk @ptrCast(data.ptr);
        } },
        .void => return error.ArgumentError,
    };
}
fn ffiValue(kind: ffi.Type, slot: ffi.Slot, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    return switch (kind) {
        .int_array, .string_array => return error.ArgumentError,
        .void => .{ .nil = {} },
        .int => .{ .integer = slot.integer },
        .string => if (slot.pointer) |p| .{ .string = allocator.dupe(u8, std.mem.span(@as([*:0]const u8, @ptrCast(p)))) catch return error.OutOfMemory } else .{ .nil = {} },
        .pointer => if (slot.pointer) |p| blk: {
            const object = try specialObject(env.root(), allocator, "FFI::Pointer");
            object.ivars.put(allocator, "@address", .{ .integer = @bitCast(@as(u64, @intFromPtr(p))) }) catch return error.OutOfMemory;
            break :blk .{ .object = object };
        } else .{ .nil = {} },
    };
}
fn ffiStructState(cls: *value.Class, env: *Environment) ?*ffi.Library {
    if (isBuiltinClass(env, cls, "FFI::Struct")) return null;
    var current: ?*value.Class = cls;
    while (current) |c| : (current = c.superclass) {
        if (c.native_ffi) |raw| {
            if (classInherits(cls, env.root().builtin_classes.get("FFI::Struct") orelse return null)) return @ptrCast(@alignCast(raw));
        }
    }
    return null;
}
fn evalFfiClassCall(cls: *value.Class, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const m = n.method;
    if (isBuiltinClass(env, cls, "FFI")) {
        const names = .{ .{ "Library", "FFI::Library" }, .{ "Struct", "FFI::Struct" }, .{ "Pointer", "FFI::Pointer" }, .{ "MemoryPointer", "FFI::MemoryPointer" }, .{ "Function", "FFI::Function" }, .{ "NotFoundError", "FFI::NotFoundError" } };
        inline for (names) |pair| if (std.mem.eql(u8, m, pair[0])) {
            if (n.args.len != 0) return error.ArgumentError;
            const child = try getBuiltinClass(env.root(), allocator, pair[1]);
            if (std.mem.eql(u8, m, "Library")) child.is_module = true;
            return .{ .class = child };
        };
        if (std.mem.eql(u8, m, "LIBC")) return .{ .string = "c" };
    }
    if (std.mem.eql(u8, m, "extend")) {
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        try expectArity(args, 1, 1);
        if (args[0] != .class or !isBuiltinClass(env, args[0].class, "FFI::Library")) return null;
        if (env.insideActor()) return actorError(env, allocator, "actors cannot change shared classes");
        _ = try ffiState(cls, allocator);
        return .{ .class = cls };
    }
    if (isBuiltinClass(env, cls, "FFI::Function") and std.mem.eql(u8, m, "new")) {
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        try expectArity(args, if (n.block != null) 2 else 3, if (n.block != null) 2 else 3);
        if (args[1] != .array) return error.TypeMismatch;
        const body: value.Closure = if (n.block) |node| .{ .params = node.block.params, .body = node.block.body, .env = env } else if (args[2] == .closure) args[2].closure.* else return error.TypeMismatch;
        const result = try ffiType(args[0]);
        if (result == .int_array or result == .string_array) return error.ArgumentError;
        const cb = allocator.create(FfiCallback) catch return error.OutOfMemory;
        errdefer allocator.destroy(cb);
        const types = allocator.alloc([*c]ffi.c.ffi_type, args[1].array.items.len) catch return error.OutOfMemory;
        errdefer allocator.free(types);
        const kinds = allocator.alloc(ffi.Type, types.len) catch return error.OutOfMemory;
        errdefer allocator.free(kinds);
        for (args[1].array.items, types, kinds) |arg, *abi, *kind| {
            kind.* = try ffiType(arg);
            if (kind.* == .void or kind.* == .int_array or kind.* == .string_array) return error.ArgumentError;
            abi.* = kind.abi();
        }
        var code: ?*anyopaque = null;
        const raw = ffi.c.ffi_closure_alloc(@sizeOf(ffi.c.ffi_closure), &code) orelse return error.OutOfMemory;
        errdefer ffi.c.ffi_closure_free(raw);
        cb.* = .{ .cif = undefined, .closure = @ptrCast(@alignCast(raw)), .code = code.?, .types = types, .kinds = kinds, .result = result, .body = body, .strings = std.heap.ArenaAllocator.init(allocator) };
        if (ffi.c.ffi_prep_cif(&cb.cif, ffi.c.FFI_DEFAULT_ABI, std.math.cast(c_uint, types.len) orelse return error.ArgumentError, result.abi(), types.ptr) != ffi.c.FFI_OK) return error.ArgumentError;
        if (ffi.c.ffi_prep_closure_loc(cb.closure, &cb.cif, FfiCallback.dispatch, cb, cb.code) != ffi.c.FFI_OK) return error.ArgumentError;
        const object = try specialObject(env.root(), allocator, "FFI::Function");
        @as(*Environment, @ptrCast(@alignCast(body.env))).markEscaped();
        object.native_ffi = cb;
        object.native_ffi_deinit = FfiCallback.destroy;
        return .{ .object = object };
    }
    if (isBuiltinClass(env, cls, "FFI::MemoryPointer") and std.mem.eql(u8, m, "new")) {
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        try expectArity(args, 1, 2);
        const width = if (args[0] == .symbol and (std.mem.eql(u8, args[0].symbol, "char") or std.mem.eql(u8, args[0].symbol, "uchar"))) 1 else blk: {
            const kind = try ffiType(args[0]);
            if (kind == .void or kind == .int_array or kind == .string_array) return error.ArgumentError;
            break :blk kind.size();
        };
        const count = if (args.len == 2) std.math.cast(usize, try expectInteger(args[1])) orelse return error.ArgumentError else 1;
        const size = std.math.mul(usize, width, count) catch return error.ArgumentError;
        const object = try specialObject(env.root(), allocator, "FFI::MemoryPointer");
        try ffiAllocateMemory(object, size, allocator);
        return .{ .object = object };
    }
    const struct_base = env.root().builtin_classes.get("FFI::Struct");
    const is_struct = if (struct_base) |base| classInherits(cls, base) else false;
    if (is_struct and std.mem.eql(u8, m, "layout")) {
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        if (args.len == 0 or args.len % 2 != 0 or cls.native_ffi != null) return error.ArgumentError;
        const state = allocator.create(ffi.Library) catch return error.OutOfMemory;
        state.* = .{};
        errdefer ffi.Library.destroy(state, allocator);
        var i: usize = 0;
        while (i < args.len) : (i += 2) state.addField(allocator, try ffiName(args[i]), try ffiType(args[i + 1])) catch |err| return ffiFailure(err, env, allocator);
        cls.native_ffi = state;
        cls.native_ffi_deinit = ffi.Library.destroy;
        return .{ .nil = {} };
    }
    if (ffiStructState(cls, env)) |state| {
        if (std.mem.eql(u8, m, "size")) {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .integer = @intCast(state.byteSize()) };
        }
        if (std.mem.eql(u8, m, "offset_of")) {
            const args = try evalArguments(n.args, env, allocator, writer);
            defer allocator.free(args);
            try expectArity(args, 1, 1);
            const name = try ffiName(args[0]);
            for (state.fields.items) |field| if (std.mem.eql(u8, name, field.name)) return .{ .integer = @intCast(field.offset) };
            return error.ArgumentError;
        }
        if (std.mem.eql(u8, m, "new")) {
            if (n.args.len != 0) return error.ArgumentError;
            const object = allocator.create(value.Object) catch return error.OutOfMemory;
            object.* = .{ .class = cls };
            env.root().registerObject(object) catch return error.OutOfMemory;
            try ffiAllocateMemory(object, state.byteSize(), allocator);
            return .{ .object = object };
        }
        return null;
    }
    if (is_struct or cls.native_ffi == null) return null;
    const state: *ffi.Library = @ptrCast(@alignCast(cls.native_ffi.?));
    if (std.mem.eql(u8, m, "ffi_lib")) {
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        try expectArity(args, 1, null);
        for (args) |arg| {
            if (arg == .array) {
                var opened = false;
                for (arg.array.items) |candidate| {
                    state.open(allocator, try stringArg(candidate)) catch |err| {
                        if (err == error.LibraryNotFound) continue;
                        return ffiFailure(err, env, allocator);
                    };
                    opened = true;
                    break;
                }
                if (!opened) return ffiFailure(error.LibraryNotFound, env, allocator);
            } else state.open(allocator, try stringArg(arg)) catch |err| return ffiFailure(err, env, allocator);
        }
        return .{ .nil = {} };
    }
    if (std.mem.eql(u8, m, "attach_function")) {
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        try expectArity(args, 3, 4);
        const name = try ffiName(args[0]);
        const symbol = if (args.len == 4) try ffiName(args[1]) else name;
        const types = args[args.len - 2];
        if (types != .array) return error.TypeMismatch;
        const mapped = allocator.alloc(ffi.Type, types.array.items.len) catch return error.OutOfMemory;
        defer allocator.free(mapped);
        for (types.array.items, mapped) |v, *t| t.* = try ffiType(v);
        state.attach(allocator, name, symbol, mapped, try ffiType(args[args.len - 1])) catch |err| return ffiFailure(err, env, allocator);
        return .{ .nil = {} };
    }
    const function = state.functions.get(m) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    try expectArity(args, function.args.len, function.args.len);
    var temporary = std.heap.ArenaAllocator.init(allocator);
    defer temporary.deinit();
    const slots = temporary.allocator().alloc(ffi.Slot, args.len) catch return error.OutOfMemory;
    const pointers = temporary.allocator().alloc(?*anyopaque, args.len) catch return error.OutOfMemory;
    for (args, function.args, slots) |v, kind, *slot| slot.* = try ffiSlot(kind, v, env, temporary.allocator());
    var context = FfiCallContext{ .env = env, .allocator = allocator, .writer = writer };
    const previous = ffi_active_call;
    ffi_active_call = &context;
    defer ffi_active_call = previous;
    const result = function.call(slots, pointers);
    if (context.failure) |err| return err;
    // Integer arrays are in/out buffers. String arrays are copied input vectors.
    for (args, function.args, slots) |arg, kind, slot| {
        if (kind == .int_array and arg == .array) {
            const data: [*]c_int = @ptrCast(@alignCast(slot.pointer.?));
            for (arg.array.items, 0..) |*item, i| item.* = .{ .integer = data[i] };
        }
    }
    return try ffiValue(function.result, result, env, allocator);
}
fn evalFfiObjectCall(object: *value.Object, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (isBuiltinClass(env, object.class, "FFI::Function")) {
        if (std.mem.eql(u8, n.method, "to_ptr")) {
            if (n.args.len != 0) return error.ArgumentError;
            const pointer = try ffiValue(.pointer, .{ .pointer = try ffiPointer(.{ .object = object }, env) }, env, allocator);
            pointer.object.ivars.put(allocator, "@owner", .{ .object = object }) catch return error.OutOfMemory;
            return pointer;
        }
        return null;
    }
    if (isBuiltinClass(env, object.class, "FFI::MemoryPointer")) return evalFfiMemoryCall(object, n, env, allocator, writer);
    if (isBuiltinClass(env, object.class, "FFI::Pointer")) {
        if (std.mem.eql(u8, n.method, "address") or std.mem.eql(u8, n.method, "to_i")) {
            if (n.args.len != 0) return error.ArgumentError;
            return object.ivars.get("@address") orelse Value{ .integer = 0 };
        }
        if (std.mem.eql(u8, n.method, "null?")) {
            if (n.args.len != 0) return error.ArgumentError;
            const address = object.ivars.get("@address") orelse Value{ .integer = 0 };
            if (address != .integer) return error.TypeMismatch;
            return .{ .boolean = address.integer == 0 };
        }
        return null;
    }
    const raw = object.native_ffi orelse return null;
    const memory: *FfiMemory = @ptrCast(@alignCast(raw));
    const state = ffiStructState(object.class, env) orelse return null;
    if (std.mem.eql(u8, n.method, "to_ptr")) {
        if (n.args.len != 0) return error.ArgumentError;
        const pointer = try ffiValue(.pointer, .{ .pointer = memory.words.ptr }, env, allocator);
        pointer.object.ivars.put(allocator, "@owner", .{ .object = object }) catch return error.OutOfMemory;
        return pointer;
    }
    if (!std.mem.eql(u8, n.method, "[]") and !std.mem.eql(u8, n.method, "[]=")) return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const write = std.mem.eql(u8, n.method, "[]=");
    try expectArity(args, if (write) 2 else 1, if (write) 2 else 1);
    const name = try ffiName(args[0]);
    for (state.fields.items) |field| if (std.mem.eql(u8, field.name, name)) {
        const ptr = std.mem.sliceAsBytes(memory.words).ptr + field.offset;
        if (write) {
            const slot = try ffiSlot(field.kind, args[1], env, memory.strings.allocator());
            if (field.kind == .pointer) object.ivars.put(allocator, field.name, args[1]) catch return error.OutOfMemory;
            switch (field.kind) {
                .int => @as(*c_int, @ptrCast(@alignCast(ptr))).* = slot.integer,
                .string, .pointer => @as(*?*anyopaque, @ptrCast(@alignCast(ptr))).* = slot.pointer,
                .void, .int_array, .string_array => unreachable,
            }
            return args[1];
        }
        const slot: ffi.Slot = switch (field.kind) {
            .int => .{ .integer = @as(*c_int, @ptrCast(@alignCast(ptr))).* },
            .string, .pointer => .{ .pointer = @as(*?*anyopaque, @ptrCast(@alignCast(ptr))).* },
            .void, .int_array, .string_array => unreachable,
        };
        return try ffiValue(field.kind, slot, env, allocator);
    };
    return error.ArgumentError;
}

fn ffiAllocateMemory(object: *value.Object, size: usize, allocator: std.mem.Allocator) EvalError!void {
    const memory = allocator.create(FfiMemory) catch return error.OutOfMemory;
    errdefer allocator.destroy(memory);
    const words = allocator.alloc(usize, @max(1, std.math.divCeil(usize, size, @sizeOf(usize)) catch return error.ArgumentError)) catch return error.OutOfMemory;
    @memset(words, 0);
    memory.* = .{ .words = words, .size = size, .strings = std.heap.ArenaAllocator.init(allocator) };
    object.native_ffi = memory;
    object.native_ffi_deinit = FfiMemory.destroy;
}

fn evalFfiMemoryCall(object: *value.Object, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const memory: *FfiMemory = @ptrCast(@alignCast(object.native_ffi orelse return error.TypeMismatch));
    const bytes = std.mem.sliceAsBytes(memory.words)[0..memory.size];
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const m = n.method;
    if (std.mem.eql(u8, m, "size")) {
        try expectArity(args, 0, 0);
        return .{ .integer = @intCast(memory.size) };
    }
    if (std.mem.eql(u8, m, "to_ptr")) {
        try expectArity(args, 0, 0);
        const pointer = try ffiValue(.pointer, .{ .pointer = memory.words.ptr }, env, allocator);
        pointer.object.ivars.put(allocator, "@owner", .{ .object = object }) catch return error.OutOfMemory;
        return pointer;
    }
    if (std.mem.eql(u8, m, "read_int") or std.mem.eql(u8, m, "write_int")) {
        const write = std.mem.eql(u8, m, "write_int");
        try expectArity(args, if (write) 1 else 0, if (write) 1 else 0);
        if (bytes.len < @sizeOf(c_int)) return error.ArgumentError;
        const ptr: *c_int = @ptrCast(@alignCast(bytes.ptr));
        if (write) ptr.* = (try ffiSlot(.int, args[0], env, allocator)).integer;
        return if (write) .{ .object = object } else .{ .integer = ptr.* };
    }
    if (std.mem.eql(u8, m, "write_array_of_int")) {
        try expectArity(args, 1, 1);
        if (args[0] != .array) return error.TypeMismatch;
        const items = args[0].array.items;
        if (items.len > bytes.len / @sizeOf(c_int)) return error.ArgumentError;
        // Validate every element before mutating the shared buffer.
        for (items) |item| _ = try ffiSlot(.int, item, env, allocator);
        const ptr: [*]c_int = @ptrCast(@alignCast(bytes.ptr));
        for (items, 0..) |item, i| ptr[i] = (try ffiSlot(.int, item, env, allocator)).integer;
        return .{ .object = object };
    }
    if (std.mem.eql(u8, m, "read_array_of_int")) {
        try expectArity(args, 1, 1);
        const count = std.math.cast(usize, try expectInteger(args[0])) orelse return error.ArgumentError;
        if (count > bytes.len / @sizeOf(c_int)) return error.ArgumentError;
        const list = allocator.create(std.ArrayList(Value)) catch return error.OutOfMemory;
        list.* = .empty;
        const ptr: [*]c_int = @ptrCast(@alignCast(bytes.ptr));
        for (0..count) |i| list.append(allocator, .{ .integer = ptr[i] }) catch return error.OutOfMemory;
        return .{ .array = list };
    }
    if (std.mem.eql(u8, m, "write_string")) {
        try expectArity(args, 1, 1);
        const text = try stringArg(args[0]);
        if (text.len >= bytes.len) return error.ArgumentError;
        @memcpy(bytes[0..text.len], text);
        bytes[text.len] = 0;
        return .{ .object = object };
    }
    if (std.mem.eql(u8, m, "read_string")) {
        try expectArity(args, 0, 1);
        const count = if (args.len == 1) std.math.cast(usize, try expectInteger(args[0])) orelse return error.ArgumentError else std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len;
        if (count > bytes.len) return error.ArgumentError;
        return .{ .string = allocator.dupe(u8, bytes[0..count]) catch return error.OutOfMemory };
    }
    return null;
}

const FfiCallContext = struct {
    env: *Environment,
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    failure: ?EvalError = null,
};
threadlocal var ffi_active_call: ?*FfiCallContext = null;

const FfiCallback = struct {
    cif: ffi.c.ffi_cif,
    closure: *ffi.c.ffi_closure,
    code: *anyopaque,
    types: [][*c]ffi.c.ffi_type,
    kinds: []ffi.Type,
    result: ffi.Type,
    body: value.Closure,
    strings: std.heap.ArenaAllocator,

    fn destroy(raw: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *FfiCallback = @ptrCast(@alignCast(raw));
        ffi.c.ffi_closure_free(self.closure);
        allocator.free(self.types);
        allocator.free(self.kinds);
        self.strings.deinit();
        allocator.destroy(self);
    }
    fn dispatch(_: [*c]ffi.c.ffi_cif, result: ?*anyopaque, arguments: [*c]?*anyopaque, data: ?*anyopaque) callconv(.c) void {
        const self: *FfiCallback = @ptrCast(@alignCast(data.?));
        // A callback cannot unwind through C. Return zero and report the first
        // error at the enclosing FFI call boundary.
        if (self.result == .int) {
            @as(*ffi.c.ffi_arg, @ptrCast(@alignCast(result.?))).* = 0;
        } else if (self.result != .void) {
            @as(*?*anyopaque, @ptrCast(@alignCast(result.?))).* = null;
        }
        const context = ffi_active_call orelse return;
        if (context.failure != null) return;
        self.invoke(context, result, arguments) catch |err| {
            context.failure = err;
        };
    }
    fn invoke(self: *FfiCallback, context: *FfiCallContext, result: ?*anyopaque, arguments: [*c]?*anyopaque) EvalError!void {
        const args = context.allocator.alloc(Value, self.kinds.len) catch return error.OutOfMemory;
        defer context.allocator.free(args);
        for (self.kinds, args, 0..) |kind, *arg, i| {
            const slot: ffi.Slot = if (kind == .int) .{ .integer = @as(*c_int, @ptrCast(@alignCast(arguments[i].?))).* } else .{ .pointer = @as(*?*anyopaque, @ptrCast(@alignCast(arguments[i].?))).* };
            arg.* = try ffiValue(kind, slot, context.env, context.allocator);
        }
        const returned = try invokeClosureValues(&self.body, args, context.allocator, context.writer);
        if (self.result == .void) return;
        const slot = try ffiSlot(self.result, returned, context.env, self.strings.allocator());
        if (self.result == .int) {
            @as(*ffi.c.ffi_sarg, @ptrCast(@alignCast(result.?))).* = slot.integer;
        } else {
            @as(*?*anyopaque, @ptrCast(@alignCast(result.?))).* = slot.pointer;
        }
    }
};

//------------------------------------------------------------------------------
// JavaScript interop (`require 'js'`)
//------------------------------------------------------------------------------
//
// `JS` reaches the page's JavaScript in the browser runtime (see `js.zig`).
// JavaScript objects are `JS::Object` instances wrapping a host handle;
// primitives convert both ways (undefined/null <-> nil, booleans, numbers,
// strings), and Fola arrays, hashes and blocks become JavaScript arrays,
// plain objects and functions. Any method a `JS::Object` doesn't define
// itself reaches the JavaScript object: `el.textContent = "hi"` sets a
// property, `document.getElementById("app")` calls a method, `el.id` reads
// a property, and a block becomes the last argument, as a function.

/// A `JS::Object`'s host handle, owned by the object.
const JsRef = struct {
    handle: js.Handle,

    fn destroy(raw: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *JsRef = @ptrCast(@alignCast(raw));
        js.release(self.handle);
        allocator.destroy(self);
    }
};

/// `puts` (`String(x)`) or `inspect` text for a `JS::Object`.
fn writeJsText(writer: *std.Io.Writer, h: js.Handle, allocator: std.mem.Allocator, inspect: bool) error{ WriteFailed, OutOfMemory }!void {
    const text_handle = (if (inspect) js.describe(h) else js.toString(h)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return writer.writeAll("#<JS::Object>"),
    };
    const text = js.readString(allocator, text_handle) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return writer.writeAll("#<JS::Object>"),
    };
    defer allocator.free(text);
    if (inspect) try writer.print("#<JS::Object {s}>", .{text}) else try writer.writeAll(text);
}

/// Fola blocks handed to JavaScript as functions, by callback id. They live
/// as long as the page: JavaScript may call a listener at any time.
var js_callbacks: std.ArrayListUnmanaged(value.Closure) = .empty;
/// The error a callback raised while Fola code further up the stack was
/// waiting on JavaScript (see `js.Error.Unwind`).
var js_pending_error: ?EvalError = null;

fn jsRefOf(object: *value.Object) ?js.Handle {
    if (!object.class.is_builtin or !std.mem.eql(u8, object.class.name, "JS::Object")) return null;
    const raw = object.native_ffi orelse return null;
    return @as(*JsRef, @ptrCast(@alignCast(raw))).handle;
}

/// Raise the Fola side of a failed host call.
fn jsFailure(err: js.Error, env: *Environment, allocator: std.mem.Allocator) EvalError {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unavailable => return raiseNamed(env, allocator, "NotImplementedError", "JavaScript is not available here: JS needs the browser runtime (fola build --target web)", null),
        error.Unwind => {
            const pending = js_pending_error orelse return raiseNamed(env, allocator, "JS::Error", "a callback failed", null);
            js_pending_error = null;
            return pending;
        },
        error.Thrown => {
            const exception = js.takeException();
            defer js.release(exception);
            const message = js.stringify(allocator, exception) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => allocator.dupe(u8, "JavaScript exception") catch return error.OutOfMemory,
            };
            return raiseNamed(env, allocator, "JS::Error", message, null);
        },
    }
}

/// Wrap `h` (which the new object takes over) as a `JS::Object`.
fn jsWrap(env: *Environment, allocator: std.mem.Allocator, h: js.Handle) EvalError!Value {
    errdefer js.release(h);
    const ref = allocator.create(JsRef) catch return error.OutOfMemory;
    errdefer allocator.destroy(ref);
    const object = try specialObject(env.root(), allocator, "JS::Object");
    ref.* = .{ .handle = h };
    object.native_ffi = ref;
    object.native_ffi_deinit = JsRef.destroy;
    return .{ .object = object };
}

/// The Fola value for `h`, which this consumes: primitives convert, the
/// rest is wrapped.
fn jsToValue(env: *Environment, allocator: std.mem.Allocator, h: js.Handle) EvalError!Value {
    switch (js.kind(h)) {
        .undefined, .null => {
            js.release(h);
            return .nil;
        },
        .boolean => {
            js.release(h);
            return .{ .boolean = h == js.true_handle };
        },
        .number => {
            defer js.release(h);
            const x = js.toNumber(h);
            // Integral numbers JavaScript represents exactly are Integers.
            if (x == @trunc(x) and @abs(x) <= 9007199254740991.0) return .{ .integer = @intFromFloat(x) };
            return .{ .float = x };
        },
        .string => return .{ .string = js.readString(allocator, h) catch |err| return jsFailure(err, env, allocator) },
        .object => return jsWrap(env, allocator, h),
    }
}

/// A Fola block as a JavaScript function.
fn jsFunction(env: *Environment, closure: value.Closure) EvalError!js.Handle {
    const id = js_callbacks.items.len;
    js_callbacks.append(std.heap.page_allocator, closure) catch return error.OutOfMemory;
    @as(*Environment, @ptrCast(@alignCast(closure.env))).markEscaped();
    return js.function(@intCast(id)) catch |err| jsFailure(err, env, std.heap.page_allocator);
}

/// A new handle for the JavaScript form of `v` (the caller releases it).
fn jsFromValue(env: *Environment, allocator: std.mem.Allocator, v: Value, depth: usize) EvalError!js.Handle {
    if (depth > 64) return raiseNamed(env, allocator, "ArgumentError", "nesting too deep to convert to JavaScript", null);
    const fail = struct {
        fn f(e: *Environment, a: std.mem.Allocator, err: js.Error) EvalError {
            return jsFailure(err, e, a);
        }
    }.f;
    return switch (v) {
        .nil => js.null_handle,
        .boolean => |b| js.boolean(b),
        .integer => |i| js.number(@floatFromInt(i)) catch |err| fail(env, allocator, err),
        .float => |x| js.number(x) catch |err| fail(env, allocator, err),
        .string, .symbol => |s| js.string(s) catch |err| fail(env, allocator, err),
        .array => |list| blk: {
            const out = js.arrayNew() catch |err| return fail(env, allocator, err);
            errdefer js.release(out);
            for (list.items) |item| {
                const h = try jsFromValue(env, allocator, item, depth + 1);
                js.arrayPush(out, h);
                js.release(h);
            }
            break :blk out;
        },
        .hash => |table| blk: {
            const out = js.objectNew() catch |err| return fail(env, allocator, err);
            errdefer js.release(out);
            for (table.entries.keys(), table.entries.values()) |encoded, item| {
                const key = switch (hash.decodeKey(encoded)) {
                    .string, .symbol => |s| js.string(s) catch |err| return fail(env, allocator, err),
                    else => |k| inner: {
                        var text: std.Io.Writer.Allocating = .init(allocator);
                        defer text.deinit();
                        writeValue(&text.writer, k, allocator) catch return error.OutOfMemory;
                        break :inner js.string(text.written()) catch |err| return fail(env, allocator, err);
                    },
                };
                defer js.release(key);
                const h = try jsFromValue(env, allocator, item, depth + 1);
                defer js.release(h);
                js.set(out, key, h) catch |err| return fail(env, allocator, err);
            }
            break :blk out;
        },
        .closure => |c| try jsFunction(env, c.*),
        .object => |o| if (jsRefOf(o)) |h| blk: {
            // A fresh reference, so the caller can release it either way.
            const copy = js.arrayNew() catch |err| return fail(env, allocator, err);
            defer js.release(copy);
            js.arrayPush(copy, h);
            break :blk js.arrayGet(copy, 0) catch |err| fail(env, allocator, err);
        } else raiseNamed(env, allocator, "TypeError", try std.fmt.allocPrint(allocator, "can't convert {s} into a JavaScript value", .{o.class.name}), null),
        else => raiseNamed(env, allocator, "TypeError", try std.fmt.allocPrint(allocator, "can't convert {s} into a JavaScript value", .{v.typeName()}), null),
    };
}

/// A JavaScript array of `args`, plus `block` (as a function) last.
fn jsArguments(env: *Environment, allocator: std.mem.Allocator, args: []const Value, block: ?value.Closure) EvalError!js.Handle {
    const list = js.arrayNew() catch |err| return jsFailure(err, env, allocator);
    errdefer js.release(list);
    for (args) |arg| {
        const h = try jsFromValue(env, allocator, arg, 0);
        js.arrayPush(list, h);
        js.release(h);
    }
    if (block) |b| {
        const h = try jsFunction(env, b);
        js.arrayPush(list, h);
        js.release(h);
    }
    return list;
}

fn jsKey(env: *Environment, allocator: std.mem.Allocator, key: Value) EvalError!js.Handle {
    return switch (key) {
        .string, .symbol, .integer => jsFromValue(env, allocator, key, 0),
        else => error.TypeMismatch,
    };
}

fn jsString(env: *Environment, allocator: std.mem.Allocator, h: js.Error!js.Handle) EvalError![]u8 {
    const handle = h catch |err| return jsFailure(err, env, allocator);
    return js.readString(allocator, handle) catch |err| jsFailure(err, env, allocator);
}

fn jsBlock(n: *ast.CallNode, env: *Environment) ?value.Closure {
    const node = n.block orelse return null;
    if (node != .block) return null;
    return .{ .params = node.block.params, .body = node.block.body, .env = env };
}

const JsModuleMethod = enum { @"available?", global, window, document, eval, function, undefined, null, Object, Error };

/// `JS.<method>`.
fn evalJsClassCall(class_obj: *value.Class, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (!isBuiltinClass(env, class_obj, "JS")) return null;
    const method = std.meta.stringToEnum(JsModuleMethod, n.method) orelse return null;
    switch (method) {
        .Object, .Error => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .class = try getBuiltinClass(env.root(), allocator, if (method == .Object) "JS::Object" else "JS::Error") };
        },
        .@"available?" => {
            if (n.args.len != 0) return error.ArgumentError;
            return .{ .boolean = js.enabled };
        },
        else => {},
    }
    if (!js.enabled) return jsFailure(error.Unavailable, env, allocator);
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .Object, .Error, .@"available?" => unreachable,
        .global, .window => {
            try expectArity(args, 0, 0);
            return try jsWrap(env, allocator, js.global_handle);
        },
        .undefined, .null => {
            try expectArity(args, 0, 0);
            return try jsWrap(env, allocator, if (method == .undefined) js.undefined_handle else js.null_handle);
        },
        .document => {
            try expectArity(args, 0, 0);
            const key = js.string("document") catch |err| return jsFailure(err, env, allocator);
            defer js.release(key);
            return try jsToValue(env, allocator, js.get(js.global_handle, key) catch |err| return jsFailure(err, env, allocator));
        },
        .eval => {
            try expectArity(args, 1, 1);
            return try jsToValue(env, allocator, js.eval(try stringArg(args[0])) catch |err| return jsFailure(err, env, allocator));
        },
        .function => {
            try expectArity(args, 0, 1);
            const body: value.Closure = jsBlock(n, env) orelse if (args.len == 1 and args[0] == .closure) args[0].closure.* else return error.NoBlockGiven;
            return try jsWrap(env, allocator, try jsFunction(env, body));
        },
    }
}

/// Methods every Fola object answers that a `JS::Object` keeps for itself;
/// reach JavaScript properties of these names with `obj[:name]` or
/// `obj.call(:name, ...)`.
const js_fola_methods = [_][]const u8{
    "class",              "is_a?",                      "kind_of?",              "instance_of?",      "nil?",
    "object_id",          "respond_to?",                "send",                  "__send__",          "public_send",
    "tap",                "then",                       "yield_self",            "itself",            "freeze",
    "frozen?",            "dup",                        "clone",                 "equal?",            "hash",
    "instance_variables", "instance_variable_get",      "instance_variable_set", "method",            "methods",
    "singleton_class",    "define_singleton_method",    "extend",                "display",           "!",
    "!=",                 "instance_variable_defined?", "public_methods",        "singleton_methods",
};

/// Methods on `JS::Object` instances.
fn evalJsObjectCall(object: *value.Object, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const h = jsRefOf(object) orelse return null;
    const m = n.method;
    for (js_fola_methods) |name| if (std.mem.eql(u8, m, name)) return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const block = jsBlock(n, env);
    const fail = struct {
        fn f(e: *Environment, a: std.mem.Allocator, err: js.Error) EvalError {
            return jsFailure(err, e, a);
        }
    }.f;

    if (std.mem.eql(u8, m, "[]")) {
        try expectArity(args, 1, 1);
        const key = try jsKey(env, allocator, args[0]);
        defer js.release(key);
        return try jsToValue(env, allocator, js.get(h, key) catch |err| return fail(env, allocator, err));
    }
    if (std.mem.eql(u8, m, "[]=")) {
        try expectArity(args, 2, 2);
        const key = try jsKey(env, allocator, args[0]);
        defer js.release(key);
        const item = try jsFromValue(env, allocator, args[1], 0);
        defer js.release(item);
        js.set(h, key, item) catch |err| return fail(env, allocator, err);
        return args[1];
    }
    if (std.mem.eql(u8, m, "call")) {
        try expectArity(args, 1, null);
        const key = try jsKey(env, allocator, args[0]);
        defer js.release(key);
        const list = try jsArguments(env, allocator, args[1..], block);
        defer js.release(list);
        return try jsToValue(env, allocator, js.method(h, key, list) catch |err| return fail(env, allocator, err));
    }
    if (std.mem.eql(u8, m, "apply") or std.mem.eql(u8, m, "new")) {
        const list = try jsArguments(env, allocator, args, block);
        defer js.release(list);
        const result = if (m[0] == 'a') js.call(h, js.undefined_handle, list) else js.construct(h, list);
        return try jsToValue(env, allocator, result catch |err| return fail(env, allocator, err));
    }
    if (std.mem.eql(u8, m, "typeof")) {
        try expectArity(args, 0, 0);
        return .{ .string = try jsString(env, allocator, js.typeOf(h)) };
    }
    if (std.mem.eql(u8, m, "to_s") or std.mem.eql(u8, m, "to_str")) {
        try expectArity(args, 0, 0);
        return .{ .string = try jsString(env, allocator, js.toString(h)) };
    }
    if (std.mem.eql(u8, m, "inspect")) {
        try expectArity(args, 0, 0);
        const text = try jsString(env, allocator, js.describe(h));
        return .{ .string = std.fmt.allocPrint(allocator, "#<JS::Object {s}>", .{text}) catch return error.OutOfMemory };
    }
    if (std.mem.eql(u8, m, "to_f") or std.mem.eql(u8, m, "to_i")) {
        try expectArity(args, 0, 0);
        const x = js.toNumber(h);
        if (m[3] == 'f') return .{ .float = x };
        if (std.math.isNan(x) or std.math.isInf(x)) return .{ .integer = 0 };
        return .{ .integer = std.math.lossyCast(i64, @trunc(x)) };
    }
    if (std.mem.eql(u8, m, "to_a")) {
        try expectArity(args, 0, 0);
        const list = js.toArray(h) catch |err| return fail(env, allocator, err);
        defer js.release(list);
        const len = js.arrayLength(list) catch |err| return fail(env, allocator, err);
        const out = array.create(allocator) catch return error.OutOfMemory;
        for (0..len) |i| {
            const item = js.arrayGet(list, i) catch |err| return fail(env, allocator, err);
            out.append(allocator, try jsToValue(env, allocator, item)) catch return error.OutOfMemory;
        }
        return .{ .array = out };
    }
    if (std.mem.eql(u8, m, "each")) {
        try expectArity(args, 0, 0);
        var body = block orelse return error.NoBlockGiven;
        const list = js.toArray(h) catch |err| return fail(env, allocator, err);
        defer js.release(list);
        const len = js.arrayLength(list) catch |err| return fail(env, allocator, err);
        for (0..len) |i| {
            const item = try jsToValue(env, allocator, js.arrayGet(list, i) catch |err| return fail(env, allocator, err));
            _ = try invokeClosureValues(&body, &.{item}, allocator, writer);
        }
        return .{ .object = object };
    }
    if (std.mem.eql(u8, m, "==") or std.mem.eql(u8, m, "eql?") or std.mem.eql(u8, m, "===")) {
        try expectArity(args, 1, 1);
        const other = jsFromValue(env, allocator, args[0], 0) catch |err| switch (err) {
            // Something with no JavaScript form equals no JavaScript value.
            error.RaisedException => {
                env.root().pending_exception = .nil;
                env.root().current_exception = .nil;
                return .{ .boolean = false };
            },
            else => return err,
        };
        defer js.release(other);
        return .{ .boolean = js.strictEqual(h, other) };
    }
    if (std.mem.eql(u8, m, "instanceof?")) {
        try expectArity(args, 1, 1);
        const constructor = try jsFromValue(env, allocator, args[0], 0);
        defer js.release(constructor);
        return .{ .boolean = js.instanceOf(h, constructor) catch |err| return fail(env, allocator, err) };
    }

    // Anything else is the JavaScript object's own: `name = value` sets a
    // property, a function property is called, and any other is read.
    if (m.len > 1 and m[m.len - 1] == '=' and std.mem.indexOfAny(u8, m[0 .. m.len - 1], "=!<>") == null) {
        try expectArity(args, 1, 1);
        const key = js.string(m[0 .. m.len - 1]) catch |err| return fail(env, allocator, err);
        defer js.release(key);
        const item = try jsFromValue(env, allocator, args[0], 0);
        defer js.release(item);
        js.set(h, key, item) catch |err| return fail(env, allocator, err);
        return args[0];
    }
    const key = js.string(m) catch |err| return fail(env, allocator, err);
    defer js.release(key);
    const property = js.get(h, key) catch |err| return fail(env, allocator, err);
    const is_function = js.kind(property) == .object and blk: {
        const type_name = js.readString(allocator, js.typeOf(property) catch |err| return fail(env, allocator, err)) catch |err| return fail(env, allocator, err);
        defer allocator.free(type_name);
        break :blk std.mem.eql(u8, type_name, "function");
    };
    if (is_function) {
        js.release(property);
        const list = try jsArguments(env, allocator, args, block);
        defer js.release(list);
        return try jsToValue(env, allocator, js.method(h, key, list) catch |err| return fail(env, allocator, err));
    }
    if (args.len != 0 or block != null) {
        js.release(property);
        const message = std.fmt.allocPrint(allocator, "undefined method '{s}' for a JS::Object (its '{s}' property is not a function)", .{ m, m }) catch return error.OutOfMemory;
        return raiseNamed(env, allocator, "NoMethodError", message, null);
    }
    return try jsToValue(env, allocator, property);
}

/// `fola_js_callback(id, args)`: JavaScript calling Fola callback `id` with
/// the arguments in array handle `args_handle`. Returns the result's handle,
/// `-2` when the callback raised and Fola code is waiting further up the
/// stack (the error then unwinds to it), or `-1` when it raised from the
/// event loop (the error has been reported).
pub fn jsInvokeCallback(id: i32, args_handle: js.Handle) i32 {
    const session = js.session orelse return -1;
    const index = std.math.cast(usize, id) orelse return -1;
    if (index >= js_callbacks.items.len) return -1;
    var closure = js_callbacks.items[index];
    const env: *Environment = @ptrCast(@alignCast(closure.env));
    const nested = js.active;
    js.active = true;
    defer js.active = nested;
    const result = jsRunCallback(&closure, env, session.allocator, session.writer, args_handle);
    if (!nested) session.writer.flush() catch {};
    if (result) |h| return h else |err| {
        if (nested) {
            js_pending_error = err;
            return -2;
        }
        session.report(err);
        return -1;
    }
}

fn jsRunCallback(closure: *value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer, args_handle: js.Handle) EvalError!js.Handle {
    const len = js.arrayLength(args_handle) catch |err| return jsFailure(err, env, allocator);
    const args = allocator.alloc(Value, len) catch return error.OutOfMemory;
    defer allocator.free(args);
    for (args, 0..) |*arg, i| {
        arg.* = try jsToValue(env, allocator, js.arrayGet(args_handle, i) catch |err| return jsFailure(err, env, allocator));
    }
    const returned = invokeClosureValues(closure, args, allocator, writer) catch |err| switch (err) {
        error.Return => .nil,
        else => return err,
    };
    return jsFromValue(env, allocator, returned, 0);
}

//------------------------------------------------------------------------------
// Profiling (`require 'profile'`)
//------------------------------------------------------------------------------
//
// `Profile` drives the built-in profiler (see `profiler.zig`):
//
//     Profile.start                  # or Profile.start(interval: 0.0005)
//     ... code to profile ...
//     Profile.stop
//     Profile.print_report           # or Profile.print_report(limit: 10)
//
// `Profile.profile { ... }` profiles a block (stopping however it ends),
// `Profile.report(format: :text | :html | :collapsed)` returns the report,
// `Profile.save(path)` writes it (in the format the extension names),
// `Profile.flamegraph` returns the collapsed stacks, `Profile.hotspots` the
// hottest functions, and `Profile.result` the raw data as a Hash (functions,
// allocations, objects by type, collapsed stacks).

/// A method's profiler label: `Owner#name`, or `Owner.name` for a singleton
/// method. Top-level methods are `Object`'s, as in Ruby.
const ProfileFunctionLabel = struct {
    func: *value.UserFunction,

    pub fn label(self: ProfileFunctionLabel, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const owner = if (self.func.owner) |c| c.name else "Object";
        try w.print("{s}{s}{s}", .{ owner, if (self.func.kind == .singleton) "." else "#", self.func.name });
    }
};

/// A block's profiler label: where it was written, as `block (file:line)`.
const ProfileBlockLabel = struct {
    closure: *const value.Closure,
    env: *Environment,

    pub fn label(self: ProfileBlockLabel, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const root = self.env.root();
        const path = self.env.active_path orelse root.active_path orelse root.script_path orelse "(eval)";
        try w.print("block ({s}:{d})", .{ std.fs.path.basename(path), nodeLine(self.closure.body) });
    }
};

fn nodeKey(node: ast.Node) usize {
    return switch (node) {
        inline else => |n| @intFromPtr(n),
    };
}

fn nodeLine(node: ast.Node) u32 {
    return switch (node) {
        inline else => |n| if (@hasField(@TypeOf(n.*), "loc")) n.loc.line else 0,
    };
}

const ProfileMethod = enum { start, stop, @"running?", reset, print_report, report, result, profile, flamegraph, hotspots, save };

fn evalProfileClassCall(class_obj: *value.Class, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (!isBuiltinClass(env, class_obj, "Profile")) return null;
    const method = std.meta.stringToEnum(ProfileMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .start => return .{ .boolean = try profileStart(args, env, allocator) },
        .stop => {
            try expectArity(args, 0, 0);
            return .{ .boolean = profiler.stop() };
        },
        .@"running?" => {
            try expectArity(args, 0, 0);
            return .{ .boolean = profiler.isRunning() };
        },
        .reset => {
            try expectArity(args, 0, 0);
            profiler.reset();
            return .nil;
        },
        .print_report => {
            try expectArity(args, 0, 1);
            const options = try profileReportOptions(args, 0, .text, env, allocator);
            profiler.writeReport(writer, options) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.WriteFailed => error.WriteFailed,
            };
            return .nil;
        },
        .report => {
            try expectArity(args, 0, 1);
            return .{ .string = try profileReportText(try profileReportOptions(args, 0, .text, env, allocator), allocator) };
        },
        .flamegraph => {
            try expectArity(args, 0, 0);
            if (profiler.results() == null) return .nil;
            return .{ .string = try profileReportText(.{ .format = .collapsed }, allocator) };
        },
        .hotspots => {
            try expectArity(args, 0, 1);
            return try profileHotspots(args, env, allocator);
        },
        .save => {
            // Profile.save(path, format: :html, limit: 20)
            try expectArity(args, 1, 2);
            const path = switch (args[0]) {
                .string => |p| p,
                else => return error.TypeMismatch,
            };
            const options = try profileReportOptions(args, 1, profiler.Format.fromPath(path), env, allocator);
            const text = try profileReportText(options, allocator);
            defer allocator.free(text);
            _ = file.writeFile(fileIo(env), path, text, false) catch |err| return fileError(env, allocator, err, path);
            return .{ .string = path };
        },
        .result => {
            try expectArity(args, 0, 0);
            return try profileResult(allocator);
        },
        .profile => {
            const b = block orelse return error.NoBlockGiven;
            if (!try profileStart(args, env, allocator)) return raiseNamed(env, allocator, "RuntimeError", "a profile is already running", null);
            defer _ = profiler.stop();
            return try invokeClosureValues(b, &.{}, allocator, writer);
        },
    }
}

fn profileReportText(options: profiler.ReportOptions, allocator: std.mem.Allocator) EvalError![]const u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    errdefer text.deinit();
    profiler.writeReport(&text.writer, options) catch return error.OutOfMemory;
    return text.toOwnedSlice() catch return error.OutOfMemory;
}

/// The `key:` option of a trailing options Hash in `args[index..]`.
fn profileOption(args: []const Value, index: usize, key: []const u8, allocator: std.mem.Allocator) EvalError!?Value {
    if (args.len <= index) return null;
    const table = switch (args[index]) {
        .hash => |t| t,
        else => return error.TypeMismatch,
    };
    return hash.get(table, allocator, .{ .symbol = key }) catch |err| mapHashError(err);
}

/// `Profile.start(interval: seconds)`: whether a profile started (false if
/// one is already running).
fn profileStart(args: []const Value, env: *Environment, allocator: std.mem.Allocator) EvalError!bool {
    try expectArity(args, 0, 1);
    var options: profiler.Options = .{};
    if (try profileOption(args, 0, "interval", allocator)) |interval| {
        const seconds: f64 = switch (interval) {
            .integer => |i| @floatFromInt(i),
            .float => |x| x,
            else => return error.TypeMismatch,
        };
        if (!(seconds > 0) or seconds > 3600) return raiseNamed(env, allocator, "ArgumentError", "interval must be a positive number of seconds", null);
        options.interval_ns = @max(1, @as(u64, @intFromFloat(seconds * std.time.ns_per_s)));
    }
    profiler.start(options) catch |err| return switch (err) {
        error.AlreadyRunning => false,
        error.OutOfMemory => error.OutOfMemory,
    };
    return true;
}

fn profileLimit(args: []const Value, index: usize, env: *Environment, allocator: std.mem.Allocator) EvalError!?usize {
    const limit = try profileOption(args, index, "limit", allocator) orelse return null;
    if (limit != .integer or limit.integer < 1) return raiseNamed(env, allocator, "ArgumentError", "limit must be a positive Integer", null);
    return @intCast(limit.integer);
}

/// `threshold:` (a fraction, 0..1), for hotspots.
fn profileThreshold(args: []const Value, index: usize, env: *Environment, allocator: std.mem.Allocator) EvalError!?f64 {
    const threshold = try profileOption(args, index, "threshold", allocator) orelse return null;
    const x: f64 = switch (threshold) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return error.TypeMismatch,
    };
    if (!(x >= 0 and x <= 1)) return raiseNamed(env, allocator, "ArgumentError", "threshold must be between 0 and 1", null);
    return x;
}

/// The `format:`, `limit:` and `threshold:` options in `args[index..]`.
fn profileReportOptions(args: []const Value, index: usize, default_format: profiler.Format, env: *Environment, allocator: std.mem.Allocator) EvalError!profiler.ReportOptions {
    var options: profiler.ReportOptions = .{ .format = default_format };
    if (try profileLimit(args, index, env, allocator)) |limit| options.limit = limit;
    if (try profileThreshold(args, index, env, allocator)) |threshold| options.hotspot_threshold = threshold;
    if (try profileOption(args, index, "format", allocator)) |format| {
        const name = switch (format) {
            .symbol => |name| name,
            .string => |name| name,
            else => return error.TypeMismatch,
        };
        options.format = std.meta.stringToEnum(profiler.Format, name) orelse
            return raiseNamed(env, allocator, "ArgumentError", "format must be :text, :html or :collapsed", null);
    }
    return options;
}

/// `Profile.hotspots(limit: 10, threshold: 0.05)`: the hottest functions as
/// an Array of Hashes, or nil before the first `start`.
fn profileHotspots(args: []const Value, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    var options: profiler.HotspotOptions = .{};
    if (try profileLimit(args, 0, env, allocator)) |limit| options.limit = limit;
    if (try profileThreshold(args, 0, env, allocator)) |threshold| options.threshold = threshold;
    const s = profiler.results() orelse return .nil;
    const found = try profiler.hotspots(s, allocator, options);
    defer allocator.free(found);
    const list = array.create(allocator) catch return error.OutOfMemory;
    for (found) |h| {
        const row = hash.create(allocator) catch return error.OutOfMemory;
        try profileSet(row, allocator, "name", .{ .string = allocator.dupe(u8, h.label) catch return error.OutOfMemory });
        try profileSet(row, allocator, "self_percent", .{ .float = 100 * h.self_share });
        try profileSet(row, allocator, "self_ms", profileMs(h.self_ns));
        try profileSet(row, allocator, "total_ms", profileMs(h.total_ns));
        try profileSet(row, allocator, "calls", profileInt(h.calls));
        try profileSet(row, allocator, "self_samples", profileInt(h.self_samples));
        try profileSet(row, allocator, "total_samples", profileInt(h.total_samples));
        list.append(allocator, .{ .hash = row }) catch return error.OutOfMemory;
    }
    return .{ .array = list };
}

fn profileSet(table: *value.Hash, allocator: std.mem.Allocator, key: []const u8, val: Value) EvalError!void {
    _ = hash.set(table, allocator, .{ .symbol = key }, val) catch |err| return mapHashError(err);
}

fn profileMs(ns: u64) Value {
    return .{ .float = @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms };
}

fn profileInt(x: u64) Value {
    return .{ .integer = @intCast(@min(x, std.math.maxInt(i64))) };
}

/// `Profile.result`: the current (or last) profile as a Hash, or nil.
fn profileResult(allocator: std.mem.Allocator) EvalError!Value {
    const s = profiler.results() orelse return .nil;
    const out = hash.create(allocator) catch return error.OutOfMemory;
    try profileSet(out, allocator, "running", .{ .boolean = s.running });
    try profileSet(out, allocator, "elapsed_ms", profileMs(s.elapsedNs()));
    try profileSet(out, allocator, "interval_ms", profileMs(s.interval_ns));
    try profileSet(out, allocator, "samples", profileInt(s.samples));

    const functions = array.create(allocator) catch return error.OutOfMemory;
    for (s.functions.items) |f| {
        const row = hash.create(allocator) catch return error.OutOfMemory;
        try profileSet(row, allocator, "name", .{ .string = allocator.dupe(u8, f.label) catch return error.OutOfMemory });
        try profileSet(row, allocator, "calls", profileInt(f.calls));
        try profileSet(row, allocator, "self_ms", profileMs(f.self_ns));
        try profileSet(row, allocator, "total_ms", profileMs(f.total_ns));
        try profileSet(row, allocator, "self_samples", profileInt(f.self_samples));
        try profileSet(row, allocator, "total_samples", profileInt(f.total_samples));
        try profileSet(row, allocator, "allocations", profileInt(f.alloc_count));
        try profileSet(row, allocator, "allocated_bytes", profileInt(f.alloc_bytes));
        functions.append(allocator, .{ .hash = row }) catch return error.OutOfMemory;
    }
    try profileSet(out, allocator, "functions", .{ .array = functions });

    const allocations = hash.create(allocator) catch return error.OutOfMemory;
    try profileSet(allocations, allocator, "count", profileInt(s.alloc_count));
    try profileSet(allocations, allocator, "bytes", profileInt(s.alloc_bytes));
    try profileSet(out, allocator, "allocations", .{ .hash = allocations });

    const objects = hash.create(allocator) catch return error.OutOfMemory;
    const types = hash.create(allocator) catch return error.OutOfMemory;
    for (s.types.keys(), s.types.values()) |name, stats| {
        _ = hash.set(objects, allocator, .{ .string = allocator.dupe(u8, name) catch return error.OutOfMemory }, profileInt(stats.count)) catch |err| return mapHashError(err);
        const row = hash.create(allocator) catch return error.OutOfMemory;
        try profileSet(row, allocator, "count", profileInt(stats.count));
        try profileSet(row, allocator, "bytes", profileInt(stats.bytes));
        _ = hash.set(types, allocator, .{ .string = allocator.dupe(u8, name) catch return error.OutOfMemory }, .{ .hash = row }) catch |err| return mapHashError(err);
    }
    try profileSet(out, allocator, "objects", .{ .hash = objects });
    try profileSet(out, allocator, "types", .{ .hash = types });

    const stacks = hash.create(allocator) catch return error.OutOfMemory;
    for (s.stacks.keys(), s.stacks.values()) |key, count| {
        _ = hash.set(stacks, allocator, .{ .string = allocator.dupe(u8, key) catch return error.OutOfMemory }, profileInt(count)) catch |err| return mapHashError(err);
    }
    try profileSet(out, allocator, "stacks", .{ .hash = stacks });
    return .{ .hash = out };
}

//------------------------------------------------------------------------------
// Fola::Web (`require 'fola/web'`): requests, responses, and middleware
//------------------------------------------------------------------------------
//
// A Rack-like interface over `web.zig`'s HTTP/1.1 parser. An *app* is
// anything with `call(env)` (an object, a class with `self.call`, a
// method object, or a block given to `Builder#run`) returning
// `[status, headers, body]`. The env is a Hash with CGI-style keys:
//
//     REQUEST_METHOD  SCRIPT_NAME  PATH_INFO  QUERY_STRING
//     SERVER_NAME  SERVER_PORT  SERVER_PROTOCOL
//     HTTP_*  CONTENT_TYPE  CONTENT_LENGTH
//     fola.input  fola.url_scheme  fola.keep_alive  fola.request_length
//
// `Fola::Web.parse(raw)` turns request bytes into an env (`nil` when they
// don't hold a whole request yet), `Fola::Web::Request.new(env)` wraps one,
// `Fola::Web::Response` builds the triple, `Fola::Web::Builder` stacks
// middleware (`use Klass, args...`: `Klass.new(app, args...)`, whose
// `call(env)` calls `@app.call(env)`), and `Fola::Web.serialize` writes a
// triple out as an HTTP/1.1 response.

const web = @import("web.zig");

const web_constants = [_][]const u8{ "Fola::Web::Request", "Fola::Web::Response", "Fola::Web::Builder", "Fola::Web::Router", "Fola::Web::Context", "Fola::Web::Static", "Fola::Web::Template", "Fola::Web::WebSocket", "Fola::Web::Error", "Fola::Web::ParseError", "Fola::Web::TemplateError" };

/// The superclass of a `Fola::Web` builtin class that isn't `Object`'s
/// (see `getBuiltinClass`).
fn webSuperclassName(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "Fola::Web::Error")) return "StandardError";
    if (std.mem.eql(u8, name, "Fola::Web::ParseError")) return "Fola::Web::Error";
    if (std.mem.eql(u8, name, "Fola::Web::TemplateError")) return "Fola::Web::Error";
    return null;
}

fn webKey(s: []const u8) Value {
    return .{ .string = s };
}

fn webSet(table: *value.Hash, allocator: std.mem.Allocator, key: []const u8, val: Value) EvalError!void {
    _ = hash.set(table, allocator, webKey(key), val) catch |err| return mapHashError(err);
}

fn webGet(table: *value.Hash, allocator: std.mem.Allocator, key: []const u8) EvalError!?Value {
    return hash.get(table, allocator, webKey(key)) catch |err| mapHashError(err);
}

/// The env value at `key` as a String, or `null` when it's missing or nil.
fn webGetString(table: *value.Hash, allocator: std.mem.Allocator, key: []const u8) EvalError!?[]const u8 {
    const v = (try webGet(table, allocator, key)) orelse return null;
    return switch (v) {
        .nil => null,
        .string => |s| s,
        else => try valueToS(v, allocator),
    };
}

fn webError(env: *Environment, allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) EvalError {
    return raiseNamed(env, allocator, "Fola::Web::Error", std.fmt.allocPrint(allocator, fmt, args) catch return error.OutOfMemory, null);
}

/// Raise `Fola::Web::ParseError` for `err`, with `status` the code to
/// answer the request with.
fn webParseError(env: *Environment, allocator: std.mem.Allocator, err: web.ParseError) EvalError {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return webRaiseParse(env, allocator, web.errorMessage(err), web.errorStatus(err));
}

fn webRaiseParse(env: *Environment, allocator: std.mem.Allocator, message: []const u8, status: u16) EvalError {
    const failure = raiseNamed(env, allocator, "Fola::Web::ParseError", message, null);
    const exc = env.root().pending_exception;
    if (exc == .object) try specialIvar(exc.object, allocator, "status", .{ .integer = status });
    return failure;
}

/// A key or name argument: a String, or a Symbol's name.
fn webName(val: Value) EvalError![]const u8 {
    return switch (val) {
        .string, .symbol => |s| s,
        else => error.TypeMismatch,
    };
}

/// Option `name` (a Symbol or String key) of an options Hash.
fn webOption(options: ?*value.Hash, allocator: std.mem.Allocator, name: []const u8) EvalError!?Value {
    const table = options orelse return null;
    if (hash.get(table, allocator, .{ .symbol = name }) catch |err| return mapHashError(err)) |v| return v;
    return hash.get(table, allocator, .{ .string = name }) catch |err| mapHashError(err);
}

//------------------------------------------------------------------------------
// The env
//------------------------------------------------------------------------------

/// The env for a parsed `request`, over `defaults` (copied first, so the
/// request's own values win). Header fields with `_` in their names are
/// dropped, since `X_Forwarded_For` would otherwise pass for
/// `X-Forwarded-For`; repeated fields are joined.
fn webEnvFromRequest(allocator: std.mem.Allocator, request: web.Request, consumed: usize, defaults: ?*value.Hash) EvalError!*value.Hash {
    const table = if (defaults) |d| hash.copy(allocator, d) catch |err| return mapHashError(err) else hash.create(allocator) catch return error.OutOfMemory;
    try webSet(table, allocator, "REQUEST_METHOD", .{ .string = request.method });
    if ((try webGet(table, allocator, "SCRIPT_NAME")) == null) try webSet(table, allocator, "SCRIPT_NAME", .{ .string = "" });
    try webSet(table, allocator, "PATH_INFO", .{ .string = request.path });
    try webSet(table, allocator, "QUERY_STRING", .{ .string = request.query });
    try webSet(table, allocator, "SERVER_PROTOCOL", .{ .string = request.version.text() });

    var scheme: []const u8 = (try webGetString(table, allocator, "fola.url_scheme")) orelse "http";
    if (request.authority != null and std.mem.indexOf(u8, request.target, "://") != null) {
        scheme = std.ascii.allocLowerString(allocator, request.target[0..std.mem.indexOf(u8, request.target, "://").?]) catch return error.OutOfMemory;
    }
    try webSet(table, allocator, "fola.url_scheme", .{ .string = scheme });
    if (request.host()) |host| {
        const split = web.splitHost(host);
        try webSet(table, allocator, "SERVER_NAME", .{ .string = split.name });
        const port: u16 = split.port orelse if (std.mem.eql(u8, scheme, "https")) 443 else 80;
        try webSet(table, allocator, "SERVER_PORT", .{ .string = std.fmt.allocPrint(allocator, "{d}", .{port}) catch return error.OutOfMemory });
    } else {
        if ((try webGet(table, allocator, "SERVER_NAME")) == null) try webSet(table, allocator, "SERVER_NAME", .{ .string = "localhost" });
        if ((try webGet(table, allocator, "SERVER_PORT")) == null) try webSet(table, allocator, "SERVER_PORT", .{ .string = if (std.mem.eql(u8, scheme, "https")) "443" else "80" });
    }

    for (request.headers) |h| {
        if (std.mem.indexOfScalar(u8, h.name, '_') != null) continue;
        const key = web.envKey(allocator, h.name) catch return error.OutOfMemory;
        if (try webGetString(table, allocator, key)) |existing| {
            // Only repeats from this request are joined, not a default.
            if (defaults == null or (try webGet(defaults.?, allocator, key)) == null) {
                const joined = std.mem.concat(allocator, u8, &.{ existing, web.headerJoiner(h.name), h.value }) catch return error.OutOfMemory;
                try webSet(table, allocator, key, .{ .string = joined });
                continue;
            }
        }
        try webSet(table, allocator, key, .{ .string = h.value });
    }
    // A chunked body is decoded, so its length is now known.
    if (request.header("transfer-encoding") != null) {
        try webSet(table, allocator, "CONTENT_LENGTH", .{ .string = std.fmt.allocPrint(allocator, "{d}", .{request.body.len}) catch return error.OutOfMemory });
        _ = hash.delete(table, allocator, webKey("HTTP_TRANSFER_ENCODING")) catch |err| return mapHashError(err);
    }
    try webSet(table, allocator, "fola.input", .{ .string = request.body });
    try webSet(table, allocator, "fola.keep_alive", .{ .boolean = request.keep_alive });
    try webSet(table, allocator, "fola.request_length", .{ .integer = @intCast(consumed) });
    return table;
}

/// `Fola::Web.parse(raw, defaults = {})`: the env for the request at the
/// start of `raw`, or `nil` when `raw` doesn't hold all of it yet.
fn webParse(args: []const Value, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    try expectArity(args, 1, 2);
    const raw = try stringArg(args[0]);
    const defaults: ?*value.Hash = if (args.len == 2) switch (args[1]) {
        .hash => |h| h,
        .nil => null,
        else => return error.TypeMismatch,
    } else null;
    const parsed = web.parse(allocator, raw, .{}) catch |err| return webParseError(env, allocator, err);
    return switch (parsed) {
        .incomplete => .{ .nil = {} },
        .complete => |c| .{ .hash = try webEnvFromRequest(allocator, c.request, c.consumed, defaults) },
    };
}

/// `Fola::Web.env_for(uri = "/", method: "GET", input: nil, params: nil,
/// headers: nil, content_type: nil)`: an env for a request that never went
/// over the wire, for testing apps. `params` go in the query string of a
/// GET or HEAD, and otherwise in a form-encoded body. String keys among
/// the options are copied into the env as they are.
fn webEnvFor(args: []const Value, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    try expectArity(args, 0, 2);
    const uri: []const u8 = if (args.len >= 1) try stringArg(args[0]) else "/";
    const options: ?*value.Hash = if (args.len == 2) switch (args[1]) {
        .hash => |h| h,
        .nil => null,
        else => return error.TypeMismatch,
    } else null;

    const method_name: []const u8 = if (try webOption(options, allocator, "method")) |m| blk: {
        const upper = std.ascii.allocUpperString(allocator, try webName(m)) catch return error.OutOfMemory;
        if (!web.isToken(upper)) return raiseNamed(env, allocator, "ArgumentError", "invalid request method", null);
        break :blk upper;
    } else "GET";

    var scheme: []const u8 = "http";
    var host: []const u8 = "example.org";
    var rest = uri;
    if (std.mem.indexOf(u8, uri, "://")) |sep| {
        scheme = std.ascii.allocLowerString(allocator, uri[0..sep]) catch return error.OutOfMemory;
        const after = uri[sep + 3 ..];
        const end = std.mem.indexOfAny(u8, after, "/?#") orelse after.len;
        host = after[0..end];
        rest = after[end..];
    }
    if (std.mem.indexOfScalar(u8, rest, '#')) |i| rest = rest[0..i];
    var path = rest;
    var query: []const u8 = "";
    if (std.mem.indexOfScalar(u8, rest, '?')) |q| {
        path = rest[0..q];
        query = rest[q + 1 ..];
    }
    if (path.len == 0) path = "/";

    const table = hash.create(allocator) catch return error.OutOfMemory;
    var input: []const u8 = "";
    if (try webOption(options, allocator, "input")) |i| if (i != .nil) {
        input = try stringArg(i);
    };
    var content_type: ?[]const u8 = null;
    if (try webOption(options, allocator, "params")) |p| if (p != .nil) {
        const encoded = try webBuildQuery(env, allocator, p, null);
        if (std.mem.eql(u8, method_name, "GET") or std.mem.eql(u8, method_name, "HEAD")) {
            query = if (query.len == 0) encoded else std.mem.concat(allocator, u8, &.{ query, "&", encoded }) catch return error.OutOfMemory;
        } else {
            input = encoded;
            content_type = "application/x-www-form-urlencoded";
        }
    };
    if (try webOption(options, allocator, "content_type")) |ct| if (ct != .nil) {
        content_type = try stringArg(ct);
    };

    const split = web.splitHost(host);
    const port: u16 = split.port orelse if (std.mem.eql(u8, scheme, "https")) 443 else 80;
    try webSet(table, allocator, "REQUEST_METHOD", .{ .string = method_name });
    try webSet(table, allocator, "SCRIPT_NAME", .{ .string = "" });
    try webSet(table, allocator, "PATH_INFO", .{ .string = path });
    try webSet(table, allocator, "QUERY_STRING", .{ .string = query });
    try webSet(table, allocator, "SERVER_NAME", .{ .string = split.name });
    try webSet(table, allocator, "SERVER_PORT", .{ .string = std.fmt.allocPrint(allocator, "{d}", .{port}) catch return error.OutOfMemory });
    try webSet(table, allocator, "SERVER_PROTOCOL", .{ .string = "HTTP/1.1" });
    try webSet(table, allocator, "HTTP_HOST", .{ .string = host });
    if (content_type) |ct| try webSet(table, allocator, "CONTENT_TYPE", .{ .string = ct });
    if (input.len > 0) try webSet(table, allocator, "CONTENT_LENGTH", .{ .string = std.fmt.allocPrint(allocator, "{d}", .{input.len}) catch return error.OutOfMemory });
    try webSet(table, allocator, "fola.input", .{ .string = input });
    try webSet(table, allocator, "fola.url_scheme", .{ .string = scheme });
    try webSet(table, allocator, "fola.keep_alive", .{ .boolean = true });

    if (try webOption(options, allocator, "headers")) |h| if (h != .nil) {
        if (h != .hash) return error.TypeMismatch;
        var it = h.hash.entries.iterator();
        while (it.next()) |entry| {
            const name = try webName(hash.decodeKey(entry.key_ptr.*));
            const val = try valueToS(entry.value_ptr.*, allocator);
            if (!web.validHeader(.{ .name = name, .value = val })) return raiseNamed(env, allocator, "ArgumentError", "invalid header field", null);
            try webSet(table, allocator, web.envKey(allocator, name) catch return error.OutOfMemory, .{ .string = val });
        }
    };
    if (options) |o| {
        var it = o.entries.iterator();
        while (it.next()) |entry| {
            const key = hash.decodeKey(entry.key_ptr.*);
            if (key == .string) try webSet(table, allocator, key.string, entry.value_ptr.*);
        }
    }
    return .{ .hash = table };
}

//------------------------------------------------------------------------------
// Query strings and params
//------------------------------------------------------------------------------

/// Store `val` at the nested parameter `name` (`user[name]`, `tags[]`) in
/// `params`, as Rack does.
fn webSetParam(env: *Environment, allocator: std.mem.Allocator, params: *value.Hash, name: []const u8, val: Value) EvalError!void {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    var it = web.ParamKeyIterator.init(name);
    while (it.next()) |part| parts.append(allocator, part) catch return error.OutOfMemory;
    if (parts.items.len == 0 or parts.items[0].len == 0) return;

    var container: Value = .{ .hash = params };
    for (parts.items, 0..) |part, i| {
        const last = i + 1 == parts.items.len;
        // What the next part needs this one to hold.
        const wants_array = !last and parts.items[i + 1].len == 0;
        switch (container) {
            .hash => |table| {
                if (part.len == 0) return webTypeError(env, allocator, name, "Hash", "Array");
                const key: Value = .{ .string = part };
                if (last) {
                    _ = hash.set(table, allocator, key, val) catch |err| return mapHashError(err);
                    return;
                }
                const existing = hash.get(table, allocator, key) catch |err| return mapHashError(err);
                container = if (existing) |e| blk: {
                    if (wants_array and e != .array) return webTypeError(env, allocator, name, "Array", e.typeName());
                    if (!wants_array and e != .hash) return webTypeError(env, allocator, name, "Hash", e.typeName());
                    break :blk e;
                } else blk: {
                    const child: Value = if (wants_array) .{ .array = array.create(allocator) catch return error.OutOfMemory } else .{ .hash = hash.create(allocator) catch return error.OutOfMemory };
                    _ = hash.set(table, allocator, key, child) catch |err| return mapHashError(err);
                    break :blk child;
                };
            },
            .array => |list| {
                if (part.len != 0) return webTypeError(env, allocator, name, "Array", "Hash");
                if (last) {
                    list.append(allocator, val) catch return error.OutOfMemory;
                    return;
                }
                if (wants_array) {
                    const child: Value = .{ .array = array.create(allocator) catch return error.OutOfMemory };
                    list.append(allocator, child) catch return error.OutOfMemory;
                    container = child;
                } else {
                    // `items[][name]=a&items[][price]=1` builds one Hash per
                    // item: a key the newest Hash already has starts the next.
                    const next_key: Value = .{ .string = parts.items[i + 1] };
                    const reuse = if (list.items.len > 0 and list.items[list.items.len - 1] == .hash)
                        !(hash.hasKey(list.items[list.items.len - 1].hash, allocator, next_key) catch |err| return mapHashError(err))
                    else
                        false;
                    if (reuse) {
                        container = list.items[list.items.len - 1];
                    } else {
                        const child: Value = .{ .hash = hash.create(allocator) catch return error.OutOfMemory };
                        list.append(allocator, child) catch return error.OutOfMemory;
                        container = child;
                    }
                }
            },
            else => unreachable,
        }
    }
}

fn webTypeError(env: *Environment, allocator: std.mem.Allocator, name: []const u8, expected: []const u8, got: []const u8) EvalError {
    return webRaiseParse(env, allocator, std.fmt.allocPrint(allocator, "expected {s} (got {s}) for param `{s}'", .{ expected, got, name }) catch return error.OutOfMemory, 400);
}

/// The params in a query string or form body.
fn webParseQuery(env: *Environment, allocator: std.mem.Allocator, query: []const u8) EvalError!*value.Hash {
    const params = hash.create(allocator) catch return error.OutOfMemory;
    var it = web.QueryIterator.init(query);
    while (it.next()) |pair| {
        const name = web.unescape(allocator, pair.key, true) catch return error.OutOfMemory;
        const val: Value = if (pair.value) |v| .{ .string = web.unescape(allocator, v, true) catch return error.OutOfMemory } else .{ .nil = {} };
        try webSetParam(env, allocator, params, name, val);
    }
    return params;
}

/// `params` (a Hash, nesting Hashes and Arrays) as a query string.
fn webBuildQuery(env: *Environment, allocator: std.mem.Allocator, params: Value, prefix: ?[]const u8) EvalError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try webAppendQuery(env, allocator, &out, params, prefix);
    return out.toOwnedSlice(allocator) catch error.OutOfMemory;
}

fn webAppendQuery(env: *Environment, allocator: std.mem.Allocator, out: *std.ArrayList(u8), val: Value, prefix: ?[]const u8) EvalError!void {
    switch (val) {
        .hash => |table| {
            var it = table.entries.iterator();
            while (it.next()) |entry| {
                const key = try valueToS(hash.decodeKey(entry.key_ptr.*), allocator);
                const escaped = web.escape(allocator, key) catch return error.OutOfMemory;
                const name = if (prefix) |p| std.fmt.allocPrint(allocator, "{s}[{s}]", .{ p, escaped }) catch return error.OutOfMemory else escaped;
                try webAppendQuery(env, allocator, out, entry.value_ptr.*, name);
            }
        },
        .array => |list| {
            const p = prefix orelse return raiseNamed(env, allocator, "ArgumentError", "value must be a Hash", null);
            const name = std.fmt.allocPrint(allocator, "{s}[]", .{p}) catch return error.OutOfMemory;
            for (list.items) |item| try webAppendQuery(env, allocator, out, item, name);
        },
        else => {
            const p = prefix orelse return raiseNamed(env, allocator, "ArgumentError", "value must be a Hash", null);
            if (out.items.len > 0) out.append(allocator, '&') catch return error.OutOfMemory;
            out.appendSlice(allocator, p) catch return error.OutOfMemory;
            if (val != .nil) {
                out.append(allocator, '=') catch return error.OutOfMemory;
                out.appendSlice(allocator, web.escape(allocator, try valueToS(val, allocator)) catch return error.OutOfMemory) catch return error.OutOfMemory;
            }
        },
    }
}

//------------------------------------------------------------------------------
// Calling apps, and checking what they return
//------------------------------------------------------------------------------

/// Call `app` with `rack_env`: a block, a method object, an object or
/// class with `call`, a `Builder`, a `Router`, or a `Static`.
fn webCallApp(app: Value, rack_env: Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const args = [_]Value{rack_env};
    switch (app) {
        .closure => |c| return invokeClosureValues(c, &args, allocator, writer),
        .method => |m| return invokeFunctionValues(m.func, &args, null, m.receiver, env, allocator, writer),
        .object => |o| {
            if (isBuiltinClass(env, o.class, "Fola::Web::Builder")) return webCallApp(try webBuilderApp(o, env, allocator, writer), rack_env, env, allocator, writer);
            if (isBuiltinClass(env, o.class, "Fola::Web::Router")) return webRouterCall(o, rack_env, env, allocator, writer);
            if (isBuiltinClass(env, o.class, "Fola::Web::Static")) return webStaticCall(o, rack_env, env, allocator, writer);
            if (isBuiltinClass(env, o.class, "Fola::Web::Endpoint")) return webRouterDispatch((try specialGet(o, "router")).object, rack_env, env, allocator, writer);
            if (findMethod(o.class, "call")) |func| return invokeFunctionValues(func, &args, null, app, env, allocator, writer);
        },
        .class => |c| if (findSingletonMethod(c, "call")) |func| return invokeFunctionValues(func, &args, null, app, env, allocator, writer),
        else => {},
    }
    return raiseNamed(env, allocator, "TypeError", std.fmt.allocPrint(allocator, "app must respond to call (got {s})", .{app.typeName()}) catch return error.OutOfMemory, null);
}

/// A response an app returned, checked: `[status, headers, body]` with an
/// Integer status of 100 to 999, a Hash of headers, and a String or Array
/// of Strings for the body (a `Response` is finished first). The body
/// comes back as an Array.
const WebTriple = struct { status: u16, headers: *value.Hash, body: *value.Array };

fn webTriple(result: Value, env: *Environment, allocator: std.mem.Allocator) EvalError!WebTriple {
    if (result == .object and isBuiltinClass(env, result.object.class, "Fola::Web::Response")) {
        return webTriple(try webResponseFinish(result.object, env, allocator), env, allocator);
    }
    if (result != .array or result.array.items.len != 3) return webError(env, allocator, "app must return [status, headers, body] (got {s})", .{result.typeName()});
    const items = result.array.items;
    const status: u16 = switch (items[0]) {
        .integer => |i| if (i >= 100 and i <= 999) @intCast(i) else return webError(env, allocator, "invalid response status {d}", .{i}),
        else => return webError(env, allocator, "response status must be an Integer (got {s})", .{items[0].typeName()}),
    };
    if (items[1] != .hash) return webError(env, allocator, "response headers must be a Hash (got {s})", .{items[1].typeName()});
    const body = switch (items[2]) {
        .string => blk: {
            const list = array.create(allocator) catch return error.OutOfMemory;
            list.append(allocator, items[2]) catch return error.OutOfMemory;
            break :blk list;
        },
        .array => |list| blk: {
            for (list.items) |chunk| if (chunk != .string) return webError(env, allocator, "response body chunks must be Strings (got {s})", .{chunk.typeName()});
            break :blk list;
        },
        else => return webError(env, allocator, "response body must be a String or an Array of Strings (got {s})", .{items[2].typeName()}),
    };
    return .{ .status = status, .headers = items[1].hash, .body = body };
}

fn webTripleValue(t: WebTriple, allocator: std.mem.Allocator) EvalError!Value {
    const list = array.create(allocator) catch return error.OutOfMemory;
    list.append(allocator, .{ .integer = t.status }) catch return error.OutOfMemory;
    list.append(allocator, .{ .hash = t.headers }) catch return error.OutOfMemory;
    list.append(allocator, .{ .array = t.body }) catch return error.OutOfMemory;
    return .{ .array = list };
}

/// `Fola::Web.serialize(response, head = false)`: `response` (a triple or
/// a `Response`) as HTTP/1.1 bytes. Array header values (and String ones
/// with newlines) become one field each.
fn webSerialize(response: Value, head: bool, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    const t = try webTriple(response, env, allocator);
    var fields: std.ArrayList(web.Header) = .empty;
    var it = t.headers.entries.iterator();
    while (it.next()) |entry| {
        const name = try valueToS(hash.decodeKey(entry.key_ptr.*), allocator);
        const values: []const Value = switch (entry.value_ptr.*) {
            .array => |list| list.items,
            else => entry.value_ptr[0..1],
        };
        for (values) |v| {
            var lines = std.mem.splitScalar(u8, try valueToS(v, allocator), '\n');
            while (lines.next()) |line| fields.append(allocator, .{ .name = name, .value = line }) catch return error.OutOfMemory;
        }
    }
    var body: std.ArrayList(u8) = .empty;
    for (t.body.items) |chunk| body.appendSlice(allocator, chunk.string) catch return error.OutOfMemory;
    var out: std.Io.Writer.Allocating = .init(allocator);
    web.writeResponse(&out.writer, t.status, fields.items, body.items, .{ .head = head }) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.InvalidStatus => return webError(env, allocator, "invalid response status {d}", .{t.status}),
        error.InvalidHeader => return webError(env, allocator, "invalid response header field", .{}),
    };
    return .{ .string = out.toOwnedSlice() catch return error.OutOfMemory };
}

//------------------------------------------------------------------------------
// Fola, Fola::Web, and the classes in it
//------------------------------------------------------------------------------

const WebModuleMethod = enum { parse, env_for, call, serialize, escape, unescape, parse_query, build_query, status_message, app, escape_html, h, handle };

fn evalWebClassCall(class_obj: *value.Class, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const root = env.root();
    if (isBuiltinClass(env, class_obj, "Fola")) {
        if (n.args.len == 0 and std.mem.eql(u8, n.method, "Web")) return .{ .class = try getBuiltinClass(root, allocator, "Fola::Web") };
        return null;
    }
    if (isBuiltinClass(env, class_obj, "Fola::Web")) {
        if (n.args.len == 0) for (web_constants) |name| {
            if (std.mem.eql(u8, n.method, name["Fola::Web::".len..])) return .{ .class = try getBuiltinClass(root, allocator, name) };
        };
        const method = std.meta.stringToEnum(WebModuleMethod, n.method) orelse return null;
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        switch (method) {
            .parse => return try webParse(args, env, allocator),
            .env_for => return try webEnvFor(args, env, allocator),
            .call => {
                // `Fola::Web.call(app, env)`: the app's checked response.
                try expectArity(args, 2, 2);
                if (args[1] != .hash) return error.TypeMismatch;
                return try webTripleValue(try webTriple(try webCallApp(args[0], args[1], env, allocator, writer), env, allocator), allocator);
            },
            .serialize => {
                try expectArity(args, 1, 2);
                return try webSerialize(args[0], args.len == 2 and args[1].isTruthy(), env, allocator);
            },
            .escape => {
                try expectArity(args, 1, 1);
                return .{ .string = web.escape(allocator, try valueToS(args[0], allocator)) catch return error.OutOfMemory };
            },
            .unescape => {
                try expectArity(args, 1, 1);
                return .{ .string = web.unescape(allocator, try stringArg(args[0]), true) catch return error.OutOfMemory };
            },
            .parse_query => {
                try expectArity(args, 1, 1);
                return .{ .hash = try webParseQuery(env, allocator, try stringArg(args[0])) };
            },
            .build_query => {
                try expectArity(args, 1, 1);
                if (args[0] != .hash) return error.TypeMismatch;
                return .{ .string = try webBuildQuery(env, allocator, args[0], null) };
            },
            .status_message => {
                try expectArity(args, 1, 1);
                const code = try expectInteger(args[0]);
                if (code < 0 or code > 999) return .{ .nil = {} };
                return optionalString(web.reasonPhrase(@intCast(code)));
            },
            .app => {
                // `Fola::Web.app`: the router top-level `get`/`post`/...
                // define routes on.
                try expectArity(args, 0, 0);
                return .{ .object = try webClassicRouter(env, allocator) };
            },
            .escape_html, .h => {
                try expectArity(args, 1, 1);
                return .{ .string = web.escapeHtml(allocator, try valueToS(args[0], allocator)) catch return error.OutOfMemory };
            },
            .handle => return try webHandle(args, env, allocator, writer),
        }
    }
    if (isBuiltinClass(env, class_obj, "Fola::Web::Template")) return try evalWebTemplateClassCall(n, env, allocator, writer);
    if (isBuiltinClass(env, class_obj, "Fola::Web::WebSocket")) return try evalWebSocketClassCall(n, env, allocator, writer);
    if (isBuiltinClass(env, class_obj, "Fola::Web::Request")) {
        if (std.mem.eql(u8, n.method, "new")) {
            // `Request.new(env)`
            const args = try evalArguments(n.args, env, allocator, writer);
            defer allocator.free(args);
            try expectArity(args, 1, 1);
            if (args[0] != .hash) return error.TypeMismatch;
            return try webRequestObject(env, allocator, args[0].hash);
        }
        if (std.mem.eql(u8, n.method, "parse")) {
            // `Request.parse(raw, defaults = {})`: a whole request.
            const args = try evalArguments(n.args, env, allocator, writer);
            defer allocator.free(args);
            const parsed = try webParse(args, env, allocator);
            if (parsed == .nil) return webRaiseParse(env, allocator, "incomplete request", 400);
            return try webRequestObject(env, allocator, parsed.hash);
        }
        return null;
    }
    if (isBuiltinClass(env, class_obj, "Fola::Web::Response")) {
        if (!std.mem.eql(u8, n.method, "new")) return null;
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        try expectArity(args, 0, 3);
        const object = try webResponseObject(env, allocator, if (args.len >= 1) args[0] else .{ .nil = {} }, if (args.len >= 2) args[1] else .{ .integer = 200 }, if (args.len >= 3) args[2] else .{ .nil = {} });
        if (block) |b| _ = try invokeClosureValues(b, &.{.{ .object = object }}, allocator, writer);
        return .{ .object = object };
    }
    if (isBuiltinClass(env, class_obj, "Fola::Web::Builder")) {
        if (!std.mem.eql(u8, n.method, "new")) return null;
        // `Builder.new(app = nil) { |builder| ... }`
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        try expectArity(args, 0, 1);
        const object = try specialObject(root, allocator, "Fola::Web::Builder");
        try specialIvar(object, allocator, "uses", .{ .array = array.create(allocator) catch return error.OutOfMemory });
        try specialIvar(object, allocator, "endpoint", if (args.len == 1) args[0] else .{ .nil = {} });
        try specialIvar(object, allocator, "app", .{ .nil = {} });
        if (block) |b| _ = try invokeClosureValues(b, &.{.{ .object = object }}, allocator, writer);
        return .{ .object = object };
    }
    if (isBuiltinClass(env, class_obj, "Fola::Web::Router")) {
        if (!std.mem.eql(u8, n.method, "new")) return null;
        // `Router.new { get "/" do ... end }`: the block runs with the
        // router as `self` (and as its argument).
        if (n.args.len != 0) return error.ArgumentError;
        const object = try webRouterObject(env, allocator);
        if (block) |b| _ = try invokeClosureScoped(b, &.{.{ .object = object }}, .{ .object = object }, null, allocator, writer);
        return .{ .object = object };
    }
    if (isBuiltinClass(env, class_obj, "Fola::Web::Static")) {
        if (!std.mem.eql(u8, n.method, "new")) return null;
        // `Static.new(app, root: "public", urls: ["/"], index: "index.html")`
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        return try webStaticObject(args, env, allocator);
    }
    return null;
}

fn evalWebObjectCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (isBuiltinClass(env, object.class, "Fola::Web::Request")) return try evalWebRequestCall(object, n, env, allocator, writer);
    if (isBuiltinClass(env, object.class, "Fola::Web::Response")) return try evalWebResponseCall(object, n, block, env, allocator, writer);
    if (isBuiltinClass(env, object.class, "Fola::Web::Builder")) return try evalWebBuilderCall(object, n, block, env, allocator, writer);
    if (isBuiltinClass(env, object.class, "Fola::Web::Router")) return try evalWebRouterCall(object, n, block, env, allocator, writer);
    if (isBuiltinClass(env, object.class, "Fola::Web::Context")) return try evalWebContextCall(object, n, block, env, allocator, writer);
    if (isBuiltinClass(env, object.class, "Fola::Web::Static")) return try evalWebStaticCall(object, n, env, allocator, writer);
    if (isBuiltinClass(env, object.class, "Fola::Web::Template")) return try evalWebTemplateCall(object, n, block, env, allocator, writer);
    if (isBuiltinClass(env, object.class, "Fola::Web::WebSocket")) return try evalWebSocketCall(object, n, block, env, allocator, writer);
    if (isBuiltinClass(env, object.class, "Fola::Web::Endpoint") and std.mem.eql(u8, n.method, "call")) {
        // The innermost app of a router with middleware: its routes.
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        try expectArity(args, 1, 1);
        return try webRouterDispatch((try specialGet(object, "router")).object, args[0], env, allocator, writer);
    }
    if (isBuiltinClass(env, object.class, "Fola::Web::ParseError") and std.mem.eql(u8, n.method, "status") and n.args.len == 0) {
        return object.ivars.get("status") orelse .{ .integer = 400 };
    }
    return null;
}

//------------------------------------------------------------------------------
// Fola::Web::Request
//------------------------------------------------------------------------------

/// `inspect` for a `Fola::Web` request, response, builder, router, route
/// context, or static file server (by class name, like
/// `httpMessageInspect`); `null` for any other object.
fn webInspect(object: *value.Object, allocator: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    const name = object.class.name;
    if (std.mem.eql(u8, name, "Fola::Web::Request")) {
        const table = (object.ivars.get("env") orelse return null).hash;
        const verb = (webGetString(table, allocator, "REQUEST_METHOD") catch null) orelse "GET";
        const fullpath = webRequestFullpath(table, allocator) catch return error.OutOfMemory;
        return try std.fmt.allocPrint(allocator, "#<Fola::Web::Request {s} {s}>", .{ verb, fullpath });
    }
    if (std.mem.eql(u8, name, "Fola::Web::Response")) {
        const status = (object.ivars.get("status") orelse return null).integer;
        return try std.fmt.allocPrint(allocator, "#<Fola::Web::Response {d} {s}>", .{ status, web.reasonPhrase(@intCast(status)) orelse "" });
    }
    if (std.mem.eql(u8, name, "Fola::Web::Builder")) {
        const uses = (object.ivars.get("uses") orelse return null).array;
        return try std.fmt.allocPrint(allocator, "#<Fola::Web::Builder middleware={d}>", .{uses.items.len});
    }
    if (std.mem.eql(u8, name, "Fola::Web::Router")) {
        const routes = (object.ivars.get("routes") orelse return null).array;
        const uses = (object.ivars.get("uses") orelse return null).array;
        return try std.fmt.allocPrint(allocator, "#<Fola::Web::Router routes={d} middleware={d}>", .{ routes.items.len, uses.items.len });
    }
    if (std.mem.eql(u8, name, "Fola::Web::Static")) {
        const root = (object.ivars.get("root") orelse return null).string;
        return try std.fmt.allocPrint(allocator, "#<Fola::Web::Static root={s}>", .{root});
    }
    if (std.mem.eql(u8, name, "Fola::Web::Template")) {
        const path = (object.ivars.get("path") orelse return null).string;
        return try std.fmt.allocPrint(allocator, "#<Fola::Web::Template {s}>", .{path});
    }
    if (std.mem.eql(u8, name, "Fola::Web::WebSocket")) {
        const closed = (object.ivars.get("closed") orelse return null).boolean;
        const client = (object.ivars.get("client") orelse return null).boolean;
        return try std.fmt.allocPrint(allocator, "#<Fola::Web::WebSocket {s}{s}>", .{ if (client) "client" else "server", if (closed) " closed" else "" });
    }
    if (std.mem.eql(u8, name, "Fola::Web::Context")) {
        const request = (object.ivars.get("request") orelse return null).object;
        const text = (try webInspect(request, allocator)) orelse return null;
        return try std.fmt.allocPrint(allocator, "#<Fola::Web::Context {s}>", .{text["#<Fola::Web::Request ".len .. text.len - 1]});
    }
    return null;
}

fn webRequestObject(env: *Environment, allocator: std.mem.Allocator, table: *value.Hash) EvalError!Value {
    const object = try specialObject(env.root(), allocator, "Fola::Web::Request");
    try specialIvar(object, allocator, "env", .{ .hash = table });
    return .{ .object = object };
}

const WebRequestMethod = enum {
    env,
    request_method,
    @"get?",
    @"post?",
    @"put?",
    @"patch?",
    @"delete?",
    @"head?",
    @"options?",
    path_info,
    @"path_info=",
    script_name,
    @"script_name=",
    path,
    fullpath,
    query_string,
    url,
    base_url,
    scheme,
    @"ssl?",
    host,
    port,
    host_with_port,
    content_type,
    media_type,
    content_length,
    body,
    @"form_data?",
    GET,
    query_params,
    POST,
    form_params,
    params,
    @"[]",
    cookies,
    user_agent,
    referer,
    referrer,
    @"xhr?",
    ip,
    @"keep_alive?",
    @"websocket?",
    get_header,
    @"has_header?",
    set_header,
    delete_header,
    header,
    headers,
    to_s,
    inspect,
};

fn evalWebRequestCall(object: *value.Object, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(WebRequestMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const table = (try specialGet(object, "env")).hash;
    const max_args: usize = switch (method) {
        .@"path_info=", .@"script_name=", .@"[]", .get_header, .@"has_header?", .delete_header, .header => 1,
        .set_header => 2,
        else => 0,
    };
    try expectArity(args, max_args, max_args);
    const str = struct {
        fn of(t: *value.Hash, a: std.mem.Allocator, key: []const u8) EvalError!?Value {
            return optionalString(try webGetString(t, a, key));
        }
    }.of;
    switch (method) {
        .env => return .{ .hash = table },
        .request_method => return str(table, allocator, "REQUEST_METHOD"),
        .@"get?", .@"post?", .@"put?", .@"patch?", .@"delete?", .@"head?", .@"options?" => {
            const name = @tagName(method);
            const verb = std.ascii.allocUpperString(allocator, name[0 .. name.len - 1]) catch return error.OutOfMemory;
            const actual = (try webGetString(table, allocator, "REQUEST_METHOD")) orelse "";
            return .{ .boolean = std.mem.eql(u8, actual, verb) };
        },
        .path_info => return .{ .string = (try webGetString(table, allocator, "PATH_INFO")) orelse "" },
        .script_name => return .{ .string = (try webGetString(table, allocator, "SCRIPT_NAME")) orelse "" },
        .@"path_info=", .@"script_name=" => {
            try webSet(table, allocator, if (method == .@"path_info=") "PATH_INFO" else "SCRIPT_NAME", .{ .string = try stringArg(args[0]) });
            return args[0];
        },
        .path => return .{ .string = try webRequestPath(table, allocator) },
        .fullpath => return .{ .string = try webRequestFullpath(table, allocator) },
        .query_string => return .{ .string = (try webGetString(table, allocator, "QUERY_STRING")) orelse "" },
        .scheme => return .{ .string = try webRequestScheme(table, allocator) },
        .@"ssl?" => return .{ .boolean = std.mem.eql(u8, try webRequestScheme(table, allocator), "https") },
        .host => return .{ .string = (try webRequestHost(table, allocator)).name },
        .port => return .{ .integer = (try webRequestHost(table, allocator)).port },
        .host_with_port => return .{ .string = try webRequestHostWithPort(table, allocator) },
        .base_url => return .{ .string = try webRequestBaseUrl(table, allocator) },
        .url => return .{ .string = std.mem.concat(allocator, u8, &.{ try webRequestBaseUrl(table, allocator), try webRequestFullpath(table, allocator) }) catch return error.OutOfMemory },
        .content_type => return str(table, allocator, "CONTENT_TYPE"),
        .media_type => {
            const full = (try webGetString(table, allocator, "CONTENT_TYPE")) orelse return .{ .nil = {} };
            const media = std.mem.trim(u8, full[0 .. std.mem.indexOfScalar(u8, full, ';') orelse full.len], " \t");
            if (media.len == 0) return .{ .nil = {} };
            return .{ .string = std.ascii.allocLowerString(allocator, media) catch return error.OutOfMemory };
        },
        .content_length => {
            const text = (try webGetString(table, allocator, "CONTENT_LENGTH")) orelse return .{ .nil = {} };
            return .{ .integer = std.fmt.parseInt(i64, text, 10) catch return .{ .nil = {} } };
        },
        .body => return .{ .string = (try webGetString(table, allocator, "fola.input")) orelse "" },
        .@"form_data?" => return .{ .boolean = try webRequestFormData(table, allocator) },
        .GET, .query_params => return .{ .hash = try webParseQuery(env, allocator, (try webGetString(table, allocator, "QUERY_STRING")) orelse "") },
        .POST, .form_params => return .{ .hash = try webRequestPost(table, env, allocator) },
        .params => return .{ .hash = try webRequestParams(table, env, allocator) },
        .@"[]" => {
            // `request[:id]`: a param by Symbol or String name.
            const params = try webRequestParams(table, env, allocator);
            return (try webGet(params, allocator, try webName(args[0]))) orelse .{ .nil = {} };
        },
        .cookies => {
            // The first value of each cookie wins, as browsers send the
            // most specific first.
            const cookies = hash.create(allocator) catch return error.OutOfMemory;
            const header_value = (try webGetString(table, allocator, "HTTP_COOKIE")) orelse return .{ .hash = cookies };
            var it = web.CookieIterator.init(header_value);
            while (it.next()) |cookie| {
                const name = web.unescape(allocator, cookie.name, false) catch return error.OutOfMemory;
                if (try webGet(cookies, allocator, name) != null) continue;
                try webSet(cookies, allocator, name, .{ .string = web.unescape(allocator, cookie.value, true) catch return error.OutOfMemory });
            }
            return .{ .hash = cookies };
        },
        .user_agent => return str(table, allocator, "HTTP_USER_AGENT"),
        .referer, .referrer => return str(table, allocator, "HTTP_REFERER"),
        .@"xhr?" => {
            const requested = (try webGetString(table, allocator, "HTTP_X_REQUESTED_WITH")) orelse return .{ .boolean = false };
            return .{ .boolean = std.mem.eql(u8, requested, "XMLHttpRequest") };
        },
        .ip => return str(table, allocator, "REMOTE_ADDR"),
        .@"keep_alive?" => return .{ .boolean = ((try webGet(table, allocator, "fola.keep_alive")) orelse Value{ .boolean = false }).isTruthy() },
        .@"websocket?" => return .{ .boolean = try webIsWebSocket(table, allocator) },
        .get_header => return (try webGet(table, allocator, try webName(args[0]))) orelse .{ .nil = {} },
        .@"has_header?" => return .{ .boolean = (try webGet(table, allocator, try webName(args[0]))) != null },
        .set_header => {
            try webSet(table, allocator, try webName(args[0]), args[1]);
            return args[1];
        },
        .delete_header => return (hash.delete(table, allocator, webKey(try webName(args[0]))) catch |err| return mapHashError(err)) orelse .{ .nil = {} },
        .header => {
            // `request.header("X-Request-Id")`: an HTTP header by its name.
            const key = web.envKey(allocator, try webName(args[0])) catch return error.OutOfMemory;
            return str(table, allocator, key);
        },
        .headers => {
            // The request's HTTP headers, by name (`Content-Type`).
            const out = hash.create(allocator) catch return error.OutOfMemory;
            var it = table.entries.iterator();
            while (it.next()) |entry| {
                const key = hash.decodeKey(entry.key_ptr.*);
                if (key != .string) continue;
                const name = (web.headerName(allocator, key.string) catch return error.OutOfMemory) orelse continue;
                try webSet(out, allocator, name, entry.value_ptr.*);
            }
            return .{ .hash = out };
        },
        .to_s, .inspect => return .{ .string = (try webInspect(object, allocator)).? },
    }
}

fn webRequestPath(table: *value.Hash, allocator: std.mem.Allocator) EvalError![]const u8 {
    const script = (try webGetString(table, allocator, "SCRIPT_NAME")) orelse "";
    const info = (try webGetString(table, allocator, "PATH_INFO")) orelse "";
    return std.mem.concat(allocator, u8, &.{ script, info }) catch error.OutOfMemory;
}

fn webRequestFullpath(table: *value.Hash, allocator: std.mem.Allocator) EvalError![]const u8 {
    const path = try webRequestPath(table, allocator);
    const query = (try webGetString(table, allocator, "QUERY_STRING")) orelse "";
    if (query.len == 0) return path;
    return std.mem.concat(allocator, u8, &.{ path, "?", query }) catch error.OutOfMemory;
}

fn webRequestScheme(table: *value.Hash, allocator: std.mem.Allocator) EvalError![]const u8 {
    if (try webGetString(table, allocator, "HTTP_X_FORWARDED_PROTO")) |proto| {
        const first = std.mem.trim(u8, proto[0 .. std.mem.indexOfScalar(u8, proto, ',') orelse proto.len], " \t");
        if (std.ascii.eqlIgnoreCase(first, "https")) return "https";
        if (std.ascii.eqlIgnoreCase(first, "http")) return "http";
    }
    return (try webGetString(table, allocator, "fola.url_scheme")) orelse "http";
}

const WebHost = struct { name: []const u8, port: i64 };

/// The host and port the request was for: from `Host`, else
/// `SERVER_NAME` and `SERVER_PORT`.
fn webRequestHost(table: *value.Hash, allocator: std.mem.Allocator) EvalError!WebHost {
    const default_port: i64 = if (std.mem.eql(u8, try webRequestScheme(table, allocator), "https")) 443 else 80;
    if (try webGetString(table, allocator, "HTTP_HOST")) |host| {
        const split = web.splitHost(host);
        return .{ .name = split.name, .port = if (split.port) |p| p else default_port };
    }
    const name = (try webGetString(table, allocator, "SERVER_NAME")) orelse "localhost";
    const port_text = (try webGetString(table, allocator, "SERVER_PORT")) orelse "";
    return .{ .name = name, .port = std.fmt.parseInt(i64, port_text, 10) catch default_port };
}

fn webRequestHostWithPort(table: *value.Hash, allocator: std.mem.Allocator) EvalError![]const u8 {
    const host = try webRequestHost(table, allocator);
    const default_port: i64 = if (std.mem.eql(u8, try webRequestScheme(table, allocator), "https")) 443 else 80;
    if (host.port == default_port) return host.name;
    return std.fmt.allocPrint(allocator, "{s}:{d}", .{ host.name, host.port }) catch error.OutOfMemory;
}

fn webRequestBaseUrl(table: *value.Hash, allocator: std.mem.Allocator) EvalError![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}://{s}", .{ try webRequestScheme(table, allocator), try webRequestHostWithPort(table, allocator) }) catch error.OutOfMemory;
}

/// Whether the body is a form: `application/x-www-form-urlencoded`, or a
/// POST without a `Content-Type`.
fn webRequestFormData(table: *value.Hash, allocator: std.mem.Allocator) EvalError!bool {
    const full = (try webGetString(table, allocator, "CONTENT_TYPE")) orelse "";
    const media = std.mem.trim(u8, full[0 .. std.mem.indexOfScalar(u8, full, ';') orelse full.len], " \t");
    if (media.len == 0) return std.mem.eql(u8, (try webGetString(table, allocator, "REQUEST_METHOD")) orelse "", "POST");
    return std.ascii.eqlIgnoreCase(media, "application/x-www-form-urlencoded");
}

fn webRequestPost(table: *value.Hash, env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Hash {
    if (!try webRequestFormData(table, allocator)) return hash.create(allocator) catch error.OutOfMemory;
    return webParseQuery(env, allocator, (try webGetString(table, allocator, "fola.input")) orelse "");
}

/// The query params merged with the form params (which win).
fn webRequestParams(table: *value.Hash, env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Hash {
    const query = try webParseQuery(env, allocator, (try webGetString(table, allocator, "QUERY_STRING")) orelse "");
    const form = try webRequestPost(table, env, allocator);
    if (hash.isEmpty(form)) return query;
    return hash.merge(allocator, query, form) catch |err| mapHashError(err);
}

//------------------------------------------------------------------------------
// Fola::Web::Response
//------------------------------------------------------------------------------

/// `Response.new(body = nil, status = 200, headers = {})`. Header names
/// are kept downcased, as Rack 3 expects.
fn webResponseObject(env: *Environment, allocator: std.mem.Allocator, body: Value, status: Value, headers: Value) EvalError!*value.Object {
    const object = try specialObject(env.root(), allocator, "Fola::Web::Response");
    try specialIvar(object, allocator, "status", .{ .integer = try webStatusArg(env, allocator, status) });
    const table = hash.create(allocator) catch return error.OutOfMemory;
    switch (headers) {
        .nil => {},
        .hash => |h| {
            var it = h.entries.iterator();
            while (it.next()) |entry| try webResponseSetHeader(env, allocator, table, try webName(hash.decodeKey(entry.key_ptr.*)), entry.value_ptr.*);
        },
        else => return error.TypeMismatch,
    }
    try specialIvar(object, allocator, "headers", .{ .hash = table });
    try specialIvar(object, allocator, "body", .{ .array = try webBodyArg(body, allocator) });
    return object;
}

fn webStatusArg(env: *Environment, allocator: std.mem.Allocator, status: Value) EvalError!i64 {
    const code = try expectInteger(status);
    if (code < 100 or code > 999) return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "invalid status {d}", .{code}) catch return error.OutOfMemory, null);
    return code;
}

fn webBodyArg(body: Value, allocator: std.mem.Allocator) EvalError!*value.Array {
    const list = array.create(allocator) catch return error.OutOfMemory;
    switch (body) {
        .nil => {},
        .string => list.append(allocator, body) catch return error.OutOfMemory,
        .array => |items| for (items.items) |chunk| list.append(allocator, .{ .string = try valueToS(chunk, allocator) }) catch return error.OutOfMemory,
        else => return error.TypeMismatch,
    }
    return list;
}

/// Set header `name` (downcased) to `val`: a String, an Array of them
/// (one field each), or `nil` to remove it.
fn webResponseSetHeader(env: *Environment, allocator: std.mem.Allocator, table: *value.Hash, name: []const u8, val: Value) EvalError!void {
    const key: Value = .{ .string = std.ascii.allocLowerString(allocator, name) catch return error.OutOfMemory };
    if (val == .nil) {
        _ = hash.delete(table, allocator, key) catch |err| return mapHashError(err);
        return;
    }
    const stored: Value = switch (val) {
        .array => |list| blk: {
            const copy = array.create(allocator) catch return error.OutOfMemory;
            for (list.items) |item| {
                const s = try valueToS(item, allocator);
                if (!web.validHeader(.{ .name = name, .value = s })) return webInvalidHeader(env, allocator, name);
                copy.append(allocator, .{ .string = s }) catch return error.OutOfMemory;
            }
            break :blk .{ .array = copy };
        },
        else => blk: {
            const s = try valueToS(val, allocator);
            if (!web.validHeader(.{ .name = name, .value = s })) return webInvalidHeader(env, allocator, name);
            break :blk .{ .string = s };
        },
    };
    _ = hash.set(table, allocator, key, stored) catch |err| return mapHashError(err);
}

fn webInvalidHeader(env: *Environment, allocator: std.mem.Allocator, name: []const u8) EvalError {
    return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "invalid header field: {s}", .{name}) catch return error.OutOfMemory, null);
}

/// Add another value for header `name`, keeping those it has.
fn webResponseAddHeader(env: *Environment, allocator: std.mem.Allocator, table: *value.Hash, name: []const u8, val: []const u8) EvalError!void {
    if (!web.validHeader(.{ .name = name, .value = val })) return webInvalidHeader(env, allocator, name);
    const key: Value = .{ .string = std.ascii.allocLowerString(allocator, name) catch return error.OutOfMemory };
    const existing = (hash.get(table, allocator, key) catch |err| return mapHashError(err)) orelse {
        _ = hash.set(table, allocator, key, .{ .string = val }) catch |err| return mapHashError(err);
        return;
    };
    switch (existing) {
        .array => |list| list.append(allocator, .{ .string = val }) catch return error.OutOfMemory,
        else => {
            const list = array.create(allocator) catch return error.OutOfMemory;
            list.append(allocator, existing) catch return error.OutOfMemory;
            list.append(allocator, .{ .string = val }) catch return error.OutOfMemory;
            _ = hash.set(table, allocator, key, .{ .array = list }) catch |err| return mapHashError(err);
        },
    }
}

fn webResponseHeader(table: *value.Hash, allocator: std.mem.Allocator, name: []const u8) EvalError!?Value {
    const key: Value = .{ .string = std.ascii.allocLowerString(allocator, name) catch return error.OutOfMemory };
    return hash.get(table, allocator, key) catch |err| mapHashError(err);
}

/// `Response#finish`: `[status, headers, body]`, with a `content-length`
/// for the body unless one (or a `transfer-encoding`) is set, and no body
/// or body headers for a status that has none.
fn webResponseFinish(object: *value.Object, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    _ = env;
    const status: u16 = @intCast((try specialGet(object, "status")).integer);
    const table = (try specialGet(object, "headers")).hash;
    var body = (try specialGet(object, "body")).array;
    if (web.statusHasNoBody(status)) {
        _ = hash.delete(table, allocator, webKey("content-type")) catch |err| return mapHashError(err);
        _ = hash.delete(table, allocator, webKey("content-length")) catch |err| return mapHashError(err);
        body = array.create(allocator) catch return error.OutOfMemory;
    } else if ((try webGet(table, allocator, "content-length")) == null and (try webGet(table, allocator, "transfer-encoding")) == null) {
        var length: usize = 0;
        for (body.items) |chunk| length += chunk.string.len;
        try webSet(table, allocator, "content-length", .{ .string = std.fmt.allocPrint(allocator, "{d}", .{length}) catch return error.OutOfMemory });
    }
    return webTripleValue(.{ .status = status, .headers = table, .body = body }, allocator);
}

/// `Response#set_cookie(name, value)` or `set_cookie(name, value:, path:,
/// domain:, max_age:, expires:, secure:, http_only:, same_site:)`.
fn webSetCookie(env: *Environment, allocator: std.mem.Allocator, table: *value.Hash, name: []const u8, val: Value) EvalError!void {
    var out: std.ArrayList(u8) = .empty;
    const options: ?*value.Hash = if (val == .hash) val.hash else null;
    const cookie_value: Value = if (options != null) (try webOption(options, allocator, "value")) orelse .{ .string = "" } else val;
    out.appendSlice(allocator, web.escape(allocator, name) catch return error.OutOfMemory) catch return error.OutOfMemory;
    out.append(allocator, '=') catch return error.OutOfMemory;
    if (cookie_value != .nil) out.appendSlice(allocator, web.escape(allocator, try valueToS(cookie_value, allocator)) catch return error.OutOfMemory) catch return error.OutOfMemory;
    const attributes = [_]struct { option: []const u8, attribute: []const u8 }{
        .{ .option = "domain", .attribute = "domain" },
        .{ .option = "path", .attribute = "path" },
        .{ .option = "max_age", .attribute = "max-age" },
        .{ .option = "expires", .attribute = "expires" },
        .{ .option = "same_site", .attribute = "samesite" },
    };
    for (attributes) |attr| {
        const v = (try webOption(options, allocator, attr.option)) orelse continue;
        if (v == .nil) continue;
        out.print(allocator, "; {s}={s}", .{ attr.attribute, try valueToS(v, allocator) }) catch return error.OutOfMemory;
    }
    if (((try webOption(options, allocator, "secure")) orelse Value{ .nil = {} }).isTruthy()) out.appendSlice(allocator, "; secure") catch return error.OutOfMemory;
    if (((try webOption(options, allocator, "http_only")) orelse Value{ .nil = {} }).isTruthy()) out.appendSlice(allocator, "; httponly") catch return error.OutOfMemory;
    try webResponseAddHeader(env, allocator, table, "set-cookie", out.items);
}

const WebResponseMethod = enum {
    status,
    @"status=",
    headers,
    body,
    @"body=",
    write,
    @"[]",
    @"[]=",
    get_header,
    set_header,
    add_header,
    @"has_header?",
    delete_header,
    content_type,
    @"content_type=",
    content_length,
    location,
    @"location=",
    redirect,
    set_cookie,
    delete_cookie,
    finish,
    to_a,
    each,
    to_http,
    @"informational?",
    @"successful?",
    @"ok?",
    @"redirect?",
    @"redirection?",
    @"client_error?",
    @"server_error?",
    @"not_found?",
    @"empty?",
    to_s,
    inspect,
};

fn evalWebResponseCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(WebResponseMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const table = (try specialGet(object, "headers")).hash;
    const status = (try specialGet(object, "status")).integer;
    const arity: [2]usize = switch (method) {
        .@"status=", .@"body=", .write, .@"[]", .get_header, .@"has_header?", .delete_header, .@"content_type=", .@"location=" => .{ 1, 1 },
        .@"[]=", .set_header, .add_header, .set_cookie => .{ 2, 2 },
        .redirect => .{ 1, 2 },
        .delete_cookie => .{ 1, 2 },
        .to_http => .{ 0, 1 },
        else => .{ 0, 0 },
    };
    try expectArity(args, arity[0], arity[1]);
    switch (method) {
        .status => return .{ .integer = status },
        .@"status=" => {
            try specialIvar(object, allocator, "status", .{ .integer = try webStatusArg(env, allocator, args[0]) });
            return args[0];
        },
        .headers => return .{ .hash = table },
        .body => return try specialGet(object, "body"),
        .@"body=" => {
            try specialIvar(object, allocator, "body", .{ .array = try webBodyArg(args[0], allocator) });
            _ = hash.delete(table, allocator, webKey("content-length")) catch |err| return mapHashError(err);
            return args[0];
        },
        .write => {
            const chunk = try valueToS(args[0], allocator);
            (try specialGet(object, "body")).array.append(allocator, .{ .string = chunk }) catch return error.OutOfMemory;
            return .{ .integer = @intCast(chunk.len) };
        },
        .@"[]", .get_header => return (try webResponseHeader(table, allocator, try webName(args[0]))) orelse .{ .nil = {} },
        .@"[]=", .set_header => {
            try webResponseSetHeader(env, allocator, table, try webName(args[0]), args[1]);
            return args[1];
        },
        .add_header => {
            try webResponseAddHeader(env, allocator, table, try webName(args[0]), try valueToS(args[1], allocator));
            return args[1];
        },
        .@"has_header?" => return .{ .boolean = (try webResponseHeader(table, allocator, try webName(args[0]))) != null },
        .delete_header => {
            const key: Value = .{ .string = std.ascii.allocLowerString(allocator, try webName(args[0])) catch return error.OutOfMemory };
            return (hash.delete(table, allocator, key) catch |err| return mapHashError(err)) orelse .{ .nil = {} };
        },
        .content_type => return (try webGet(table, allocator, "content-type")) orelse .{ .nil = {} },
        .@"content_type=" => {
            try webResponseSetHeader(env, allocator, table, "content-type", args[0]);
            return args[0];
        },
        .content_length => {
            const text = (try webGetString(table, allocator, "content-length")) orelse return .{ .nil = {} };
            return .{ .integer = std.fmt.parseInt(i64, text, 10) catch return .{ .nil = {} } };
        },
        .location => return (try webGet(table, allocator, "location")) orelse .{ .nil = {} },
        .@"location=" => {
            try webResponseSetHeader(env, allocator, table, "location", args[0]);
            return args[0];
        },
        .redirect => {
            // `redirect(target, status = 302)`
            const code = if (args.len == 2) try webStatusArg(env, allocator, args[1]) else 302;
            try specialIvar(object, allocator, "status", .{ .integer = code });
            try webResponseSetHeader(env, allocator, table, "location", .{ .string = try stringArg(args[0]) });
            return args[0];
        },
        .set_cookie => {
            try webSetCookie(env, allocator, table, try webName(args[0]), args[1]);
            return args[1];
        },
        .delete_cookie => {
            // `delete_cookie(name, path: ..., domain: ...)`: an expired,
            // empty cookie with the same scope.
            const options = hash.create(allocator) catch return error.OutOfMemory;
            if (args.len == 2) switch (args[1]) {
                .hash => |h| hash.mergeInPlace(options, allocator, h) catch |err| return mapHashError(err),
                .nil => {},
                else => return error.TypeMismatch,
            };
            _ = hash.set(options, allocator, .{ .symbol = "value" }, .{ .string = "" }) catch |err| return mapHashError(err);
            _ = hash.set(options, allocator, .{ .symbol = "max_age" }, .{ .string = "0" }) catch |err| return mapHashError(err);
            _ = hash.set(options, allocator, .{ .symbol = "expires" }, .{ .string = "Thu, 01 Jan 1970 00:00:00 GMT" }) catch |err| return mapHashError(err);
            try webSetCookie(env, allocator, table, try webName(args[0]), .{ .hash = options });
            return .{ .nil = {} };
        },
        .finish, .to_a => return try webResponseFinish(object, env, allocator),
        .each => {
            const b = block orelse return error.NoBlockGiven;
            for ((try specialGet(object, "body")).array.items) |chunk| _ = try invokeClosureValues(b, &.{chunk}, allocator, writer);
            return .{ .object = object };
        },
        .to_http => return try webSerialize(.{ .object = object }, args.len == 1 and args[0].isTruthy(), env, allocator),
        .@"informational?" => return .{ .boolean = status >= 100 and status < 200 },
        .@"successful?" => return .{ .boolean = status >= 200 and status < 300 },
        .@"ok?" => return .{ .boolean = status == 200 },
        .@"redirect?" => return .{ .boolean = status == 301 or status == 302 or status == 303 or status == 307 or status == 308 },
        .@"redirection?" => return .{ .boolean = status >= 300 and status < 400 },
        .@"client_error?" => return .{ .boolean = status >= 400 and status < 500 },
        .@"server_error?" => return .{ .boolean = status >= 500 and status < 600 },
        .@"not_found?" => return .{ .boolean = status == 404 },
        .@"empty?" => return .{ .boolean = status == 204 or status == 304 },
        .to_s, .inspect => return .{ .string = (try webInspect(object, allocator)).? },
    }
}

//------------------------------------------------------------------------------
// Fola::Web::Builder
//------------------------------------------------------------------------------

/// The app a builder stands for: its endpoint inside each middleware,
/// the first `use` outermost. Built on first use and kept until the next
/// `use` or `run`.
fn webBuilderApp(object: *value.Object, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const cached = try specialGet(object, "app");
    if (cached != .nil) return cached;
    const endpoint = try specialGet(object, "endpoint");
    if (endpoint == .nil) return webError(env, allocator, "missing run statement", .{});
    const app = try webWrap((try specialGet(object, "uses")).array.items, endpoint, env, allocator, writer);
    try specialIvar(object, allocator, "app", app);
    return app;
}

/// `endpoint` inside the middleware `uses` (each `[Klass, args...]`),
/// the first outermost.
fn webWrap(uses: []const Value, endpoint: Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    var app = endpoint;
    var i = uses.len;
    while (i > 0) {
        i -= 1;
        const entry = uses[i].array.items;
        const class_obj = entry[0].class;
        const init_args = allocator.alloc(Value, entry.len) catch return error.OutOfMemory;
        defer allocator.free(init_args);
        init_args[0] = app;
        @memcpy(init_args[1..], entry[1..]);
        app = try webInstantiate(class_obj, init_args, env, allocator, writer);
    }
    return app;
}

/// `class_obj.new(*args)` for a middleware class.
fn webInstantiate(class_obj: *value.Class, args: []const Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (isBuiltinClass(env, class_obj, "Fola::Web::Static")) return webStaticObject(args, env, allocator);
    if (class_obj.is_builtin or class_obj.is_module) return raiseNamed(env, allocator, "TypeError", std.fmt.allocPrint(allocator, "{s} can't be used as middleware", .{class_obj.name}) catch return error.OutOfMemory, null);
    const obj = try allocateInstance(class_obj, env, allocator);
    const init = findMethod(class_obj, "initialize") orelse return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "middleware {s} must take the app in initialize", .{class_obj.name}) catch return error.OutOfMemory, null);
    _ = try invokeFunctionValues(init, args, null, .{ .object = obj }, env, allocator, writer);
    return .{ .object = obj };
}

const WebBuilderMethod = enum { use, run, to_app, call, middleware, to_s, inspect };

fn evalWebBuilderCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(WebBuilderMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const uses = (try specialGet(object, "uses")).array;
    switch (method) {
        .use => {
            try webUse(object, args, env, allocator);
            return .{ .object = object };
        },
        .run => {
            // `run app` or `run { |env| ... }`
            const endpoint: Value = if (block) |b| blk: {
                try expectArity(args, 0, 0);
                break :blk .{ .closure = try webKeepBlock(b, allocator) };
            } else blk: {
                try expectArity(args, 1, 1);
                break :blk args[0];
            };
            try specialIvar(object, allocator, "endpoint", endpoint);
            try specialIvar(object, allocator, "app", .{ .nil = {} });
            return .{ .object = object };
        },
        .to_app => {
            try expectArity(args, 0, 0);
            return try webBuilderApp(object, env, allocator, writer);
        },
        .call => {
            try expectArity(args, 1, 1);
            return try webCallApp(try webBuilderApp(object, env, allocator, writer), args[0], env, allocator, writer);
        },
        .middleware => {
            try expectArity(args, 0, 0);
            const list = array.create(allocator) catch return error.OutOfMemory;
            for (uses.items) |entry| list.append(allocator, entry.array.items[0]) catch return error.OutOfMemory;
            return .{ .array = list };
        },
        .to_s, .inspect => {
            try expectArity(args, 0, 0);
            return .{ .string = (try webInspect(object, allocator)).? };
        },
    }
}

//------------------------------------------------------------------------------
// Fola::Web::Router: the routing DSL
//------------------------------------------------------------------------------
//
//     app = Fola::Web::Router.new do
//       use Fola::Web::Static, root: "public", urls: ["/assets"]
//       get "/" do
//         "Hello, World!"
//       end
//       get "/users/:id" do |id|
//         halt 404 unless id == "1"
//         "user " + params["id"]
//       end
//       not_found { "nothing at " + request.path }
//     end
//
// A router is an app. Its block, and each route's, runs with the router
// (or the route's `Fola::Web::Context`) as `self`. Routes are tried in
// the order they were defined; the first whose verb and pattern match
// the request runs (a GET route answers HEAD too). Its block gets the
// captured values as arguments, and `params` holds them by name over the
// query and form parameters. What the block returns becomes the
// response: a String is the body, an Integer the status, `[status,
// body]` both, and a `Response` or `[status, headers, body]` replaces the
// response outright. A path that matches only other verbs' routes gets a
// 405 with `allow`; one that matches nothing gets the `not_found` block's
// response, or a plain 404.
//
// `use` wraps the router in middleware, as `Builder#use` does. Top-level
// `get "/" do ... end` (and `post`, `put`, ..., `not_found`), once
// `fola/web` is required, defines routes on `Fola::Web.app`.

/// The verbs `Router#get`, `#post`, ... define routes for, by method name.
const WebVerb = enum { get, post, put, patch, delete, head, options };

/// A block a builtin keeps past the call that gave it.
fn webKeepBlock(b: *value.Closure, allocator: std.mem.Allocator) EvalError!*value.Closure {
    const closure = allocator.create(value.Closure) catch return error.OutOfMemory;
    closure.* = b.*;
    @as(*Environment, @ptrCast(@alignCast(b.env))).markEscaped();
    return closure;
}

/// `use Klass, args...` on a builder or router.
fn webUse(object: *value.Object, args: []const Value, env: *Environment, allocator: std.mem.Allocator) EvalError!void {
    if (args.len == 0) return error.ArgumentError;
    if (args[0] != .class) return raiseNamed(env, allocator, "TypeError", "middleware must be a class", null);
    const uses = (try specialGet(object, "uses")).array;
    uses.append(allocator, .{ .array = array.copy(allocator, args) catch return error.OutOfMemory }) catch return error.OutOfMemory;
    try specialIvar(object, allocator, "app", .{ .nil = {} });
}

fn webRouterObject(env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Object {
    const object = try specialObject(env.root(), allocator, "Fola::Web::Router");
    try specialIvar(object, allocator, "routes", .{ .array = array.create(allocator) catch return error.OutOfMemory });
    try specialIvar(object, allocator, "uses", .{ .array = array.create(allocator) catch return error.OutOfMemory });
    try specialIvar(object, allocator, "not_found", .{ .nil = {} });
    try specialIvar(object, allocator, "app", .{ .nil = {} });
    try specialIvar(object, allocator, "views", .{ .string = "views" });
    try specialIvar(object, allocator, "layout", .{ .string = "layout" });
    return object;
}

/// `Fola::Web.app`, made on first use.
fn webClassicRouter(env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Object {
    const module = try getBuiltinClass(env.root(), allocator, "Fola::Web");
    if (module.ivars.get("app")) |app| return app.object;
    const router = try webRouterObject(env, allocator);
    module.ivars.put(allocator, "app", .{ .object = router }) catch return error.OutOfMemory;
    return router;
}

/// A top-level `get "/" do ... end` (any verb, or `not_found`) with no
/// `self` to take it, once `fola/web` is required: a route on
/// `Fola::Web.app`.
fn webClassicCall(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (n.block == null) return null;
    if (std.meta.stringToEnum(WebVerb, n.method) == null and !std.mem.eql(u8, n.method, "not_found")) return null;
    if (!featureLoaded(try loadedFeatures(env, allocator), "fola/web.rb")) return null;
    return try evalReceiverCall(.{ .object = try webClassicRouter(env, allocator) }, n, env, allocator, writer);
}

/// Add a `verb` route for `pattern` to `router`.
fn webAddRoute(router: *value.Object, verb: []const u8, pattern_arg: Value, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator) EvalError!void {
    const pattern = try stringArg(pattern_arg);
    web.validateRoute(pattern) catch return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "invalid route pattern: {s}", .{pattern}) catch return error.OutOfMemory, null);
    const b = block orelse return error.NoBlockGiven;
    const entry = array.create(allocator) catch return error.OutOfMemory;
    entry.append(allocator, .{ .string = verb }) catch return error.OutOfMemory;
    entry.append(allocator, .{ .string = pattern }) catch return error.OutOfMemory;
    entry.append(allocator, .{ .closure = try webKeepBlock(b, allocator) }) catch return error.OutOfMemory;
    (try specialGet(router, "routes")).array.append(allocator, .{ .array = entry }) catch return error.OutOfMemory;
}

const WebRouterMethod = enum { get, post, put, patch, delete, head, options, route, use, not_found, routes, middleware, views, layout, call, to_app, to_s, inspect };

fn evalWebRouterCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(WebRouterMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .get, .post, .put, .patch, .delete, .head, .options => {
            // `get "/path" do |captures...| ... end`
            try expectArity(args, 1, 1);
            const verb = std.ascii.allocUpperString(allocator, n.method) catch return error.OutOfMemory;
            try webAddRoute(object, verb, args[0], block, env, allocator);
            return .{ .object = object };
        },
        .route => {
            // `route "PATCH", "/path" do ... end`, or a list of verbs.
            try expectArity(args, 2, 2);
            const verbs: []const Value = if (args[0] == .array) args[0].array.items else args[0..1];
            if (verbs.len == 0) return error.ArgumentError;
            for (verbs) |v| {
                const verb = std.ascii.allocUpperString(allocator, try webName(v)) catch return error.OutOfMemory;
                if (!web.isToken(verb)) return raiseNamed(env, allocator, "ArgumentError", "invalid request method", null);
                try webAddRoute(object, verb, args[1], block, env, allocator);
            }
            return .{ .object = object };
        },
        .use => {
            try webUse(object, args, env, allocator);
            return .{ .object = object };
        },
        .not_found => {
            // `not_found { ... }`: the route for paths nothing matches.
            try expectArity(args, 0, 0);
            const b = block orelse return error.NoBlockGiven;
            try specialIvar(object, allocator, "not_found", .{ .closure = try webKeepBlock(b, allocator) });
            return .{ .object = object };
        },
        .views => {
            // `views "templates"`: where `render` looks for templates.
            try expectArity(args, 0, 1);
            if (args.len == 1) try specialIvar(object, allocator, "views", .{ .string = try filePathArg(args[0], env) });
            return try specialGet(object, "views");
        },
        .layout => {
            // `layout "main"`, or `layout false` for none.
            try expectArity(args, 0, 1);
            if (args.len == 1) try specialIvar(object, allocator, "layout", switch (args[0]) {
                .nil, .boolean => if (args[0].isTruthy()) return error.TypeMismatch else Value{ .nil = {} },
                else => .{ .string = try webName(args[0]) },
            });
            return try specialGet(object, "layout");
        },
        .routes => {
            // `["GET /", "POST /users", ...]`, in matching order.
            try expectArity(args, 0, 0);
            const list = array.create(allocator) catch return error.OutOfMemory;
            for ((try specialGet(object, "routes")).array.items) |entry| {
                const items = entry.array.items;
                const text = std.fmt.allocPrint(allocator, "{s} {s}", .{ items[0].string, items[1].string }) catch return error.OutOfMemory;
                list.append(allocator, .{ .string = text }) catch return error.OutOfMemory;
            }
            return .{ .array = list };
        },
        .middleware => {
            try expectArity(args, 0, 0);
            const list = array.create(allocator) catch return error.OutOfMemory;
            for ((try specialGet(object, "uses")).array.items) |entry| list.append(allocator, entry.array.items[0]) catch return error.OutOfMemory;
            return .{ .array = list };
        },
        .call => {
            try expectArity(args, 1, 1);
            return try webRouterCall(object, args[0], env, allocator, writer);
        },
        .to_app => {
            try expectArity(args, 0, 0);
            return try webRouterApp(object, env, allocator, writer);
        },
        .to_s, .inspect => {
            try expectArity(args, 0, 0);
            return .{ .string = (try webInspect(object, allocator)).? };
        },
    }
}

/// The app a router stands for: its routes inside its middleware. Built
/// on first use and kept until the next `use`; routes added later still
/// count, since the innermost app looks them up on each call.
fn webRouterApp(router: *value.Object, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const uses = (try specialGet(router, "uses")).array.items;
    if (uses.len == 0) return .{ .object = router };
    const cached = try specialGet(router, "app");
    if (cached != .nil) return cached;
    const endpoint = try specialObject(env.root(), allocator, "Fola::Web::Endpoint");
    try specialIvar(endpoint, allocator, "router", .{ .object = router });
    const app = try webWrap(uses, .{ .object = endpoint }, env, allocator, writer);
    try specialIvar(router, allocator, "app", app);
    return app;
}

fn webRouterCall(router: *value.Object, rack_env: Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (rack_env != .hash) return error.TypeMismatch;
    const app = try webRouterApp(router, env, allocator, writer);
    if (app == .object and app.object == router) return webRouterDispatch(router, rack_env, env, allocator, writer);
    return webCallApp(app, rack_env, env, allocator, writer);
}

/// Run the route that matches `rack_env`'s request, without middleware.
fn webRouterDispatch(router: *value.Object, rack_env: Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (rack_env != .hash) return error.TypeMismatch;
    const table = rack_env.hash;
    const verb = (try webGetString(table, allocator, "REQUEST_METHOD")) orelse "GET";
    const raw_path = (try webGetString(table, allocator, "PATH_INFO")) orelse "";
    const path = if (raw_path.len == 0) "/" else raw_path;

    var captures: std.ArrayList(web.Capture) = .empty;
    defer captures.deinit(allocator);
    var allowed: std.ArrayList(u8) = .empty;
    defer allowed.deinit(allocator);
    for ((try specialGet(router, "routes")).array.items) |entry| {
        const items = entry.array.items;
        const route_verb = items[0].string;
        captures.clearRetainingCapacity();
        if (!(web.matchRoute(allocator, items[1].string, path, &captures) catch return error.OutOfMemory)) continue;
        if (std.mem.eql(u8, route_verb, verb) or (std.mem.eql(u8, verb, "HEAD") and std.mem.eql(u8, route_verb, "GET"))) {
            try webSet(table, allocator, "fola.route", .{ .string = items[1].string });
            return webRunRoute(router, items[2].closure, captures.items, 200, table, env, allocator, writer);
        }
        if (!webListHas(allowed.items, route_verb)) {
            if (allowed.items.len > 0) allowed.appendSlice(allocator, ", ") catch return error.OutOfMemory;
            allowed.appendSlice(allocator, route_verb) catch return error.OutOfMemory;
        }
    }
    if (allowed.items.len > 0) {
        const response = try webResponseObject(env, allocator, .{ .string = "Method Not Allowed" }, .{ .integer = 405 }, .{ .nil = {} });
        const headers = (try specialGet(response, "headers")).hash;
        try webSet(headers, allocator, "content-type", .{ .string = "text/plain; charset=utf-8" });
        try webSet(headers, allocator, "allow", .{ .string = allocator.dupe(u8, allowed.items) catch return error.OutOfMemory });
        return webResponseFinish(response, env, allocator);
    }
    const not_found = try specialGet(router, "not_found");
    if (not_found == .closure) return webRunRoute(router, not_found.closure, &.{}, 404, table, env, allocator, writer);
    const response = try webResponseObject(env, allocator, .{ .string = "Not Found" }, .{ .integer = 404 }, .{ .nil = {} });
    try webSet((try specialGet(response, "headers")).hash, allocator, "content-type", .{ .string = "text/plain; charset=utf-8" });
    return webResponseFinish(response, env, allocator);
}

/// Whether the `, `-separated `list` holds `item`.
fn webListHas(list: []const u8, item: []const u8) bool {
    var it = std.mem.splitSequence(u8, list, ", ");
    while (it.next()) |entry| if (std.mem.eql(u8, entry, item)) return true;
    return false;
}

/// Run a route's block for a request whose path it matched with
/// `captures`, in a fresh `Context` whose response starts at `status`.
fn webRunRoute(router: *value.Object, block: *value.Closure, captures: []const web.Capture, status: i64, table: *value.Hash, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const request = try webRequestObject(env, allocator, table);
    const response = try webResponseObject(env, allocator, .{ .nil = {} }, .{ .integer = status }, .{ .nil = {} });

    // Route parameters over the query and form ones; a bare `*` collects
    // into `params["splat"]`.
    const params = hash.copy(allocator, try webRequestParams(table, env, allocator)) catch |err| return mapHashError(err);
    const block_args = allocator.alloc(Value, captures.len) catch return error.OutOfMemory;
    defer allocator.free(block_args);
    for (captures, 0..) |c, i| {
        const decoded: Value = .{ .string = web.unescape(allocator, c.value, false) catch return error.OutOfMemory };
        block_args[i] = decoded;
        if (c.splat and std.mem.eql(u8, c.name, "splat")) {
            const list = array.create(allocator) catch return error.OutOfMemory;
            list.append(allocator, decoded) catch return error.OutOfMemory;
            try webSet(params, allocator, "splat", .{ .array = list });
        } else {
            try webSet(params, allocator, c.name, decoded);
        }
    }
    try webSet(table, allocator, "fola.route_params", .{ .hash = params });

    const context = try specialObject(env.root(), allocator, "Fola::Web::Context");
    try specialIvar(context, allocator, "env", .{ .hash = table });
    try specialIvar(context, allocator, "request", request);
    try specialIvar(context, allocator, "response", .{ .object = response });
    try specialIvar(context, allocator, "params", .{ .hash = params });
    try specialIvar(context, allocator, "router", .{ .object = router });
    try specialIvar(context, allocator, "rendering", .{ .integer = 0 });

    const root = env.root();
    var returned: Value = .{ .nil = {} };
    const result: Value = invokeClosureScoped(block, block_args, .{ .object = context }, &returned, allocator, writer) catch |err| switch (err) {
        error.Return => if (root.pending_return_target == &returned) blk: {
            root.pending_return_target = null;
            break :blk returned;
        } else return err,
        // `halt` has already set the response.
        error.Thrown => if (root.pending_throw_tag) |tag| blk: {
            if (tag != .object or tag.object != context) return err;
            root.pending_throw_tag = null;
            root.pending_throw_value = .{ .nil = {} };
            break :blk .{ .nil = {} };
        } else return err,
        else => return err,
    };
    if (try webApplyResult(response, result, env, allocator)) |replacement| return replacement;

    const headers = (try specialGet(response, "headers")).hash;
    if ((try webGet(headers, allocator, "content-type")) == null) {
        var length: usize = 0;
        for ((try specialGet(response, "body")).array.items) |chunk| length += chunk.string.len;
        if (length > 0) try webSet(headers, allocator, "content-type", .{ .string = "text/html; charset=utf-8" });
    }
    return webResponseFinish(response, env, allocator);
}

/// Apply what a route block (or `halt`) gave to `response`; a whole
/// response (a `Response`, or a `[status, headers, body]` triple) comes
/// back to be answered instead.
fn webApplyResult(response: *value.Object, result: Value, env: *Environment, allocator: std.mem.Allocator) EvalError!?Value {
    switch (result) {
        .nil => {},
        .string => try specialIvar(response, allocator, "body", .{ .array = try webBodyArg(result, allocator) }),
        .integer => try specialIvar(response, allocator, "status", .{ .integer = try webStatusArg(env, allocator, result) }),
        .array => |list| {
            const items = list.items;
            if (items.len == 3 and items[0] == .integer) return result;
            if (items.len == 2 and items[0] == .integer and (items[1] == .string or items[1] == .array)) {
                try specialIvar(response, allocator, "status", .{ .integer = try webStatusArg(env, allocator, items[0]) });
                try specialIvar(response, allocator, "body", .{ .array = try webBodyArg(items[1], allocator) });
            } else {
                for (items) |chunk| if (chunk != .string) return webRouteResultError(result, env, allocator);
                try specialIvar(response, allocator, "body", .{ .array = try webBodyArg(result, allocator) });
            }
        },
        .object => |o| {
            if (!isBuiltinClass(env, o.class, "Fola::Web::Response")) return webRouteResultError(result, env, allocator);
            if (o == response) return null;
            return try webResponseFinish(o, env, allocator);
        },
        else => return webRouteResultError(result, env, allocator),
    }
    return null;
}

fn webRouteResultError(result: Value, env: *Environment, allocator: std.mem.Allocator) EvalError {
    return webError(env, allocator, "route must return a String, Integer, Array, or Response (got {s})", .{result.typeName()});
}

//------------------------------------------------------------------------------
// Fola::Web::Context: `self` in a route
//------------------------------------------------------------------------------

const WebContextMethod = enum { params, request, response, env, status, headers, content_type, body, halt, redirect, render, escape_html, h, websocket, to_s, inspect };

fn evalWebContextCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(WebContextMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const response = (try specialGet(object, "response")).object;
    const headers = (try specialGet(response, "headers")).hash;
    switch (method) {
        .params, .request, .response, .env => {
            try expectArity(args, 0, 0);
            return try specialGet(object, n.method);
        },
        .status => {
            // `status` or `status 201`
            try expectArity(args, 0, 1);
            if (args.len == 1) try specialIvar(response, allocator, "status", .{ .integer = try webStatusArg(env, allocator, args[0]) });
            return try specialGet(response, "status");
        },
        .headers => {
            // `headers` or `headers "x-a" => "1", ...` (merged in)
            try expectArity(args, 0, 1);
            if (args.len == 1) {
                if (args[0] != .hash) return error.TypeMismatch;
                var it = args[0].hash.entries.iterator();
                while (it.next()) |entry| try webResponseSetHeader(env, allocator, headers, try webName(hash.decodeKey(entry.key_ptr.*)), entry.value_ptr.*);
            }
            return .{ .hash = headers };
        },
        .content_type => {
            // `content_type "text/plain"`, or by extension: `content_type :json`
            try expectArity(args, 0, 1);
            if (args.len == 1) {
                const media: Value = switch (args[0]) {
                    .symbol => |ext| .{ .string = web.mimeType(std.fmt.allocPrint(allocator, ".{s}", .{ext}) catch return error.OutOfMemory) },
                    else => args[0],
                };
                try webResponseSetHeader(env, allocator, headers, "content-type", media);
            }
            return (try webGet(headers, allocator, "content-type")) orelse .{ .nil = {} };
        },
        .body => {
            try expectArity(args, 0, 1);
            if (args.len == 1) try specialIvar(response, allocator, "body", .{ .array = try webBodyArg(args[0], allocator) });
            return try specialGet(response, "body");
        },
        .halt => {
            // `halt`, `halt 404`, `halt "body"`, `halt 401, "body"`,
            // `halt 401, {headers}, "body"`, or `halt [status, headers, body]`.
            try expectArity(args, 0, 3);
            if (args.len == 1 and args[0] == .array and args[0].array.items.len == 3) {
                try webHaltWith(response, args[0].array.items, env, allocator);
            } else if (args.len == 3) {
                try webHaltWith(response, args, env, allocator);
            } else if (args.len == 1) {
                if (args[0] == .array and args[0].array.items.len != 2) return error.TypeMismatch;
                if (try webApplyResult(response, args[0], env, allocator) != null) return error.TypeMismatch;
            } else if (args.len == 2) {
                try specialIvar(response, allocator, "status", .{ .integer = try webStatusArg(env, allocator, args[0]) });
                try specialIvar(response, allocator, "body", .{ .array = try webBodyArg(args[1], allocator) });
            }
            return webHalt(object, env);
        },
        .redirect => {
            // `redirect "/login"` or `redirect "/new", 301`: ends the route.
            try expectArity(args, 1, 2);
            const code = if (args.len == 2) try webStatusArg(env, allocator, args[1]) else 302;
            try specialIvar(response, allocator, "status", .{ .integer = code });
            try webResponseSetHeader(env, allocator, headers, "location", .{ .string = try stringArg(args[0]) });
            return webHalt(object, env);
        },
        .render => return .{ .string = try webContextRender(object, args, env, allocator, writer) },
        .escape_html, .h => {
            try expectArity(args, 1, 1);
            return .{ .string = web.escapeHtml(allocator, try valueToS(args[0], allocator)) catch return error.OutOfMemory };
        },
        .websocket => {
            // `websocket { |ws| ... }` or `websocket(protocols: [...]) { ... }`:
            // answer the upgrade and leave the block for the server to run
            // on the connection; a request that isn't one gets a 4xx.
            try expectArity(args, 0, 1);
            const b = block orelse return error.NoBlockGiven;
            const options: ?*value.Hash = if (args.len == 1) switch (args[0]) {
                .hash => |h| h,
                else => return error.TypeMismatch,
            } else null;
            const table = (try specialGet(object, "env")).hash;
            const handshake = try webHandshake(table, try webOption(options, allocator, "protocols"), env, allocator);
            try specialIvar(response, allocator, "status", try specialGet(handshake, "status"));
            try specialIvar(response, allocator, "headers", try specialGet(handshake, "headers"));
            try specialIvar(response, allocator, "body", try specialGet(handshake, "body"));
            if ((try specialGet(handshake, "status")).integer == 101) try webSet(table, allocator, "fola.websocket", .{ .closure = try webKeepBlock(b, allocator) });
            return webHalt(object, env);
        },
        .to_s, .inspect => {
            try expectArity(args, 0, 0);
            return .{ .string = (try webInspect(object, allocator)).? };
        },
    }
}

/// `halt status, headers, body`: the response replaced by those.
fn webHaltWith(response: *value.Object, triple: []const Value, env: *Environment, allocator: std.mem.Allocator) EvalError!void {
    if (triple[1] != .hash) return error.TypeMismatch;
    try specialIvar(response, allocator, "status", .{ .integer = try webStatusArg(env, allocator, triple[0]) });
    const headers = hash.create(allocator) catch return error.OutOfMemory;
    var it = triple[1].hash.entries.iterator();
    while (it.next()) |entry| try webResponseSetHeader(env, allocator, headers, try webName(hash.decodeKey(entry.key_ptr.*)), entry.value_ptr.*);
    try specialIvar(response, allocator, "headers", .{ .hash = headers });
    try specialIvar(response, allocator, "body", .{ .array = try webBodyArg(triple[2], allocator) });
}

/// End the route `context` runs, with its response as it stands: a
/// `throw` whose tag is the context, so only `webRunRoute` catches it.
fn webHalt(context: *value.Object, env: *Environment) EvalError {
    const root = env.root();
    root.pending_throw_tag = .{ .object = context };
    root.pending_throw_value = .{ .nil = {} };
    return error.Thrown;
}

//------------------------------------------------------------------------------
// Fola::Web::Static: static file serving middleware
//------------------------------------------------------------------------------
//
//     use Fola::Web::Static, root: "public", urls: ["/assets", "/favicon.ico"],
//         index: "index.html", cache_control: "public, max-age=3600"
//
// A GET or HEAD under one of `urls` (all paths by default) is answered
// with the file at that path under `root` when there is one, with its
// `content-type` by extension; anything else goes on to the app. A path
// with a `.` or `..` segment (or a backslash or NUL), encoded or not, is
// refused with a 403 rather than looked up.

fn webStaticObject(args: []const Value, env: *Environment, allocator: std.mem.Allocator) EvalError!Value {
    try expectArity(args, 1, 2);
    const options: ?*value.Hash = if (args.len == 2) switch (args[1]) {
        .hash => |h| h,
        .nil => null,
        else => return error.TypeMismatch,
    } else null;
    const object = try specialObject(env.root(), allocator, "Fola::Web::Static");
    try specialIvar(object, allocator, "app", args[0]);
    const root_dir: []const u8 = if (try webOption(options, allocator, "root")) |r| try filePathArg(r, env) else "public";
    try specialIvar(object, allocator, "root", .{ .string = root_dir });
    const urls = array.create(allocator) catch return error.OutOfMemory;
    if (try webOption(options, allocator, "urls")) |u| switch (u) {
        .array => |list| for (list.items) |item| urls.append(allocator, .{ .string = try stringArg(item) }) catch return error.OutOfMemory,
        .string => urls.append(allocator, u) catch return error.OutOfMemory,
        else => return error.TypeMismatch,
    } else urls.append(allocator, .{ .string = "/" }) catch return error.OutOfMemory;
    try specialIvar(object, allocator, "urls", .{ .array = urls });
    try specialIvar(object, allocator, "index", .{ .string = if (try webOption(options, allocator, "index")) |i| try stringArg(i) else "index.html" });
    try specialIvar(object, allocator, "cache_control", if (try webOption(options, allocator, "cache_control")) |c| .{ .string = try stringArg(c) } else .{ .nil = {} });
    return .{ .object = object };
}

fn webStaticCall(object: *value.Object, rack_env: Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (rack_env != .hash) return error.TypeMismatch;
    const table = rack_env.hash;
    const app = try specialGet(object, "app");
    const verb = (try webGetString(table, allocator, "REQUEST_METHOD")) orelse "GET";
    if (!std.mem.eql(u8, verb, "GET") and !std.mem.eql(u8, verb, "HEAD")) return webCallApp(app, rack_env, env, allocator, writer);
    const raw_path = (try webGetString(table, allocator, "PATH_INFO")) orelse "";
    const path = if (raw_path.len == 0) "/" else raw_path;
    const covered = for ((try specialGet(object, "urls")).array.items) |url| {
        if (web.pathUnder(path, url.string)) break true;
    } else false;
    if (!covered) return webCallApp(app, rack_env, env, allocator, writer);

    const root_dir = (try specialGet(object, "root")).string;
    const index = (try specialGet(object, "index")).string;
    const file_path = (web.staticPath(allocator, root_dir, path, index) catch return error.OutOfMemory) orelse {
        const response = try webResponseObject(env, allocator, .{ .string = "Forbidden" }, .{ .integer = 403 }, .{ .nil = {} });
        try webSet((try specialGet(response, "headers")).hash, allocator, "content-type", .{ .string = "text/plain; charset=utf-8" });
        return webResponseFinish(response, env, allocator);
    };
    const io = fileIo(env);
    if (file.kindOf(io, file_path, true) != .file) return webCallApp(app, rack_env, env, allocator, writer);
    const contents = file.readFile(io, allocator, file_path) catch |err| return fileError(env, allocator, err, file_path);

    const headers = hash.create(allocator) catch return error.OutOfMemory;
    try webSet(headers, allocator, "content-type", .{ .string = web.mimeType(file_path) });
    try webSet(headers, allocator, "content-length", .{ .string = std.fmt.allocPrint(allocator, "{d}", .{contents.len}) catch return error.OutOfMemory });
    const cache_control = try specialGet(object, "cache_control");
    if (cache_control != .nil) try webSet(headers, allocator, "cache-control", cache_control);
    const body = array.create(allocator) catch return error.OutOfMemory;
    body.append(allocator, .{ .string = contents }) catch return error.OutOfMemory;
    return webTripleValue(.{ .status = 200, .headers = headers, .body = body }, allocator);
}

const WebStaticMethod = enum { call, root, urls, to_s, inspect };

fn evalWebStaticCall(object: *value.Object, n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(WebStaticMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .call => {
            try expectArity(args, 1, 1);
            return try webStaticCall(object, args[0], env, allocator, writer);
        },
        .root, .urls => {
            try expectArity(args, 0, 0);
            return try specialGet(object, n.method);
        },
        .to_s, .inspect => {
            try expectArity(args, 0, 0);
            return .{ .string = (try webInspect(object, allocator)).? };
        },
    }
}

//------------------------------------------------------------------------------
// Fola::Web::Template: ERB-like templates
//------------------------------------------------------------------------------
//
//     t = Fola::Web::Template.new("Hi <%= name %>!")
//     t.render(name: "<Ada>")                  # => "Hi &lt;Ada&gt;!"
//     Fola::Web::Template.load("views/page.erb").render({items: [1, 2]}, self)
//
// A template compiles (`web.compileTemplate`) to Fola source that reads
// its locals and builds the output, which is parsed once and kept in the
// root's `template_cache` by path and compiled source: rendering the same
// template with the same local names again skips the parser, and an
// edited file compiles to new source and so is parsed afresh. It runs in
// a scope of its own under the top level, with `self` the scope object
// given (a route's `Context` for `render`), so `params`, `request`, and
// instance variables set in the route all work in it. `yield` in a
// template gives the content it wraps (a layout's page).
//
// In a route, `render "users/show", user: user` renders
// `<views>/users/show.erb` (`views "dir"` on the router; `views` by
// default) inside the layout (`<views>/layout.erb` when there is one;
// `layout "name"` or `layout false` on the router, or `layout:` in the
// call). Templates rendered from templates (partials) get no layout.

fn webTemplateObject(env: *Environment, allocator: std.mem.Allocator, source: []const u8, path: []const u8) EvalError!Value {
    const object = try specialObject(env.root(), allocator, "Fola::Web::Template");
    try specialIvar(object, allocator, "source", .{ .string = source });
    try specialIvar(object, allocator, "path", .{ .string = path });
    return .{ .object = object };
}

/// A template file's contents; a missing file raises `TemplateError`.
fn webReadTemplate(path: []const u8, env: *Environment, allocator: std.mem.Allocator) EvalError![]const u8 {
    const io = fileIo(env);
    if (file.kindOf(io, path, true) != .file) return webTemplateError(env, allocator, "template not found: {s}", .{path});
    return file.readFile(io, allocator, path) catch |err| fileError(env, allocator, err, path);
}

fn webTemplateError(env: *Environment, allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) EvalError {
    return raiseNamed(env, allocator, "Fola::Web::TemplateError", std.fmt.allocPrint(allocator, fmt, args) catch return error.OutOfMemory, null);
}

/// The local names in `locals` (Symbol or String keys), sorted, and the
/// same locals keyed by Symbol, as compiled templates read them.
const WebLocals = struct { names: []const []const u8, table: *value.Hash };

fn webTemplateLocals(locals: ?*value.Hash, env: *Environment, allocator: std.mem.Allocator) EvalError!WebLocals {
    const table = hash.create(allocator) catch return error.OutOfMemory;
    var names: std.ArrayList([]const u8) = .empty;
    if (locals) |l| {
        var it = l.entries.iterator();
        while (it.next()) |entry| {
            const name = try webName(hash.decodeKey(entry.key_ptr.*));
            if (!web.isLocalName(name)) return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "invalid template local: {s}", .{name}) catch return error.OutOfMemory, null);
            const existed = hash.hasKey(table, allocator, .{ .symbol = name }) catch |err| return mapHashError(err);
            _ = hash.set(table, allocator, .{ .symbol = name }, entry.value_ptr.*) catch |err| return mapHashError(err);
            if (!existed) names.append(allocator, name) catch return error.OutOfMemory;
        }
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return .{ .names = names.items, .table = table };
}

/// `source` compiled for `names`, raising `TemplateError` for a tag left
/// open.
fn webCompileTemplate(source: []const u8, path: []const u8, names: []const []const u8, env: *Environment, allocator: std.mem.Allocator) EvalError![]const u8 {
    var diagnostic: web.TemplateDiagnostic = .{};
    return web.compileTemplate(allocator, source, names, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnterminatedTag => webTemplateError(env, allocator, "{s}:{d}: unterminated <% tag", .{ path, diagnostic.line }),
        error.InvalidLocal => raiseNamed(env, allocator, "ArgumentError", "invalid template local", null),
    };
}

/// The parsed program for `compiled` (from the template at `path`), from
/// the cache or parsed now and cached.
fn webTemplateProgram(path: []const u8, compiled: []const u8, env: *Environment, allocator: std.mem.Allocator) EvalError!ast.Node {
    const root = env.root();
    const key = std.mem.concat(allocator, u8, &.{ path, "\x00", compiled }) catch return error.OutOfMemory;
    if (root.template_cache.get(key)) |program| {
        allocator.free(key);
        return program;
    }
    const parser = root.source_parser orelse return raiseNamed(env, allocator, "NotImplementedError", "templates need a source parser", null);
    // Parsed as a method's body, where `yield` is allowed, keeping the
    // template's line numbers; only the body is evaluated.
    const wrapped = std.mem.concat(allocator, u8, &.{ "def __fola_template; ", compiled, "end\n" }) catch return error.OutOfMemory;
    const parsed = switch (parser(root.allocator, path, wrapped) catch return error.OutOfMemory) {
        .parsed => |unit| unit,
        .syntax_error => |message| return raiseNamed(env, allocator, "SyntaxError", message, null),
    };
    root.parsed_sources.append(root.allocator, parsed) catch {
        parsed.release(parsed.context);
        return error.OutOfMemory;
    };
    const statements: []ast.Node = switch (parsed.root) {
        .program => |p| p.statements,
        .statements => |st| st.statements,
        else => &.{},
    };
    if (statements.len != 1 or statements[0] != .def) return webTemplateError(env, allocator, "{s}: template did not compile to a single program", .{path});
    const program = statements[0].def.body;
    const owned_key = root.allocator.dupe(u8, key) catch return error.OutOfMemory;
    root.template_cache.put(root.allocator, owned_key, program) catch return error.OutOfMemory;
    return program;
}

/// Render the template `source` (read from `path`) with `locals`, `self`
/// as `scope` (the top level's when `null`), and `yield` giving
/// `content`.
fn webRenderTemplate(source: []const u8, path: []const u8, locals: ?*value.Hash, scope: ?Value, content: ?[]const u8, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError![]const u8 {
    const root = env.root();
    const l = try webTemplateLocals(locals, env, allocator);
    const compiled = try webCompileTemplate(source, path, l.names, env, allocator);
    const program = try webTemplateProgram(path, compiled, env, allocator);

    // Blocks in the template may outlive the render, so its scope does too.
    const scope_env = Environment.create(allocator, root) catch return error.OutOfMemory;
    scope_env.set("__fola_locals", .{ .hash = l.table }) catch return error.OutOfMemory;
    if (scope) |s| scope_env.current_self = s;
    if (content) |c| {
        const node = allocator.create(ast.StringLiteralNode) catch return error.OutOfMemory;
        node.* = .{ .loc = std.mem.zeroes(ast.Location), .value = c };
        const closure = allocator.create(value.Closure) catch return error.OutOfMemory;
        closure.* = .{ .params = &.{}, .body = .{ .string_literal = node }, .env = scope_env };
        scope_env.current_block = closure;
    }
    const old_path = root.active_path;
    root.active_path = path;
    defer root.active_path = old_path;
    return valueToS(try eval(program, scope_env, allocator, writer), allocator);
}

const WebTemplateClassMethod = enum { new, load, cache_size, clear_cache };

fn evalWebTemplateClassCall(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(WebTemplateClassMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .new => {
            // `Template.new(source, path = "(template)")`
            try expectArity(args, 1, 2);
            return try webTemplateObject(env, allocator, try stringArg(args[0]), if (args.len == 2) try filePathArg(args[1], env) else "(template)");
        },
        .load => {
            // `Template.load(path)`: the template in a file.
            try expectArity(args, 1, 1);
            const path = try filePathArg(args[0], env);
            return try webTemplateObject(env, allocator, try webReadTemplate(path, env, allocator), path);
        },
        .cache_size => {
            try expectArity(args, 0, 0);
            return .{ .integer = @intCast(env.root().template_cache.count()) };
        },
        .clear_cache => {
            // Later renders parse again; programs already parsed stay
            // alive, since methods and blocks they defined point into them.
            try expectArity(args, 0, 0);
            env.root().template_cache.clearRetainingCapacity();
            return .{ .nil = {} };
        },
    }
}

const WebTemplateMethod = enum { render, result, src, source, path, to_s, inspect };

fn evalWebTemplateCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(WebTemplateMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    const source = (try specialGet(object, "source")).string;
    const path = (try specialGet(object, "path")).string;
    switch (method) {
        .render, .result => {
            // `render(locals = {}, scope = nil) { content }`
            try expectArity(args, 0, 2);
            const locals: ?*value.Hash = if (args.len >= 1) switch (args[0]) {
                .hash => |h| h,
                .nil => null,
                else => return error.TypeMismatch,
            } else null;
            const scope: ?Value = if (args.len == 2 and args[1] != .nil) args[1] else null;
            var content: ?[]const u8 = null;
            if (block) |b| content = try valueToS(try invokeClosureValues(b, &.{}, allocator, writer), allocator);
            return .{ .string = try webRenderTemplate(source, path, locals, scope, content, env, allocator, writer) };
        },
        .src => {
            // `src(*local_names)`: the Fola source the template compiles to.
            const names = allocator.alloc([]const u8, args.len) catch return error.OutOfMemory;
            for (args, 0..) |arg, i| {
                names[i] = try webName(arg);
                if (!web.isLocalName(names[i])) return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "invalid template local: {s}", .{names[i]}) catch return error.OutOfMemory, null);
            }
            return .{ .string = try webCompileTemplate(source, path, names, env, allocator) };
        },
        .source, .path => {
            try expectArity(args, 0, 0);
            return try specialGet(object, n.method);
        },
        .to_s, .inspect => {
            try expectArity(args, 0, 0);
            return .{ .string = (try webInspect(object, allocator)).? };
        },
    }
}

/// The file for template `name` under `views`: `name.erb`, or `name` as
/// it is when it already ends in `.erb`. A name may not climb out of
/// `views`.
fn webTemplatePath(views: []const u8, name: []const u8, env: *Environment, allocator: std.mem.Allocator) EvalError![]const u8 {
    var invalid = name.len == 0 or name[0] == '/' or std.mem.indexOfScalar(u8, name, 0) != null or std.mem.indexOfScalar(u8, name, '\\') != null;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |segment| {
        if (std.mem.eql(u8, segment, "..")) invalid = true;
    }
    if (invalid) return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "invalid template name: {s}", .{name}) catch return error.OutOfMemory, null);
    const file_name = if (std.mem.endsWith(u8, name, ".erb")) name else std.mem.concat(allocator, u8, &.{ name, ".erb" }) catch return error.OutOfMemory;
    return file.join(allocator, &.{ views, file_name }) catch error.OutOfMemory;
}

/// `Context#render(template, locals = {})`, with `layout:` among the
/// locals naming the layout (or `false` for none).
fn webContextRender(context: *value.Object, args: []const Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError![]const u8 {
    try expectArity(args, 1, 2);
    var locals: ?*value.Hash = null;
    var layout_option: ?Value = null;
    if (args.len == 2) switch (args[1]) {
        .hash => |h| {
            layout_option = try webOption(h, allocator, "layout");
            const copy = hash.copy(allocator, h) catch |err| return mapHashError(err);
            _ = hash.delete(copy, allocator, .{ .symbol = "layout" }) catch |err| return mapHashError(err);
            _ = hash.delete(copy, allocator, .{ .string = "layout" }) catch |err| return mapHashError(err);
            locals = copy;
        },
        .nil => {},
        else => return error.TypeMismatch,
    };
    const router = (try specialGet(context, "router")).object;
    const views = (try specialGet(router, "views")).string;
    const scope: Value = .{ .object = context };

    const depth = (try specialGet(context, "rendering")).integer;
    try specialIvar(context, allocator, "rendering", .{ .integer = depth + 1 });
    defer context.ivars.put(allocator, "rendering", .{ .integer = depth }) catch {};

    const page = switch (args[0]) {
        .object => |o| if (isBuiltinClass(env, o.class, "Fola::Web::Template"))
            try webRenderTemplate((try specialGet(o, "source")).string, (try specialGet(o, "path")).string, locals, scope, null, env, allocator, writer)
        else
            return error.TypeMismatch,
        else => blk: {
            const path = try webTemplatePath(views, try webName(args[0]), env, allocator);
            break :blk try webRenderTemplate(try webReadTemplate(path, env, allocator), path, locals, scope, null, env, allocator, writer);
        },
    };
    if (depth > 0) return page;

    // The layout: one named in the call must exist; the router's default
    // is used only when its file does.
    const layout: Value = layout_option orelse try specialGet(router, "layout");
    if (!layout.isTruthy()) return page;
    const layout_path = try webTemplatePath(views, try webName(layout), env, allocator);
    if (layout_option == null and file.kindOf(fileIo(env), layout_path, true) != .file) return page;
    return webRenderTemplate(try webReadTemplate(layout_path, env, allocator), layout_path, locals, scope, page, env, allocator, writer);
}

//------------------------------------------------------------------------------
// Fola::Web::WebSocket
//------------------------------------------------------------------------------
//
//     get "/chat" do
//       websocket(protocols: ["chat"]) do |ws|
//         ws.each { |message| ws.send("echo: " + message) }
//       end
//     end
//
//     server = TCPServer.new(8080)
//     loop { client = server.accept; Fola::Web.handle(app, client); client.close }
//
// `websocket` in a route answers a WebSocket upgrade request with the 101
// handshake (`WebSocket.handshake`), or a request that isn't one with a
// 426 (400 for a malformed key), and leaves its block in the env under
// `fola.websocket`. `Fola::Web.handle(app, io)` serves the HTTP requests
// on a connection (keep-alive, pipelined) and, once a response upgrades
// it, runs that block with a `WebSocket` on the connection, closing it
// after if the block didn't.
//
// A `WebSocket` reads and writes frames on any IO: a `TCPSocket`, or an
// object with `readpartial(n)` (returning `nil` or raising `EOFError` at
// the end) and `write(s)`. `receive` gives the next whole message (a
// String; `message_type` says `:text` or `:binary`), answering pings and
// skipping pongs on the way, or `nil` once the connection has closed. A
// frame that breaks the protocol closes the connection with the status
// RFC 6455 gives for it (`close_code`). A server's WebSocket requires its
// peer's frames to be masked; one made with `client: true` masks its own.

fn webHeaderValue(table: *value.Hash, allocator: std.mem.Allocator, key: []const u8) EvalError![]const u8 {
    return (try webGetString(table, allocator, key)) orelse "";
}

/// Whether the env's request asks to upgrade to a WebSocket.
fn webIsWebSocket(table: *value.Hash, allocator: std.mem.Allocator) EvalError!bool {
    if (!std.mem.eql(u8, try webHeaderValue(table, allocator, "REQUEST_METHOD"), "GET")) return false;
    if (!web.headerListHas(try webHeaderValue(table, allocator, "HTTP_UPGRADE"), "websocket")) return false;
    if (!web.headerListHas(try webHeaderValue(table, allocator, "HTTP_CONNECTION"), "upgrade")) return false;
    return (try webGetString(table, allocator, "HTTP_SEC_WEBSOCKET_KEY")) != null;
}

/// The response to a WebSocket upgrade request: a 101 that accepts it
/// (with the first of the client's subprotocols in `protocols`, a String
/// or an Array of them, if any is), a 426 for a request that isn't one or
/// asks for a version other than 13, or a 400 for a malformed key.
fn webHandshake(table: *value.Hash, protocols: ?Value, env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Object {
    const plain = struct {
        fn response(e: *Environment, a: std.mem.Allocator, status: i64) EvalError!*value.Object {
            const r = try webResponseObject(e, a, .{ .string = web.reasonPhrase(@intCast(status)).? }, .{ .integer = status }, .{ .nil = {} });
            try webSet((try specialGet(r, "headers")).hash, a, "content-type", .{ .string = "text/plain; charset=utf-8" });
            return r;
        }
    }.response;
    if (!try webIsWebSocket(table, allocator)) {
        const r = try plain(env, allocator, 426);
        const headers = (try specialGet(r, "headers")).hash;
        try webSet(headers, allocator, "upgrade", .{ .string = "websocket" });
        try webSet(headers, allocator, "connection", .{ .string = "Upgrade" });
        return r;
    }
    if (!std.mem.eql(u8, std.mem.trim(u8, try webHeaderValue(table, allocator, "HTTP_SEC_WEBSOCKET_VERSION"), " \t"), "13")) {
        const r = try plain(env, allocator, 426);
        try webSet((try specialGet(r, "headers")).hash, allocator, "sec-websocket-version", .{ .string = "13" });
        return r;
    }
    const key = try webHeaderValue(table, allocator, "HTTP_SEC_WEBSOCKET_KEY");
    if (!web.validWebSocketKey(key)) return plain(env, allocator, 400);

    const r = try webResponseObject(env, allocator, .{ .nil = {} }, .{ .integer = 101 }, .{ .nil = {} });
    const headers = (try specialGet(r, "headers")).hash;
    try webSet(headers, allocator, "upgrade", .{ .string = "websocket" });
    try webSet(headers, allocator, "connection", .{ .string = "Upgrade" });
    const accept = web.acceptKey(key);
    try webSet(headers, allocator, "sec-websocket-accept", .{ .string = allocator.dupe(u8, &accept) catch return error.OutOfMemory });
    if (protocols) |p| if (p != .nil) {
        const supported: []const Value = switch (p) {
            .array => |list| list.items,
            .string, .symbol => (&p)[0..1],
            else => return error.TypeMismatch,
        };
        var offered = std.mem.splitScalar(u8, try webHeaderValue(table, allocator, "HTTP_SEC_WEBSOCKET_PROTOCOL"), ',');
        outer: while (offered.next()) |item| {
            const name = std.mem.trim(u8, item, " \t");
            for (supported) |s| if (std.mem.eql(u8, try webName(s), name)) {
                try webSet(headers, allocator, "sec-websocket-protocol", .{ .string = name });
                break :outer;
            };
        }
    };
    return r;
}

//------------------------------------------------------------------------------
// Reading and writing a connection
//------------------------------------------------------------------------------

/// The next bytes from `io` (a stream socket, or an object with
/// `readpartial`), or `null` at the end of the stream.
fn webIoRead(io: Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?[]const u8 {
    if (io == .object) {
        const o = io.object;
        if (isStreamSocket(env, o)) {
            if ((try specialGet(o, "closed")).boolean) return null;
            if ((try specialGet(o, "rbuf")).string.len == 0 and !try fillSocketBuffer(o, env, allocator)) return null;
            return try takeSocketBuffer(o, allocator, (try specialGet(o, "rbuf")).string.len);
        }
        if (findMethod(o.class, "readpartial")) |func| {
            const result = invokeFunctionValues(func, &.{.{ .integer = 16384 }}, null, io, env, allocator, writer) catch |err| {
                const root = env.root();
                if (err == error.RaisedException and root.pending_exception == .object and webIsA(env, root.pending_exception.object.class, "EOFError")) {
                    root.pending_exception = .{ .nil = {} };
                    return null;
                }
                return err;
            };
            return switch (result) {
                .nil => null,
                .string => |s| if (s.len == 0) null else s,
                else => error.TypeMismatch,
            };
        }
    }
    return raiseNamed(env, allocator, "TypeError", std.fmt.allocPrint(allocator, "connection must respond to readpartial and write (got {s})", .{io.typeName()}) catch return error.OutOfMemory, null);
}

fn webIoWrite(io: Value, bytes: []const u8, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    if (io == .object) {
        const o = io.object;
        if (isStreamSocket(env, o)) return socketWrite(o, bytes, env, allocator);
        if (findMethod(o.class, "write")) |func| {
            _ = try invokeFunctionValues(func, &.{.{ .string = bytes }}, null, io, env, allocator, writer);
            return;
        }
    }
    return raiseNamed(env, allocator, "TypeError", std.fmt.allocPrint(allocator, "connection must respond to readpartial and write (got {s})", .{io.typeName()}) catch return error.OutOfMemory, null);
}

/// Whether `class_obj` is the builtin class `name` or inherits from it.
fn webIsA(env: *Environment, class_obj: *value.Class, name: []const u8) bool {
    var c: ?*value.Class = class_obj;
    while (c) |k| : (c = k.superclass) if (isBuiltinClass(env, k, name)) return true;
    return false;
}

/// `Fola::Web.handle(app, io, defaults = {})`: serve the requests on one
/// connection, as long as it's kept alive, and the WebSocket session a
/// response upgrades it to. Returns how many requests were answered.
fn webHandle(args: []const Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    try expectArity(args, 2, 3);
    const app = args[0];
    const io = args[1];
    const defaults: ?*value.Hash = if (args.len == 3) switch (args[2]) {
        .hash => |h| h,
        .nil => null,
        else => return error.TypeMismatch,
    } else null;
    var buffer: []const u8 = "";
    var served: i64 = 0;
    while (true) {
        const parsed = web.parse(allocator, buffer, .{}) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            // A request the parser can't trust ends the connection.
            const status = web.errorStatus(err);
            const headers = [_]web.Header{ .{ .name = "Content-Type", .value = "text/plain; charset=utf-8" }, .{ .name = "Connection", .value = "close" } };
            var out: std.Io.Writer.Allocating = .init(allocator);
            web.writeResponse(&out.writer, status, &headers, web.reasonPhrase(status) orelse "", .{}) catch return error.OutOfMemory;
            try webIoWrite(io, out.written(), env, allocator, writer);
            return .{ .integer = served };
        };
        switch (parsed) {
            .incomplete => {
                const chunk = (try webIoRead(io, env, allocator, writer)) orelse return .{ .integer = served };
                buffer = std.mem.concat(allocator, u8, &.{ buffer, chunk }) catch return error.OutOfMemory;
            },
            .complete => |c| {
                const table = try webEnvFromRequest(allocator, c.request, c.consumed, defaults);
                buffer = buffer[c.consumed..];
                const response = try webTriple(try webCallApp(app, .{ .hash = table }, env, allocator, writer), env, allocator);
                served += 1;
                if (response.status == 101) {
                    try webIoWrite(io, (try webSerialize(try webTripleValue(response, allocator), false, env, allocator)).string, env, allocator, writer);
                    const session = (try webGet(table, allocator, "fola.websocket")) orelse return .{ .integer = served };
                    if (session != .closure) return .{ .integer = served };
                    const protocol = (try webGet(response.headers, allocator, "sec-websocket-protocol")) orelse Value{ .nil = {} };
                    const ws = try webSocketObject(env, allocator, io, false, protocol, buffer, web.FrameLimits.default_max);
                    _ = invokeClosureValues(session.closure, &.{.{ .object = ws }}, allocator, writer) catch |err| {
                        // Tell the peer the server failed, then report it.
                        if (!(try specialGet(ws, "closed")).boolean) {
                            const saved = env.root().pending_exception;
                            webSocketFail(ws, 1011, env, allocator, writer) catch {};
                            env.root().pending_exception = saved;
                        }
                        return err;
                    };
                    if (!(try specialGet(ws, "closed")).boolean) try webSocketClose(ws, 1000, "", env, allocator, writer);
                    return .{ .integer = served };
                }
                if (!c.request.keep_alive) try webSet(response.headers, allocator, "connection", .{ .string = "close" });
                const head = std.mem.eql(u8, c.request.method, "HEAD");
                try webIoWrite(io, (try webSerialize(try webTripleValue(response, allocator), head, env, allocator)).string, env, allocator, writer);
                if (!c.request.keep_alive) return .{ .integer = served };
            },
        }
    }
}

//------------------------------------------------------------------------------
// The WebSocket object
//------------------------------------------------------------------------------

fn webSocketObject(env: *Environment, allocator: std.mem.Allocator, io: Value, client: bool, protocol: Value, buffered: []const u8, max_message: usize) EvalError!*value.Object {
    const object = try specialObject(env.root(), allocator, "Fola::Web::WebSocket");
    try specialIvar(object, allocator, "io", io);
    try specialIvar(object, allocator, "client", .{ .boolean = client });
    try specialIvar(object, allocator, "protocol", protocol);
    try specialIvar(object, allocator, "rbuf", .{ .string = buffered });
    try specialIvar(object, allocator, "max_message", .{ .integer = @intCast(max_message) });
    try specialIvar(object, allocator, "closed", .{ .boolean = false });
    try specialIvar(object, allocator, "close_sent", .{ .boolean = false });
    try specialIvar(object, allocator, "close_code", .{ .nil = {} });
    try specialIvar(object, allocator, "close_reason", .{ .nil = {} });
    try specialIvar(object, allocator, "message_type", .{ .nil = {} });
    return object;
}

/// Write one frame, masked when the WebSocket is a client's.
fn webSocketWriteFrame(object: *value.Object, opcode: web.Opcode, payload: []const u8, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    var mask: ?[4]u8 = null;
    if ((try specialGet(object, "client")).boolean) {
        var key: [4]u8 = undefined;
        fileIo(env).random(&key);
        mask = key;
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    web.writeFrame(&out.writer, true, opcode, payload, mask) catch return error.OutOfMemory;
    try webIoWrite(try specialGet(object, "io"), out.written(), env, allocator, writer);
}

/// Send a data or control frame on an open WebSocket.
fn webSocketSend(object: *value.Object, opcode: web.Opcode, payload: []const u8, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    if ((try specialGet(object, "closed")).boolean or (try specialGet(object, "close_sent")).boolean) return raiseNamed(env, allocator, "IOError", "closed WebSocket", null);
    if (opcode.isControl() and payload.len > 125) return raiseNamed(env, allocator, "ArgumentError", "control frame payload over 125 bytes", null);
    if (opcode == .text and !std.unicode.utf8ValidateSlice(payload)) return raiseNamed(env, allocator, "ArgumentError", "text message is not valid UTF-8", null);
    try webSocketWriteFrame(object, opcode, payload, env, allocator, writer);
}

fn webSocketSendClose(object: *value.Object, code: ?u16, reason: []const u8, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    if ((try specialGet(object, "close_sent")).boolean) return;
    try specialIvar(object, allocator, "close_sent", .{ .boolean = true });
    const payload: []const u8 = if (code) |c| web.closePayload(allocator, c, reason) catch return error.OutOfMemory else "";
    try webSocketWriteFrame(object, .close, payload, env, allocator, writer);
}

/// End the connection after the peer broke the protocol.
fn webSocketFail(object: *value.Object, code: u16, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    try specialIvar(object, allocator, "closed", .{ .boolean = true });
    try specialIvar(object, allocator, "close_code", .{ .integer = code });
    try webSocketSendClose(object, code, "", env, allocator, writer);
}

/// The next whole message, or `null` once the connection has closed.
fn webSocketReceive(object: *value.Object, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?[]const u8 {
    if ((try specialGet(object, "closed")).boolean) return null;
    const client = (try specialGet(object, "client")).boolean;
    const max: usize = @intCast((try specialGet(object, "max_message")).integer);
    var assembler: web.Assembler = .{ .max_message = max };
    defer assembler.deinit(allocator);
    while (true) {
        const rbuf = (try specialGet(object, "rbuf")).string;
        const parsed = web.parseFrame(allocator, rbuf, .{ .max_payload = max, .require_mask = !client }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try webSocketFail(object, web.closeCodeFor(err), env, allocator, writer);
            return null;
        };
        const c = switch (parsed) {
            .incomplete => {
                const chunk = (try webIoRead(try specialGet(object, "io"), env, allocator, writer)) orelse {
                    // Gone without a close frame: 1006, "abnormal closure".
                    try specialIvar(object, allocator, "closed", .{ .boolean = true });
                    if ((try specialGet(object, "close_code")) == .nil) try specialIvar(object, allocator, "close_code", .{ .integer = 1006 });
                    return null;
                };
                try specialIvar(object, allocator, "rbuf", .{ .string = std.mem.concat(allocator, u8, &.{ rbuf, chunk }) catch return error.OutOfMemory });
                continue;
            },
            .complete => |c| c,
        };
        try specialIvar(object, allocator, "rbuf", .{ .string = rbuf[c.consumed..] });
        const message = (assembler.feed(allocator, c.frame) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try webSocketFail(object, web.closeCodeFor(err), env, allocator, writer);
            return null;
        }) orelse continue;
        switch (message.kind) {
            .ping => if (!(try specialGet(object, "close_sent")).boolean) try webSocketWriteFrame(object, .pong, message.data, env, allocator, writer),
            .pong => {},
            .close => {
                try specialIvar(object, allocator, "close_code", .{ .integer = message.code });
                try specialIvar(object, allocator, "close_reason", .{ .string = message.data });
                // Answer with the same status, as RFC 6455 says to.
                try webSocketSendClose(object, if (message.code == 1005) null else message.code, "", env, allocator, writer);
                try specialIvar(object, allocator, "closed", .{ .boolean = true });
                return null;
            },
            .text, .binary => {
                try specialIvar(object, allocator, "message_type", .{ .symbol = @tagName(message.kind) });
                return message.data;
            },
        }
    }
}

/// Send a close frame and read until the peer answers it (or goes).
fn webSocketClose(object: *value.Object, code: u16, reason: []const u8, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    if ((try specialGet(object, "closed")).boolean) return;
    try webSocketSendClose(object, code, reason, env, allocator, writer);
    while (try webSocketReceive(object, env, allocator, writer) != null) {}
}

fn webOpcodeArg(val: Value) EvalError!web.Opcode {
    return switch (val) {
        .symbol, .string => |name| std.meta.stringToEnum(web.Opcode, name) orelse error.ArgumentError,
        .integer => |i| if (i >= 0 and i <= 15) @enumFromInt(@as(u4, @intCast(i))) else error.ArgumentError,
        else => error.TypeMismatch,
    };
}

const WebSocketClassMethod = enum { new, accept_key, handshake, @"websocket?", encode_frame, decode_frame };

fn evalWebSocketClassCall(n: *ast.CallNode, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(WebSocketClassMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .new => {
            // `WebSocket.new(io, client: false, protocol: nil, max_message: 16 MiB)`
            try expectArity(args, 1, 2);
            const options: ?*value.Hash = if (args.len == 2) switch (args[1]) {
                .hash => |h| h,
                else => return error.TypeMismatch,
            } else null;
            const client = if (try webOption(options, allocator, "client")) |c| c.isTruthy() else false;
            const protocol = (try webOption(options, allocator, "protocol")) orelse Value{ .nil = {} };
            const max: usize = if (try webOption(options, allocator, "max_message")) |m| std.math.cast(usize, try expectInteger(m)) orelse return error.ArgumentError else web.FrameLimits.default_max;
            return .{ .object = try webSocketObject(env, allocator, args[0], client, protocol, "", max) };
        },
        .accept_key => {
            try expectArity(args, 1, 1);
            const accept = web.acceptKey(try stringArg(args[0]));
            return .{ .string = allocator.dupe(u8, &accept) catch return error.OutOfMemory };
        },
        .handshake => {
            // `WebSocket.handshake(env, protocols = nil)`: the Response.
            try expectArity(args, 1, 2);
            if (args[0] != .hash) return error.TypeMismatch;
            return .{ .object = try webHandshake(args[0].hash, if (args.len == 2) args[1] else null, env, allocator) };
        },
        .@"websocket?" => {
            try expectArity(args, 1, 1);
            if (args[0] != .hash) return error.TypeMismatch;
            return .{ .boolean = try webIsWebSocket(args[0].hash, allocator) };
        },
        .encode_frame => {
            // `encode_frame(data, opcode = :text, mask: nil, fin: true)`,
            // `mask` being 4 bytes to mask with.
            try expectArity(args, 1, 3);
            var options: ?*value.Hash = null;
            var positional = args;
            if (args.len >= 2 and args[args.len - 1] == .hash) {
                options = args[args.len - 1].hash;
                positional = args[0 .. args.len - 1];
            }
            if (positional.len > 2) return error.ArgumentError;
            const opcode = if (positional.len == 2) try webOpcodeArg(positional[1]) else .text;
            const fin = if (try webOption(options, allocator, "fin")) |f| f.isTruthy() else true;
            var mask: ?[4]u8 = null;
            if (try webOption(options, allocator, "mask")) |m| if (m != .nil) {
                const bytes = try stringArg(m);
                if (bytes.len != 4) return raiseNamed(env, allocator, "ArgumentError", "mask must be 4 bytes", null);
                mask = bytes[0..4].*;
            };
            var out: std.Io.Writer.Allocating = .init(allocator);
            web.writeFrame(&out.writer, fin, opcode, try stringArg(positional[0]), mask) catch return error.OutOfMemory;
            return .{ .string = out.toOwnedSlice() catch return error.OutOfMemory };
        },
        .decode_frame => {
            // `decode_frame(bytes)`: `{fin:, opcode:, masked:, payload:,
            // length:}` (`length` being the bytes the frame took), or `nil`
            // when `bytes` doesn't hold all of it yet.
            try expectArity(args, 1, 1);
            const parsed = web.parseFrame(allocator, try stringArg(args[0]), .{}) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return webError(env, allocator, "{s}", .{web.frameErrorMessage(err)});
            };
            const c = switch (parsed) {
                .incomplete => return .{ .nil = {} },
                .complete => |c| c,
            };
            const table = hash.create(allocator) catch return error.OutOfMemory;
            const entries = [_]struct { []const u8, Value }{
                .{ "fin", .{ .boolean = c.frame.fin } },
                .{ "opcode", .{ .symbol = @tagName(c.frame.opcode) } },
                .{ "masked", .{ .boolean = c.frame.masked } },
                .{ "payload", .{ .string = c.frame.payload } },
                .{ "length", .{ .integer = @intCast(c.consumed) } },
            };
            for (entries) |e| _ = hash.set(table, allocator, .{ .symbol = e[0] }, e[1]) catch |err| return mapHashError(err);
            return .{ .hash = table };
        },
    }
}

const WebSocketMethod = enum { send, text, binary, ping, pong, receive, each, close, @"closed?", close_code, close_reason, protocol, message_type, @"client?", io, to_s, inspect };

fn evalWebSocketCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const method = std.meta.stringToEnum(WebSocketMethod, n.method) orelse return null;
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    switch (method) {
        .send, .text, .binary => {
            // `send(text)`, `send(bytes, :binary)`, `text(s)`, `binary(s)`
            try expectArity(args, 1, if (method == .send) 2 else 1);
            const opcode: web.Opcode = switch (method) {
                .binary => .binary,
                .text => .text,
                else => if (args.len == 2) try webOpcodeArg(args[1]) else .text,
            };
            if (opcode != .text and opcode != .binary) return raiseNamed(env, allocator, "ArgumentError", "send takes :text or :binary", null);
            try webSocketSend(object, opcode, try valueToS(args[0], allocator), env, allocator, writer);
            return .{ .object = object };
        },
        .ping, .pong => {
            try expectArity(args, 0, 1);
            try webSocketSend(object, if (method == .ping) .ping else .pong, if (args.len == 1) try stringArg(args[0]) else "", env, allocator, writer);
            return .{ .object = object };
        },
        .receive => {
            try expectArity(args, 0, 0);
            return optionalString(try webSocketReceive(object, env, allocator, writer));
        },
        .each => {
            // `each { |message| ... }` until the connection closes.
            try expectArity(args, 0, 0);
            const b = block orelse return error.NoBlockGiven;
            while (try webSocketReceive(object, env, allocator, writer)) |message| {
                _ = try invokeClosureValues(b, &.{.{ .string = message }}, allocator, writer);
            }
            return .{ .nil = {} };
        },
        .close => {
            // `close(code = 1000, reason = "")`
            try expectArity(args, 0, 2);
            const code_arg = if (args.len >= 1) try expectInteger(args[0]) else 1000;
            const code = std.math.cast(u16, code_arg) orelse 0;
            if (!web.validCloseCode(code)) return raiseNamed(env, allocator, "ArgumentError", std.fmt.allocPrint(allocator, "invalid close code {d}", .{code_arg}) catch return error.OutOfMemory, null);
            const reason = if (args.len == 2) try stringArg(args[1]) else "";
            if (reason.len > 123) return raiseNamed(env, allocator, "ArgumentError", "close reason over 123 bytes", null);
            try webSocketClose(object, code, reason, env, allocator, writer);
            return .{ .nil = {} };
        },
        .@"closed?" => return .{ .boolean = (try specialGet(object, "closed")).boolean },
        .@"client?" => return .{ .boolean = (try specialGet(object, "client")).boolean },
        .close_code, .close_reason, .protocol, .message_type, .io => {
            try expectArity(args, 0, 0);
            return try specialGet(object, n.method);
        },
        .to_s, .inspect => {
            try expectArity(args, 0, 0);
            return .{ .string = (try webInspect(object, allocator)).? };
        },
    }
}

//------------------------------------------------------------------------------
// Fola::DB (`require 'fola/db'`): models and the query builder
//
// An ActiveRecord-like ORM over SQLite3. `Fola::DB.connect(path)` opens
// the connection every model shares (kept in the `connection` ivar of the
// `Fola::DB` module). A model is a user class under `Fola::DB::Model`:
//
//     class User < Fola::DB::Model
//     end
//     User.create(name: "ada")
//     User.where(name: "ada").order(:id).limit(10).to_a
//
// Its table defaults to the pluralized snake_case class name
// (`self.table_name = "..."` overrides it), its primary key to `id`, and
// its columns come from `PRAGMA table_info`, cached on the class until
// `reset_column_information`. A record keeps its column values in the
// `fola_db_attributes` Hash (String keys, in table order), a copy of them
// as last loaded or saved in `fola_db_original` (dirty tracking compares
// the two), and its state in `fola_db_new` and `fola_db_destroyed`.
// Column readers and writers, `<col>_changed?` and `<col>_was` are
// answered natively after the class's own methods, so a model may
// override any of them.
//
// `Fola::DB::Relation` is an immutable query: `where`, `order`, `limit`,
// and `offset` each return a new relation, and nothing runs until a
// relation is loaded (`to_a`, `each`, `first`, `count`, ...). Its parts
// live in ivars: `model`, `wheres` (SQL fragments, ANDed), `binds` (their
// values, in placeholder order), `orders`, `limit`, `offset`, and
// `scope` (the `column: value` pairs from `where`, which `new`/`create`
// on the relation start from). Methods a relation doesn't know go to the
// Array of its records, so `map`, `select`, `sum`, ... work. The SQL
// text itself is built by `db.zig`.
//------------------------------------------------------------------------------

const orm = @import("db.zig");

const db_constants = [_][]const u8{ "Fola::DB::Model", "Fola::DB::Relation", "Fola::DB::Error", "Fola::DB::ConnectionNotEstablished", "Fola::DB::RecordNotFound", "Fola::DB::UnknownAttributeError" };

/// The superclass of a `Fola::DB` builtin class that isn't `Object`'s
/// (see `getBuiltinClass`).
fn dbSuperclassName(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "Fola::DB::Error")) return "StandardError";
    if (std.mem.eql(u8, name, "Fola::DB::ConnectionNotEstablished") or std.mem.eql(u8, name, "Fola::DB::RecordNotFound") or std.mem.eql(u8, name, "Fola::DB::UnknownAttributeError")) return "Fola::DB::Error";
    return null;
}

fn dbError(env: *Environment, allocator: std.mem.Allocator, class_name: []const u8, comptime fmt: []const u8, args: anytype) EvalError {
    return raiseNamed(env, allocator, class_name, std.fmt.allocPrint(allocator, fmt, args) catch return error.OutOfMemory, null);
}

fn dbOom(err: std.mem.Allocator.Error) EvalError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
    };
}

// --- connection --------------------------------------------------------------

fn dbModule(env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Class {
    return getBuiltinClass(env.root(), allocator, "Fola::DB");
}

/// The shared `SQLite3::Database`, or a `ConnectionNotEstablished` raise.
fn dbConnectionObject(env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Object {
    const module = try dbModule(env, allocator);
    if (module.ivars.get("connection")) |conn| {
        if (conn == .object and pointerIvar(sqlite.RawDb, conn.object, "handle") != null) return conn.object;
    }
    return dbError(env, allocator, "Fola::DB::ConnectionNotEstablished", "no database connection; call Fola::DB.connect first", .{});
}

/// Run `sql` with positional `binds`, returning its rows as Hashes keyed
/// by column name (whatever the connection's `results_as_hash`).
fn dbQuery(sql: []const u8, binds: []const Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!*value.Array {
    const conn = try dbConnectionObject(env, allocator);
    const handle = try sqliteDatabase(conn, env, allocator);
    const stmt = (handle.prepare(sql, null) catch return sqliteError(env, allocator, handle)) orelse return array.create(allocator) catch return error.OutOfMemory;
    defer stmt.finalize();
    for (binds, 1..) |val, index| {
        const bind = sqliteBindValue(val) catch return dbError(env, allocator, "TypeError", "can't store a {s} in the database", .{val.typeName()});
        stmt.bind(index, bind) catch return sqliteError(env, allocator, handle);
    }
    return (try sqliteRows(stmt, true, null, null, env, allocator, writer)).array;
}

/// Run a statement that returns no rows; the number of rows it changed.
fn dbExec(sql: []const u8, binds: []const Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!i64 {
    _ = try dbQuery(sql, binds, env, allocator, writer);
    const conn = try dbConnectionObject(env, allocator);
    return (try sqliteDatabase(conn, env, allocator)).changes();
}

fn dbLastInsertRowId(env: *Environment, allocator: std.mem.Allocator) EvalError!i64 {
    const conn = try dbConnectionObject(env, allocator);
    return (try sqliteDatabase(conn, env, allocator)).lastInsertRowId();
}

/// The first column of the first row `sql` returns, or nil.
fn dbScalar(sql: []const u8, binds: []const Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const rows = try dbQuery(sql, binds, env, allocator, writer);
    if (rows.items.len == 0) return .{ .nil = {} };
    const row = rows.items[0].hash;
    return if (row.entries.count() > 0) row.entries.values()[0] else .{ .nil = {} };
}

// --- model classes -----------------------------------------------------------

fn dbModelBase(env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Class {
    return getBuiltinClass(env.root(), allocator, "Fola::DB::Model");
}

/// Whether `class_obj` is a model: a class under (not) `Fola::DB::Model`.
fn isDbModelClass(env: *Environment, class_obj: *value.Class) bool {
    const base = env.root().builtin_classes.get("Fola::DB::Model") orelse return false;
    return class_obj != base and classInherits(class_obj, base);
}

/// A setting (`table_name`, `primary_key`) made on `class_obj` or the
/// model class it inherits from.
fn dbModelSetting(env: *Environment, class_obj: *value.Class, key: []const u8) ?Value {
    var current: ?*value.Class = class_obj;
    while (current) |c| : (current = c.superclass) {
        if (!isDbModelClass(env, c)) break;
        if (c.ivars.get(key)) |v| return v;
    }
    return null;
}

/// `class_obj`'s table: its `table_name` setting, else named after the
/// model class just under `Fola::DB::Model` (so a subclass of a model
/// shares its table).
fn dbTableName(class_obj: *value.Class, env: *Environment, allocator: std.mem.Allocator) EvalError![]const u8 {
    if (dbModelSetting(env, class_obj, "fola_db_table")) |v| return v.string;
    var top = class_obj;
    while (top.superclass) |s| : (top = s) {
        if (!isDbModelClass(env, s)) break;
    }
    const name = orm.tableName(allocator, top.name) catch return error.OutOfMemory;
    top.ivars.put(allocator, "fola_db_table", .{ .string = name }) catch return error.OutOfMemory;
    return name;
}

fn dbPrimaryKey(class_obj: *value.Class, env: *Environment) []const u8 {
    if (dbModelSetting(env, class_obj, "fola_db_primary_key")) |v| return v.string;
    return "id";
}

const DbColumn = struct { name: []const u8, boolean: bool, default: Value };

/// The `ivars` key the column list of a table is cached under on a class.
const db_columns_key = "fola_db_columns";

/// `class_obj`'s columns, from `PRAGMA table_info` the first time. A
/// missing table raises `Fola::DB::Error`. The cache is an Array of
/// `[name, boolean?, default]` triples.
fn dbColumns(class_obj: *value.Class, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError![]const DbColumn {
    const cache = if (class_obj.ivars.get(db_columns_key)) |cached| cached.array else blk: {
        const table = try dbTableName(class_obj, env, allocator);
        const quoted = orm.quoteIdent(allocator, table) catch return error.OutOfMemory;
        const sql = std.fmt.allocPrint(allocator, "PRAGMA table_info({s})", .{quoted}) catch return error.OutOfMemory;
        const rows = try dbQuery(sql, &.{}, env, allocator, writer);
        if (rows.items.len == 0) return dbError(env, allocator, "Fola::DB::Error", "table \"{s}\" for {s} does not exist", .{ table, class_obj.name });
        const list = array.create(allocator) catch return error.OutOfMemory;
        for (rows.items) |row| {
            const name = (try webGet(row.hash, allocator, "name")).?;
            const decl = (try webGet(row.hash, allocator, "type")) orelse Value{ .nil = {} };
            const upper = std.ascii.allocUpperString(allocator, if (decl == .string) decl.string else "") catch return error.OutOfMemory;
            const boolean = std.mem.indexOf(u8, upper, "BOOL") != null;
            const default = (try webGet(row.hash, allocator, "dflt_value")) orelse Value{ .nil = {} };
            const triple = array.copy(allocator, &.{ name, .{ .boolean = boolean }, dbParseDefault(default, boolean, allocator) }) catch return error.OutOfMemory;
            list.append(allocator, .{ .array = triple }) catch return error.OutOfMemory;
        }
        class_obj.ivars.put(allocator, db_columns_key, .{ .array = list }) catch return error.OutOfMemory;
        break :blk list;
    };
    const columns = allocator.alloc(DbColumn, cache.items.len) catch return error.OutOfMemory;
    for (cache.items, columns) |entry, *column| {
        const t = entry.array.items;
        column.* = .{ .name = t[0].string, .boolean = t[1].boolean, .default = t[2] };
    }
    return columns;
}

/// A column's literal `DEFAULT` (`0`, `1.5`, `'text'`, `TRUE`) as a value;
/// nil for `NULL` or an expression the database evaluates itself.
fn dbParseDefault(sql: Value, boolean: bool, allocator: std.mem.Allocator) Value {
    const text = if (sql == .string) std.mem.trim(u8, sql.string, " ") else return .{ .nil = {} };
    if (std.ascii.eqlIgnoreCase(text, "true")) return .{ .boolean = true };
    if (std.ascii.eqlIgnoreCase(text, "false")) return .{ .boolean = false };
    if (std.fmt.parseInt(i64, text, 10)) |i| {
        return if (boolean) .{ .boolean = i != 0 } else .{ .integer = i };
    } else |_| {}
    if (std.fmt.parseFloat(f64, text)) |f| return .{ .float = f } else |_| {}
    if (text.len >= 2 and text[0] == '\'' and text[text.len - 1] == '\'') {
        const inner = text[1 .. text.len - 1];
        const unescaped = std.mem.replaceOwned(u8, allocator, inner, "''", "'") catch return .{ .nil = {} };
        return .{ .string = unescaped };
    }
    return .{ .nil = {} };
}

fn dbFindColumn(columns: []const DbColumn, name: []const u8) ?DbColumn {
    for (columns) |c| if (std.mem.eql(u8, c.name, name)) return c;
    return null;
}

/// A value read from `column` as the program sees it: SQLite keeps
/// booleans as 0 and 1.
fn dbCast(column: ?DbColumn, val: Value) Value {
    const c = column orelse return val;
    if (c.boolean and val == .integer) return .{ .boolean = val.integer != 0 };
    return val;
}

/// The column a `where`/`order`/`pluck` key names: a Symbol or String.
fn dbColumnName(val: Value) EvalError![]const u8 {
    return switch (val) {
        .symbol, .string => |s| s,
        else => error.TypeMismatch,
    };
}

// --- records -----------------------------------------------------------------

fn dbAttributes(object: *value.Object, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!*value.Hash {
    if (object.ivars.get("fola_db_attributes")) |v| return v.hash;
    // `allocate`d without `new`: a blank new record.
    try dbInitNewRecord(object, env, allocator, writer);
    return object.ivars.get("fola_db_attributes").?.hash;
}

fn dbOriginal(object: *value.Object) *value.Hash {
    return object.ivars.get("fola_db_original").?.hash;
}

fn dbIsNew(object: *value.Object) bool {
    return (object.ivars.get("fola_db_new") orelse return true).boolean;
}

fn dbIsDestroyed(object: *value.Object) bool {
    return (object.ivars.get("fola_db_destroyed") orelse return false).boolean;
}

/// Mark `object`'s current attributes as what the database holds.
fn dbMarkClean(object: *value.Object, attributes: *value.Hash, allocator: std.mem.Allocator) EvalError!void {
    try specialIvar(object, allocator, "fola_db_attributes", .{ .hash = attributes });
    try specialIvar(object, allocator, "fola_db_original", .{ .hash = hash.copy(allocator, attributes) catch |err| return mapHashError(err) });
    try specialIvar(object, allocator, "fola_db_new", .{ .boolean = false });
}

fn dbInitNewRecord(object: *value.Object, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    const attributes = hash.create(allocator) catch return error.OutOfMemory;
    for (try dbColumns(object.class, env, allocator, writer)) |c| try webSet(attributes, allocator, c.name, c.default);
    try specialIvar(object, allocator, "fola_db_attributes", .{ .hash = attributes });
    try specialIvar(object, allocator, "fola_db_original", .{ .hash = hash.copy(allocator, attributes) catch |err| return mapHashError(err) });
    try specialIvar(object, allocator, "fola_db_new", .{ .boolean = true });
    try specialIvar(object, allocator, "fola_db_destroyed", .{ .boolean = false });
    try specialIvar(object, allocator, "fola_db_previous", .{ .hash = hash.create(allocator) catch return error.OutOfMemory });
}

/// A persisted record of `class_obj` from a row of `SELECT *`.
fn dbInstantiate(class_obj: *value.Class, row: *value.Hash, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const columns = try dbColumns(class_obj, env, allocator, writer);
    var it = row.entries.iterator();
    while (it.next()) |entry| {
        const key = hash.decodeKey(entry.key_ptr.*);
        if (key == .string) entry.value_ptr.* = dbCast(dbFindColumn(columns, key.string), entry.value_ptr.*);
    }
    const object = try allocateInstance(class_obj, env, allocator);
    try dbMarkClean(object, row, allocator);
    try specialIvar(object, allocator, "fola_db_destroyed", .{ .boolean = false });
    try specialIvar(object, allocator, "fola_db_previous", .{ .hash = hash.create(allocator) catch return error.OutOfMemory });
    return .{ .object = object };
}

/// `Model.new(attributes = {}) { |record| ... }`
fn dbNewRecord(class_obj: *value.Class, attrs: ?Value, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!*value.Object {
    const object = try allocateInstance(class_obj, env, allocator);
    try dbInitNewRecord(object, env, allocator, writer);
    if (attrs) |a| try dbAssign(object, a, env, allocator, writer);
    if (block) |b| _ = try invokeClosureValues(b, &.{.{ .object = object }}, allocator, writer);
    return object;
}

/// Write each `name => value` of `attrs` through the model's `name=`
/// method when it defines one, else to the column `name`.
fn dbAssign(object: *value.Object, attrs: Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    const table = switch (attrs) {
        .hash => |t| t,
        .nil => return,
        else => return error.TypeMismatch,
    };
    var it = table.entries.iterator();
    while (it.next()) |entry| {
        const name = try dbColumnName(hash.decodeKey(entry.key_ptr.*));
        const setter = std.mem.concat(allocator, u8, &.{ name, "=" }) catch return error.OutOfMemory;
        if (findMethod(object.class, setter)) |func| {
            _ = try invokeFunctionValues(func, &.{entry.value_ptr.*}, null, .{ .object = object }, env, allocator, writer);
        } else try dbWriteAttribute(object, name, entry.value_ptr.*, env, allocator, writer);
    }
}

fn dbWriteAttribute(object: *value.Object, name: []const u8, val: Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    const attributes = try dbAttributes(object, env, allocator, writer);
    if ((try webGet(attributes, allocator, name)) == null)
        return dbError(env, allocator, "Fola::DB::UnknownAttributeError", "unknown attribute '{s}' for {s}", .{ name, object.class.name });
    if (dbIsDestroyed(object)) return dbError(env, allocator, "Fola::DB::Error", "can't modify a destroyed {s}", .{object.class.name});
    try webSet(attributes, allocator, name, dbCast(dbFindColumn(try dbColumns(object.class, env, allocator, writer), name), val));
}

fn dbReadAttribute(object: *value.Object, name: []const u8, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const attributes = try dbAttributes(object, env, allocator, writer);
    return (try webGet(attributes, allocator, name)) orelse
        dbError(env, allocator, "Fola::DB::UnknownAttributeError", "unknown attribute '{s}' for {s}", .{ name, object.class.name });
}

/// The names of the attributes that differ from what was loaded or saved.
fn dbChangedNames(object: *value.Object, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError![]const []const u8 {
    const attributes = try dbAttributes(object, env, allocator, writer);
    const original = dbOriginal(object);
    var names: std.ArrayList([]const u8) = .empty;
    var it = attributes.entries.iterator();
    while (it.next()) |entry| {
        const key = hash.decodeKey(entry.key_ptr.*);
        const before = (try webGet(original, allocator, key.string)) orelse Value{ .nil = {} };
        if (!before.equals(entry.value_ptr.*)) names.append(allocator, key.string) catch return error.OutOfMemory;
    }
    return names.toOwnedSlice(allocator) catch error.OutOfMemory;
}

/// `{"name" => [before, after], ...}` for `names`.
fn dbChangesHash(object: *value.Object, names: []const []const u8, allocator: std.mem.Allocator) EvalError!*value.Hash {
    const attributes = object.ivars.get("fola_db_attributes").?.hash;
    const original = dbOriginal(object);
    const out = hash.create(allocator) catch return error.OutOfMemory;
    for (names) |name| {
        const pair = array.create(allocator) catch return error.OutOfMemory;
        pair.append(allocator, (try webGet(original, allocator, name)) orelse .{ .nil = {} }) catch return error.OutOfMemory;
        pair.append(allocator, (try webGet(attributes, allocator, name)) orelse .{ .nil = {} }) catch return error.OutOfMemory;
        try webSet(out, allocator, name, .{ .array = pair });
    }
    return out;
}

/// The primary key `where` for a persisted record, by the key it was
/// loaded with (so changing the key itself still updates the right row).
fn dbRecordKey(object: *value.Object, env: *Environment, allocator: std.mem.Allocator) EvalError!struct { where: []const u8, bind: Value } {
    const pk = dbPrimaryKey(object.class, env);
    const where = orm.condition(allocator, pk, .equal, false) catch return error.OutOfMemory;
    return .{ .where = where, .bind = (try webGet(dbOriginal(object), allocator, pk)) orelse .{ .nil = {} } };
}

/// `save`: insert a new record or update a persisted one's changed
/// columns, then refresh it from the database.
fn dbSave(object: *value.Object, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    if (dbIsDestroyed(object)) return dbError(env, allocator, "Fola::DB::Error", "can't save a destroyed {s}", .{object.class.name});
    const class_obj = object.class;
    const table = try dbTableName(class_obj, env, allocator);
    const attributes = try dbAttributes(object, env, allocator, writer);
    const names = try dbChangedNames(object, env, allocator, writer);
    const binds = allocator.alloc(Value, names.len + 1) catch return error.OutOfMemory;
    for (names, 0..) |name, i| binds[i] = (try webGet(attributes, allocator, name)).?;
    const previous = try dbChangesHash(object, names, allocator);

    const row = if (dbIsNew(object)) blk: {
        // Only the columns set, so the table's defaults fill the rest.
        const sql = orm.insert(allocator, table, names) catch return error.OutOfMemory;
        _ = try dbExec(sql, binds[0..names.len], env, allocator, writer);
        const rowid = try dbLastInsertRowId(env, allocator);
        const select = std.fmt.allocPrint(allocator, "SELECT * FROM {s} WHERE rowid = ?", .{orm.quoteIdent(allocator, table) catch return error.OutOfMemory}) catch return error.OutOfMemory;
        const rows = try dbQuery(select, &.{.{ .integer = rowid }}, env, allocator, writer);
        break :blk if (rows.items.len > 0) rows.items[0].hash else attributes;
    } else blk: {
        if (names.len == 0) break :blk attributes;
        const key = try dbRecordKey(object, env, allocator);
        binds[names.len] = key.bind;
        const sql = orm.update(allocator, table, names, &.{key.where}) catch return error.OutOfMemory;
        _ = try dbExec(sql, binds, env, allocator, writer);
        break :blk hash.copy(allocator, attributes) catch |err| return mapHashError(err);
    };
    const fresh = (try dbInstantiate(class_obj, row, env, allocator, writer)).object;
    try dbMarkClean(object, fresh.ivars.get("fola_db_attributes").?.hash, allocator);
    try specialIvar(object, allocator, "fola_db_previous", .{ .hash = previous });
}

fn dbDestroy(object: *value.Object, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    if (!dbIsNew(object) and !dbIsDestroyed(object)) {
        const key = try dbRecordKey(object, env, allocator);
        const sql = orm.delete(allocator, try dbTableName(object.class, env, allocator), &.{key.where}) catch return error.OutOfMemory;
        _ = try dbExec(sql, &.{key.bind}, env, allocator, writer);
    }
    try specialIvar(object, allocator, "fola_db_destroyed", .{ .boolean = true });
}

fn dbReload(object: *value.Object, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!void {
    if (dbIsNew(object)) return dbError(env, allocator, "Fola::DB::RecordNotFound", "can't reload a new {s}", .{object.class.name});
    const key = try dbRecordKey(object, env, allocator);
    const sql = orm.select(allocator, .{ .table = try dbTableName(object.class, env, allocator), .wheres = &.{key.where}, .limit = 1 }, .all) catch return error.OutOfMemory;
    const rows = try dbQuery(sql, &.{key.bind}, env, allocator, writer);
    if (rows.items.len == 0) return dbNotFound(object.class, key.bind, env, allocator);
    const fresh = (try dbInstantiate(object.class, rows.items[0].hash, env, allocator, writer)).object;
    try dbMarkClean(object, fresh.ivars.get("fola_db_attributes").?.hash, allocator);
}

fn dbNotFound(class_obj: *value.Class, id: Value, env: *Environment, allocator: std.mem.Allocator) EvalError {
    var out: std.Io.Writer.Allocating = .init(allocator);
    writeInspectValue(&out.writer, id, allocator) catch return error.OutOfMemory;
    return dbError(env, allocator, "Fola::DB::RecordNotFound", "Couldn't find {s} with '{s}'={s}", .{ class_obj.name, dbPrimaryKey(class_obj, env), out.written() });
}

/// `inspect` for a record (`#<User id: 1, name: "ada">`) or a relation
/// (`#<Fola::DB::Relation SELECT ...>`); `null` for any other object.
fn dbInspect(object: *value.Object, allocator: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    if (object.ivars.get("fola_db_attributes")) |attrs| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        const w = &out.writer;
        w.print("#<{s}", .{object.class.name}) catch return error.OutOfMemory;
        var it = attrs.hash.entries.iterator();
        var first = true;
        while (it.next()) |entry| {
            w.writeAll(if (first) " " else ", ") catch return error.OutOfMemory;
            first = false;
            w.print("{s}: ", .{hash.decodeKey(entry.key_ptr.*).string}) catch return error.OutOfMemory;
            writeInspectValue(w, entry.value_ptr.*, allocator) catch return error.OutOfMemory;
        }
        w.writeAll(">") catch return error.OutOfMemory;
        return out.written();
    }
    if (object.class.is_builtin and std.mem.eql(u8, object.class.name, "Fola::DB::Relation")) {
        const table = (object.ivars.get("table") orelse return null).string;
        const sql = try orm.select(allocator, try dbRelationQuery(object, table, allocator), .all);
        return try std.fmt.allocPrint(allocator, "#<Fola::DB::Relation {s}>", .{sql});
    }
    return null;
}

// --- relations ---------------------------------------------------------------

fn dbStrings(list: *value.Array, allocator: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
    const out = try allocator.alloc([]const u8, list.items.len);
    for (list.items, out) |item, *s| s.* = item.string;
    return out;
}

fn dbRelationQuery(relation: *value.Object, table: []const u8, allocator: std.mem.Allocator) error{OutOfMemory}!orm.Query {
    const limit = relation.ivars.get("limit").?;
    const offset = relation.ivars.get("offset").?;
    return .{
        .table = table,
        .wheres = try dbStrings(relation.ivars.get("wheres").?.array, allocator),
        .orders = try dbStrings(relation.ivars.get("orders").?.array, allocator),
        .limit = if (limit == .integer) limit.integer else null,
        .offset = if (offset == .integer) offset.integer else null,
    };
}

/// A relation over all of `class_obj`'s rows.
fn dbAll(class_obj: *value.Class, env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Object {
    const relation = try specialObject(env.root(), allocator, "Fola::DB::Relation");
    try specialIvar(relation, allocator, "model", .{ .class = class_obj });
    try specialIvar(relation, allocator, "table", .{ .string = try dbTableName(class_obj, env, allocator) });
    inline for (.{ "wheres", "binds", "orders" }) |key| try specialIvar(relation, allocator, key, .{ .array = array.create(allocator) catch return error.OutOfMemory });
    try specialIvar(relation, allocator, "scope", .{ .hash = hash.create(allocator) catch return error.OutOfMemory });
    try specialIvar(relation, allocator, "limit", .{ .nil = {} });
    try specialIvar(relation, allocator, "offset", .{ .nil = {} });
    return relation;
}

/// A copy of `relation` to refine; relations themselves never change.
fn dbSpawn(relation: *value.Object, env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Object {
    const copy = try specialObject(env.root(), allocator, "Fola::DB::Relation");
    var it = relation.ivars.iterator();
    while (it.next()) |entry| {
        const v = entry.value_ptr.*;
        const dup: Value = switch (v) {
            .array => |a| .{ .array = array.copy(allocator, a.items) catch return error.OutOfMemory },
            .hash => |h| .{ .hash = hash.copy(allocator, h) catch |err| return mapHashError(err) },
            else => v,
        };
        try specialIvar(copy, allocator, entry.key_ptr.*, dup);
    }
    return copy;
}

fn dbRelationModel(relation: *value.Object) *value.Class {
    return relation.ivars.get("model").?.class;
}

fn dbAddWhere(relation: *value.Object, sql: []const u8, binds: []const Value, allocator: std.mem.Allocator) EvalError!void {
    relation.ivars.get("wheres").?.array.append(allocator, .{ .string = sql }) catch return error.OutOfMemory;
    const list = relation.ivars.get("binds").?.array;
    for (binds) |b| list.append(allocator, b) catch return error.OutOfMemory;
}

/// `where(column: value, ...)`, `where("sql ?", *binds)`,
/// `where("sql :name", name: value)`, or `where(["sql ?", *binds])`, on a
/// copy of `relation`; `negate` (for `where.not(...)`) negates each
/// condition.
fn dbWhere(relation: *value.Object, args: []const Value, negate: bool, env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Object {
    // A bare `where` is there to chain `.not(...)` on.
    if (args.len == 0) return relation;
    const out = try dbSpawn(relation, env, allocator);
    if (args[0] == .array) {
        if (args.len != 1 or args[0].array.items.len == 0) return error.ArgumentError;
        try dbWhereSql(out, args[0].array.items[0], args[0].array.items[1..], negate, env, allocator);
        return out;
    }
    if (args[0] != .hash) {
        try dbWhereSql(out, args[0], args[1..], negate, env, allocator);
        return out;
    }
    if (args.len != 1) return error.ArgumentError;
    const scope = out.ivars.get("scope").?.hash;
    var it = args[0].hash.entries.iterator();
    while (it.next()) |entry| {
        const column = try dbColumnName(hash.decodeKey(entry.key_ptr.*));
        const val = entry.value_ptr.*;
        switch (val) {
            .nil => try dbAddWhere(out, orm.condition(allocator, column, .null, negate) catch return error.OutOfMemory, &.{}, allocator),
            .array => |list| try dbAddWhere(out, orm.condition(allocator, column, .{ .in = list.items.len }, negate) catch return error.OutOfMemory, list.items, allocator),
            .object => |o| if (o.native_range) |r| {
                const cond: orm.Condition = .{ .range = .{ .has_end = r.end != null, .exclusive = !r.inclusive } };
                const sql = orm.condition(allocator, column, cond, negate) catch return error.OutOfMemory;
                if (r.end) |end| {
                    try dbAddWhere(out, sql, &.{ .{ .integer = r.start }, .{ .integer = end } }, allocator);
                } else try dbAddWhere(out, sql, &.{.{ .integer = r.start }}, allocator);
            } else if (isDbModelClass(env, o.class)) {
                // A record stands for its primary key.
                const attrs = o.ivars.get("fola_db_attributes") orelse return dbError(env, allocator, "Fola::DB::Error", "{s} has no attributes", .{o.class.name});
                const key = (try webGet(attrs.hash, allocator, dbPrimaryKey(o.class, env))) orelse Value{ .nil = {} };
                try dbAddWhere(out, orm.condition(allocator, column, .equal, negate) catch return error.OutOfMemory, &.{key}, allocator);
            } else return dbError(env, allocator, "TypeError", "can't compare {s} to a {s}", .{ column, o.class.name }),
            else => {
                try dbAddWhere(out, orm.condition(allocator, column, .equal, negate) catch return error.OutOfMemory, &.{val}, allocator);
                if (!negate) try webSet(scope, allocator, column, val);
            },
        }
    }
    return out;
}

fn dbWhereSql(relation: *value.Object, sql_value: Value, binds: []const Value, negate: bool, env: *Environment, allocator: std.mem.Allocator) EvalError!void {
    const sql = try stringArg(sql_value);
    var fragment: []const u8 = sql;
    var values: []const Value = binds;
    if (binds.len == 1 and binds[0] == .hash) {
        // Named binds: `:name` takes `name: value`.
        const named = orm.rewriteNamed(allocator, sql) catch return error.OutOfMemory;
        const list = allocator.alloc(Value, named.names.len) catch return error.OutOfMemory;
        for (named.names, list) |name, *slot| {
            slot.* = (try jsonOption(binds[0].hash, allocator, name)) orelse (try webGet(binds[0].hash, allocator, name)) orelse
                return dbError(env, allocator, "ArgumentError", "missing value for :{s} in: {s}", .{ name, sql });
        }
        fragment = named.sql;
        values = list;
    } else {
        const expected = orm.countPlaceholders(sql);
        if (expected != binds.len) return dbError(env, allocator, "ArgumentError", "wrong number of bind variables ({d} for {d}) in: {s}", .{ binds.len, expected, sql });
    }
    // An Array bound to one `?` binds each of its elements.
    var flat: std.ArrayList(Value) = .empty;
    const counts = allocator.alloc(usize, values.len) catch return error.OutOfMemory;
    var expand = false;
    for (values, counts) |v, *count| {
        if (v == .array) {
            expand = true;
            count.* = v.array.items.len;
            flat.appendSlice(allocator, v.array.items) catch return error.OutOfMemory;
        } else {
            count.* = 1;
            flat.append(allocator, v) catch return error.OutOfMemory;
        }
    }
    if (expand) fragment = orm.expandPlaceholders(allocator, fragment, counts) catch return error.OutOfMemory;
    if (negate) fragment = std.fmt.allocPrint(allocator, "NOT ({s})", .{fragment}) catch return error.OutOfMemory;
    try dbAddWhere(relation, fragment, flat.items, allocator);
}

/// `order(:name)`, `order(name: :desc)`, `order("name DESC")`, or several.
fn dbOrder(relation: *value.Object, args: []const Value, replace: bool, env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Object {
    const out = try dbSpawn(relation, env, allocator);
    const orders = out.ivars.get("orders").?.array;
    if (replace) orders.items.len = 0;
    for (args) |arg| switch (arg) {
        .symbol => |s| orders.append(allocator, .{ .string = orm.orderTerm(allocator, s, false) catch return error.OutOfMemory }) catch return error.OutOfMemory,
        .string => |s| orders.append(allocator, .{ .string = s }) catch return error.OutOfMemory,
        .hash => |table| {
            var it = table.entries.iterator();
            while (it.next()) |entry| {
                const column = try dbColumnName(hash.decodeKey(entry.key_ptr.*));
                const dir = try dbColumnName(entry.value_ptr.*);
                const desc = if (std.ascii.eqlIgnoreCase(dir, "desc")) true else if (std.ascii.eqlIgnoreCase(dir, "asc")) false else return dbError(env, allocator, "ArgumentError", "direction \"{s}\" is invalid; use :asc or :desc", .{dir});
                orders.append(allocator, .{ .string = orm.orderTerm(allocator, column, desc) catch return error.OutOfMemory }) catch return error.OutOfMemory;
            }
        },
        else => return error.TypeMismatch,
    };
    return out;
}

/// `limit(n)`/`offset(n)`: a non-negative Integer, or nil for none.
fn dbSlice(relation: *value.Object, key: []const u8, arg: Value, env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Object {
    switch (arg) {
        .nil => {},
        .integer => |i| if (i < 0) return dbError(env, allocator, "ArgumentError", "negative {s}: {d}", .{ key, i }),
        else => return error.TypeMismatch,
    }
    const out = try dbSpawn(relation, env, allocator);
    try specialIvar(out, allocator, key, arg);
    return out;
}

fn dbRelationSql(relation: *value.Object, projection: orm.Projection, allocator: std.mem.Allocator) EvalError![]const u8 {
    const table = relation.ivars.get("table").?.string;
    return orm.select(allocator, dbRelationQuery(relation, table, allocator) catch return error.OutOfMemory, projection) catch error.OutOfMemory;
}

fn dbBinds(relation: *value.Object) []const Value {
    return relation.ivars.get("binds").?.array.items;
}

/// Run `relation` and build a record from each row.
fn dbRecords(relation: *value.Object, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!*value.Array {
    const rows = try dbQuery(try dbRelationSql(relation, .all, allocator), dbBinds(relation), env, allocator, writer);
    const model = dbRelationModel(relation);
    for (rows.items) |*row| row.* = try dbInstantiate(model, row.hash, env, allocator, writer);
    return rows;
}

fn dbCount(relation: *value.Object, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    return dbScalar(try dbRelationSql(relation, .count, allocator), dbBinds(relation), env, allocator, writer);
}

fn dbExists(relation: *value.Object, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!bool {
    const one = try dbSlice(relation, "limit", .{ .integer = 1 }, env, allocator);
    const rows = try dbQuery(try dbRelationSql(one, .one, allocator), dbBinds(one), env, allocator, writer);
    return rows.items.len > 0;
}

/// `relation` ordered by the primary key when it has no order of its own.
fn dbOrderedByKey(relation: *value.Object, descending: bool, env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Object {
    const out = try dbSpawn(relation, env, allocator);
    const orders = out.ivars.get("orders").?.array;
    if (orders.items.len == 0) {
        const pk = dbPrimaryKey(dbRelationModel(relation), env);
        orders.append(allocator, .{ .string = orm.orderTerm(allocator, pk, descending) catch return error.OutOfMemory }) catch return error.OutOfMemory;
    }
    return out;
}

/// `first`/`first(n)`/`last`/`last(n)`.
fn dbFirstLast(relation: *value.Object, args: []const Value, last: bool, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    try expectArity(args, 0, 1);
    const n: i64 = if (args.len == 1) try expectInteger(args[0]) else 1;
    if (n < 0) return dbError(env, allocator, "ArgumentError", "negative array size", .{});
    var records: *value.Array = undefined;
    const has_order = relation.ivars.get("orders").?.array.items.len > 0;
    const sliced = relation.ivars.get("limit").? != .nil or relation.ivars.get("offset").? != .nil;
    if (!last) {
        const ordered = try dbOrderedByKey(relation, false, env, allocator);
        records = if (sliced) try dbRecords(ordered, env, allocator, writer) else try dbRecords(try dbSlice(ordered, "limit", .{ .integer = n }, env, allocator), env, allocator, writer);
        if (records.items.len > n) records.items.len = @intCast(n);
    } else if (!has_order and !sliced) {
        // Newest by key first, then back in key order.
        const ordered = try dbOrderedByKey(relation, true, env, allocator);
        records = try dbRecords(try dbSlice(ordered, "limit", .{ .integer = n }, env, allocator), env, allocator, writer);
        std.mem.reverse(Value, records.items);
    } else {
        records = try dbRecords(relation, env, allocator, writer);
        const keep: usize = @min(records.items.len, @as(usize, @intCast(n)));
        const tail = array.copy(allocator, records.items[records.items.len - keep ..]) catch return error.OutOfMemory;
        records = tail;
    }
    if (args.len == 1) return .{ .array = records };
    return if (records.items.len > 0) records.items[0] else .{ .nil = {} };
}

/// `find(id)`, `find(id, ...)`, or `find([id, ...])`; a missing record
/// raises `Fola::DB::RecordNotFound`.
fn dbFind(relation: *value.Object, args: []const Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (args.len == 0) return dbError(env, allocator, "Fola::DB::RecordNotFound", "Couldn't find {s} without an ID", .{dbRelationModel(relation).name});
    const model = dbRelationModel(relation);
    const pk = dbPrimaryKey(model, env);
    const many = args.len > 1 or args[0] == .array;
    if (!many) {
        const scoped = try dbSlice(try dbWhereColumn(relation, pk, args[0], env, allocator), "limit", .{ .integer = 1 }, env, allocator);
        const records = try dbRecords(scoped, env, allocator, writer);
        if (records.items.len == 0) return dbNotFound(model, args[0], env, allocator);
        return records.items[0];
    }
    const ids = if (args[0] == .array) args[0].array.items else args;
    const list = array.copy(allocator, ids) catch return error.OutOfMemory;
    const records = try dbRecords(try dbWhereColumn(relation, pk, .{ .array = list }, env, allocator), env, allocator, writer);
    // In the order asked for, each id once per mention.
    const out = array.create(allocator) catch return error.OutOfMemory;
    for (ids) |id| {
        for (records.items) |rec| {
            const key = (try webGet(rec.object.ivars.get("fola_db_attributes").?.hash, allocator, pk)) orelse continue;
            if (key.equals(id)) {
                out.append(allocator, rec) catch return error.OutOfMemory;
                break;
            }
        }
    }
    if (out.items.len != ids.len) {
        var text: std.Io.Writer.Allocating = .init(allocator);
        for (ids, 0..) |id, i| {
            if (i > 0) text.writer.writeAll(", ") catch return error.OutOfMemory;
            writeInspectValue(&text.writer, id, allocator) catch return error.OutOfMemory;
        }
        return dbError(env, allocator, "Fola::DB::RecordNotFound", "Couldn't find all {s} records with '{s}': ({s}) (found {d} of {d})", .{ model.name, pk, text.written(), out.items.len, ids.len });
    }
    return .{ .array = out };
}

fn dbWhereColumn(relation: *value.Object, column: []const u8, val: Value, env: *Environment, allocator: std.mem.Allocator) EvalError!*value.Object {
    const table = hash.create(allocator) catch return error.OutOfMemory;
    try webSet(table, allocator, column, val);
    return dbWhere(relation, &.{.{ .hash = table }}, false, env, allocator);
}

/// `pluck(:col)` (a flat Array) or `pluck(:a, :b)` (an Array per row).
fn dbPluck(relation: *value.Object, args: []const Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    if (args.len == 0) return error.ArgumentError;
    const names = allocator.alloc([]const u8, args.len) catch return error.OutOfMemory;
    for (args, names) |a, *name| name.* = try dbColumnName(a);
    const columns = try dbColumns(dbRelationModel(relation), env, allocator, writer);
    const rows = try dbQuery(try dbRelationSql(relation, .{ .columns = names }, allocator), dbBinds(relation), env, allocator, writer);
    const out = array.create(allocator) catch return error.OutOfMemory;
    for (rows.items) |row| {
        const cells = row.hash.entries.values();
        if (names.len == 1) {
            out.append(allocator, dbCast(dbFindColumn(columns, names[0]), cells[0])) catch return error.OutOfMemory;
            continue;
        }
        const tuple = array.create(allocator) catch return error.OutOfMemory;
        for (cells, names) |cell, name| tuple.append(allocator, dbCast(dbFindColumn(columns, name), cell)) catch return error.OutOfMemory;
        out.append(allocator, .{ .array = tuple }) catch return error.OutOfMemory;
    }
    return .{ .array = out };
}

/// The `WHERE` that picks out `relation`'s rows for an `UPDATE`/`DELETE`:
/// its own conditions, or, when it's limited or offset (which those
/// statements can't be), its primary keys by subquery.
fn dbWriteScope(relation: *value.Object, env: *Environment, allocator: std.mem.Allocator) EvalError!struct { wheres: []const []const u8, binds: []const Value } {
    const sliced = relation.ivars.get("limit").? != .nil or relation.ivars.get("offset").? != .nil;
    if (!sliced) return .{ .wheres = dbStrings(relation.ivars.get("wheres").?.array, allocator) catch return error.OutOfMemory, .binds = dbBinds(relation) };
    const pk = dbPrimaryKey(dbRelationModel(relation), env);
    const sub = try dbRelationSql(relation, .{ .column = pk }, allocator);
    const where = std.fmt.allocPrint(allocator, "{s} IN ({s})", .{ orm.quoteIdent(allocator, pk) catch return error.OutOfMemory, sub }) catch return error.OutOfMemory;
    const wheres = allocator.alloc([]const u8, 1) catch return error.OutOfMemory;
    wheres[0] = where;
    return .{ .wheres = wheres, .binds = dbBinds(relation) };
}

/// `update_all(column: value, ...)` or `update_all("sql", *binds)`.
fn dbUpdateAll(relation: *value.Object, args: []const Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    try expectArity(args, 1, null);
    const table = relation.ivars.get("table").?.string;
    const scope = try dbWriteScope(relation, env, allocator);
    var set_sql: []const u8 = undefined;
    var set_binds: std.ArrayList(Value) = .empty;
    if (args[0] == .hash) {
        if (args.len != 1) return error.ArgumentError;
        var names: std.ArrayList([]const u8) = .empty;
        var it = args[0].hash.entries.iterator();
        while (it.next()) |entry| {
            names.append(allocator, try dbColumnName(hash.decodeKey(entry.key_ptr.*))) catch return error.OutOfMemory;
            set_binds.append(allocator, entry.value_ptr.*) catch return error.OutOfMemory;
        }
        if (names.items.len == 0) return .{ .integer = 0 };
        const full = orm.update(allocator, table, names.items, scope.wheres) catch return error.OutOfMemory;
        set_sql = full;
    } else {
        const fragment = try stringArg(args[0]);
        if (orm.countPlaceholders(fragment) != args.len - 1) return dbError(env, allocator, "ArgumentError", "wrong number of bind variables ({d} for {d}) in: {s}", .{ args.len - 1, orm.countPlaceholders(fragment), fragment });
        set_binds.appendSlice(allocator, args[1..]) catch return error.OutOfMemory;
        var out: std.ArrayList(u8) = .empty;
        out.print(allocator, "UPDATE {s} SET {s}", .{ orm.quoteIdent(allocator, table) catch return error.OutOfMemory, fragment }) catch return error.OutOfMemory;
        for (scope.wheres, 0..) |w, i| out.print(allocator, "{s}({s})", .{ if (i == 0) " WHERE " else " AND ", w }) catch return error.OutOfMemory;
        set_sql = out.items;
    }
    set_binds.appendSlice(allocator, scope.binds) catch return error.OutOfMemory;
    return .{ .integer = try dbExec(set_sql, set_binds.items, env, allocator, writer) };
}

fn dbDeleteAll(relation: *value.Object, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const scope = try dbWriteScope(relation, env, allocator);
    const sql = orm.delete(allocator, relation.ivars.get("table").?.string, scope.wheres) catch return error.OutOfMemory;
    return .{ .integer = try dbExec(sql, scope.binds, env, allocator, writer) };
}

/// The attributes a record built from `relation` starts with: the
/// `column: value` pairs it was filtered by, then `attrs`.
fn dbScopedAttributes(relation: *value.Object, attrs: ?Value, allocator: std.mem.Allocator) EvalError!Value {
    const merged = hash.copy(allocator, relation.ivars.get("scope").?.hash) catch |err| return mapHashError(err);
    if (attrs) |a| switch (a) {
        .hash => |t| {
            var it = t.entries.iterator();
            while (it.next()) |entry| try webSet(merged, allocator, try dbColumnName(hash.decodeKey(entry.key_ptr.*)), entry.value_ptr.*);
        },
        .nil => {},
        else => return error.TypeMismatch,
    };
    return .{ .hash = merged };
}

const DbRelationMethod = enum {
    all,
    where,
    not,
    order,
    reorder,
    limit,
    offset,
    to_a,
    to_ary,
    load,
    records,
    each,
    first,
    last,
    take,
    count,
    size,
    length,
    @"empty?",
    @"any?",
    @"exists?",
    find,
    find_by,
    @"find_by!",
    pluck,
    ids,
    update_all,
    delete_all,
    destroy_all,
    new,
    build,
    create,
    @"create!",
    to_sql,
    inspect,
    to_s,
    model,
};

fn evalDbRelationMethod(relation: *value.Object, method: DbRelationMethod, args: []const Value, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    switch (method) {
        .all => {
            try expectArity(args, 0, 0);
            return .{ .object = relation };
        },
        .where => return .{ .object = try dbWhere(relation, args, false, env, allocator) },
        .not => return .{ .object = try dbWhere(relation, args, true, env, allocator) },
        .order => return .{ .object = try dbOrder(relation, args, false, env, allocator) },
        .reorder => return .{ .object = try dbOrder(relation, args, true, env, allocator) },
        .limit, .offset => {
            try expectArity(args, 1, 1);
            return .{ .object = try dbSlice(relation, @tagName(method), args[0], env, allocator) };
        },
        .to_a, .to_ary, .load, .records => {
            try expectArity(args, 0, 0);
            return .{ .array = try dbRecords(relation, env, allocator, writer) };
        },
        .each => {
            try expectArity(args, 0, 0);
            const records = try dbRecords(relation, env, allocator, writer);
            const b = block orelse return .{ .array = records };
            for (records.items) |rec| _ = try invokeClosureValues(b, &.{rec}, allocator, writer);
            return .{ .array = records };
        },
        .first => return dbFirstLast(relation, args, false, env, allocator, writer),
        .last => return dbFirstLast(relation, args, true, env, allocator, writer),
        .take => {
            // Like `first`, without imposing an order.
            try expectArity(args, 0, 1);
            const n: i64 = if (args.len == 1) try expectInteger(args[0]) else 1;
            const sliced = relation.ivars.get("limit").? != .nil;
            const records = try dbRecords(if (sliced) relation else try dbSlice(relation, "limit", .{ .integer = n }, env, allocator), env, allocator, writer);
            if (records.items.len > n) records.items.len = @intCast(@max(n, 0));
            if (args.len == 1) return .{ .array = records };
            return if (records.items.len > 0) records.items[0] else .{ .nil = {} };
        },
        .count, .size, .length => {
            try expectArity(args, 0, 0);
            return dbCount(relation, env, allocator, writer);
        },
        .@"empty?" => {
            try expectArity(args, 0, 0);
            return .{ .boolean = !try dbExists(relation, env, allocator, writer) };
        },
        .@"any?", .@"exists?" => {
            // `exists?(conditions)` checks the narrower relation.
            const scoped = if (args.len > 0) try dbWhere(relation, args, false, env, allocator) else relation;
            return .{ .boolean = try dbExists(scoped, env, allocator, writer) };
        },
        .find => return dbFind(relation, args, env, allocator, writer),
        .find_by, .@"find_by!" => {
            const records = try dbRecords(try dbSlice(try dbWhere(relation, args, false, env, allocator), "limit", .{ .integer = 1 }, env, allocator), env, allocator, writer);
            if (records.items.len > 0) return records.items[0];
            if (method == .find_by) return .{ .nil = {} };
            return dbError(env, allocator, "Fola::DB::RecordNotFound", "Couldn't find {s}", .{dbRelationModel(relation).name});
        },
        .pluck => return dbPluck(relation, args, env, allocator, writer),
        .ids => {
            try expectArity(args, 0, 0);
            return dbPluck(relation, &.{.{ .string = dbPrimaryKey(dbRelationModel(relation), env) }}, env, allocator, writer);
        },
        .update_all => return dbUpdateAll(relation, args, env, allocator, writer),
        .delete_all => {
            try expectArity(args, 0, 0);
            return dbDeleteAll(relation, env, allocator, writer);
        },
        .destroy_all => {
            try expectArity(args, 0, 0);
            const records = try dbRecords(relation, env, allocator, writer);
            for (records.items) |rec| try dbDestroy(rec.object, env, allocator, writer);
            return .{ .array = records };
        },
        .new, .build, .create, .@"create!" => {
            try expectArity(args, 0, 1);
            const attrs = try dbScopedAttributes(relation, if (args.len == 1) args[0] else null, allocator);
            const record = try dbNewRecord(dbRelationModel(relation), attrs, block, env, allocator, writer);
            if (method == .create or method == .@"create!") try dbSave(record, env, allocator, writer);
            return .{ .object = record };
        },
        .to_sql => {
            try expectArity(args, 0, 0);
            return .{ .string = try dbRelationSql(relation, .all, allocator) };
        },
        .inspect, .to_s => {
            try expectArity(args, 0, 0);
            return .{ .string = (try dbInspect(relation, allocator)).? };
        },
        .model => {
            try expectArity(args, 0, 0);
            return .{ .class = dbRelationModel(relation) };
        },
    }
}

// --- dispatch ----------------------------------------------------------------

const DbModuleMethod = enum { connect, connection, @"connection=", @"connected?", disconnect, execute, transaction };

const DbModelClassMethod = enum {
    new,
    table_name,
    @"table_name=",
    primary_key,
    @"primary_key=",
    column_names,
    reset_column_information,
    connection,
    transaction,
};

/// `Fola.DB`, the `Fola::DB` module's methods and constants, and the class
/// methods of `Fola::DB::Model` subclasses; `null` for anything else.
fn evalDbClassCall(class_obj: *value.Class, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    const root = env.root();
    if (isBuiltinClass(env, class_obj, "Fola")) {
        if (n.args.len == 0 and std.mem.eql(u8, n.method, "DB")) return .{ .class = try getBuiltinClass(root, allocator, "Fola::DB") };
        return null;
    }
    if (isBuiltinClass(env, class_obj, "Fola::DB")) {
        if (n.args.len == 0) for (db_constants) |name| {
            if (std.mem.eql(u8, n.method, name["Fola::DB::".len..])) return .{ .class = try getBuiltinClass(root, allocator, name) };
        };
        const method = std.meta.stringToEnum(DbModuleMethod, n.method) orelse return null;
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        return try evalDbModuleMethod(class_obj, method, args, block, env, allocator, writer);
    }
    if (isBuiltinClass(env, class_obj, "Fola::DB::Model")) {
        if (std.meta.stringToEnum(DbRelationMethod, n.method) != null or std.meta.stringToEnum(DbModelClassMethod, n.method) != null)
            return dbError(env, allocator, "NotImplementedError", "Fola::DB::Model is an abstract class; subclass it to make a model", .{});
        return null;
    }
    if (!isDbModelClass(env, class_obj)) return null;
    if (std.meta.stringToEnum(DbModelClassMethod, n.method)) |method| {
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        switch (method) {
            .new => {
                try expectArity(args, 0, 1);
                return .{ .object = try dbNewRecord(class_obj, if (args.len == 1) args[0] else null, block, env, allocator, writer) };
            },
            .table_name => {
                try expectArity(args, 0, 0);
                return .{ .string = try dbTableName(class_obj, env, allocator) };
            },
            .@"table_name=", .@"primary_key=" => {
                try expectArity(args, 1, 1);
                const name = try dbColumnName(args[0]);
                class_obj.ivars.put(allocator, if (method == .@"table_name=") "fola_db_table" else "fola_db_primary_key", .{ .string = name }) catch return error.OutOfMemory;
                _ = class_obj.ivars.remove(db_columns_key);
                return args[0];
            },
            .primary_key => {
                try expectArity(args, 0, 0);
                return .{ .string = dbPrimaryKey(class_obj, env) };
            },
            .column_names => {
                try expectArity(args, 0, 0);
                const list = array.create(allocator) catch return error.OutOfMemory;
                for (try dbColumns(class_obj, env, allocator, writer)) |c| list.append(allocator, .{ .string = c.name }) catch return error.OutOfMemory;
                return .{ .array = list };
            },
            .reset_column_information => {
                try expectArity(args, 0, 0);
                _ = class_obj.ivars.remove(db_columns_key);
                return .{ .nil = {} };
            },
            .connection => {
                try expectArity(args, 0, 0);
                return .{ .object = try dbConnectionObject(env, allocator) };
            },
            .transaction => return try evalDbModuleMethod(try dbModule(env, allocator), .transaction, args, block, env, allocator, writer),
        }
    }
    // Everything else a relation answers starts from `all`.
    const method = std.meta.stringToEnum(DbRelationMethod, n.method) orelse return null;
    switch (method) {
        .inspect, .to_s, .model, .not => return null,
        else => {},
    }
    const args = try evalArguments(n.args, env, allocator, writer);
    defer allocator.free(args);
    return try evalDbRelationMethod(try dbAll(class_obj, env, allocator), method, args, block, env, allocator, writer);
}

fn evalDbModuleMethod(module: *value.Class, method: DbModuleMethod, args: []const Value, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    switch (method) {
        .connect, .@"connection=" => {
            // `connect(path, readonly: false)` opens a database;
            // `connection = db` adopts an open `SQLite3::Database`.
            const conn = if (method == .connect) try openSqliteDatabase(args, env, allocator) else blk: {
                try expectArity(args, 1, 1);
                if (args[0] != .object or !isBuiltinClass(env, args[0].object.class, "SQLite3::Database")) return error.TypeMismatch;
                break :blk args[0].object;
            };
            if (module.ivars.get("connection")) |old| {
                if (method == .connect and old == .object and old.object != conn) try closeSqliteDatabase(old.object, allocator);
            }
            module.ivars.put(allocator, "connection", .{ .object = conn }) catch return error.OutOfMemory;
            return .{ .object = conn };
        },
        .connection => {
            try expectArity(args, 0, 0);
            return .{ .object = try dbConnectionObject(env, allocator) };
        },
        .@"connected?" => {
            try expectArity(args, 0, 0);
            const conn = module.ivars.get("connection") orelse return .{ .boolean = false };
            return .{ .boolean = conn == .object and pointerIvar(sqlite.RawDb, conn.object, "handle") != null };
        },
        .disconnect => {
            try expectArity(args, 0, 0);
            if (module.ivars.get("connection")) |conn| if (conn == .object) try closeSqliteDatabase(conn.object, allocator);
            _ = module.ivars.remove("connection");
            return .{ .nil = {} };
        },
        .execute => {
            // `execute(sql, *binds)`: rows as Hashes.
            try expectArity(args, 1, null);
            const binds = if (args.len == 2 and args[1] == .array) args[1].array.items else args[1..];
            return .{ .array = try dbQuery(try stringArg(args[0]), binds, env, allocator, writer) };
        },
        .transaction => return try evalSqliteDatabaseMethod(try dbConnectionObject(env, allocator), .transaction, args, block, env, allocator, writer),
    }
}

const DbRecordMethod = enum {
    id,
    @"id=",
    attributes,
    @"attributes=",
    assign_attributes,
    attribute_names,
    @"has_attribute?",
    @"[]",
    @"[]=",
    read_attribute,
    write_attribute,
    save,
    @"save!",
    update,
    @"update!",
    destroy,
    delete,
    @"destroyed?",
    @"new_record?",
    @"persisted?",
    reload,
    @"changed?",
    changed,
    changes,
    previous_changes,
    restore_attributes,
    to_h,
    inspect,
    to_s,
    @"==",
    @"eql?",
};

/// An instance method of a model record or a `Fola::DB::Relation`; `null`
/// for any other object or method. Checked after the model's own methods.
fn evalDbObjectCall(object: *value.Object, n: *ast.CallNode, block: ?*value.Closure, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!?Value {
    if (isBuiltinClass(env, object.class, "Fola::DB::Relation")) {
        const method = std.meta.stringToEnum(DbRelationMethod, n.method) orelse {
            // Anything else is a question for the records.
            return try evalReceiverCall(.{ .array = try dbRecords(object, env, allocator, writer) }, n, env, allocator, writer);
        };
        if ((method == .@"any?" or method == .count) and block != null)
            return try evalReceiverCall(.{ .array = try dbRecords(object, env, allocator, writer) }, n, env, allocator, writer);
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        return try evalDbRelationMethod(object, method, args, block, env, allocator, writer);
    }
    if (!isDbModelClass(env, object.class)) return null;
    if (std.meta.stringToEnum(DbRecordMethod, n.method)) |method| {
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        return try evalDbRecordMethod(object, method, args, env, allocator, writer);
    }
    // Column readers and writers, `<col>_changed?`, and `<col>_was`.
    const attributes = try dbAttributes(object, env, allocator, writer);
    const name = n.method;
    if (std.mem.endsWith(u8, name, "=") and name.len > 1) {
        const column = name[0 .. name.len - 1];
        if ((try webGet(attributes, allocator, column)) == null) return null;
        const args = try evalArguments(n.args, env, allocator, writer);
        defer allocator.free(args);
        try expectArity(args, 1, 1);
        try dbWriteAttribute(object, column, args[0], env, allocator, writer);
        return args[0];
    }
    if ((try webGet(attributes, allocator, name))) |v| {
        if (n.args.len != 0) return error.ArgumentError;
        return v;
    }
    inline for (.{ "_changed?", "_was", "_change" }) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) {
            const column = name[0 .. name.len - suffix.len];
            if ((try webGet(attributes, allocator, column))) |current| {
                if (n.args.len != 0) return error.ArgumentError;
                const before = (try webGet(dbOriginal(object), allocator, column)) orelse Value{ .nil = {} };
                if (comptime std.mem.eql(u8, suffix, "_was")) return before;
                const changed = !before.equals(current);
                if (comptime std.mem.eql(u8, suffix, "_changed?")) return .{ .boolean = changed };
                if (!changed) return .{ .nil = {} };
                return .{ .array = array.copy(allocator, &.{ before, current }) catch return error.OutOfMemory };
            }
        }
    }
    return null;
}

fn evalDbRecordMethod(object: *value.Object, method: DbRecordMethod, args: []const Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!Value {
    const pk = dbPrimaryKey(object.class, env);
    switch (method) {
        .id => {
            try expectArity(args, 0, 0);
            return dbReadAttribute(object, pk, env, allocator, writer);
        },
        .@"id=" => {
            try expectArity(args, 1, 1);
            try dbWriteAttribute(object, pk, args[0], env, allocator, writer);
            return args[0];
        },
        .attributes, .to_h => {
            try expectArity(args, 0, 0);
            return .{ .hash = hash.copy(allocator, try dbAttributes(object, env, allocator, writer)) catch |err| return mapHashError(err) };
        },
        .@"attributes=", .assign_attributes => {
            try expectArity(args, 1, 1);
            try dbAssign(object, args[0], env, allocator, writer);
            return if (method == .assign_attributes) .{ .nil = {} } else args[0];
        },
        .attribute_names => {
            try expectArity(args, 0, 0);
            const list = array.create(allocator) catch return error.OutOfMemory;
            var it = (try dbAttributes(object, env, allocator, writer)).entries.iterator();
            while (it.next()) |entry| list.append(allocator, hash.decodeKey(entry.key_ptr.*)) catch return error.OutOfMemory;
            return .{ .array = list };
        },
        .@"has_attribute?" => {
            try expectArity(args, 1, 1);
            return .{ .boolean = (try webGet(try dbAttributes(object, env, allocator, writer), allocator, try dbColumnName(args[0]))) != null };
        },
        .@"[]", .read_attribute => {
            try expectArity(args, 1, 1);
            return dbReadAttribute(object, try dbColumnName(args[0]), env, allocator, writer);
        },
        .@"[]=", .write_attribute => {
            try expectArity(args, 2, 2);
            try dbWriteAttribute(object, try dbColumnName(args[0]), args[1], env, allocator, writer);
            return args[1];
        },
        .save, .@"save!" => {
            try expectArity(args, 0, 0);
            try dbSave(object, env, allocator, writer);
            return .{ .boolean = true };
        },
        .update, .@"update!" => {
            try expectArity(args, 1, 1);
            try dbAssign(object, args[0], env, allocator, writer);
            try dbSave(object, env, allocator, writer);
            return .{ .boolean = true };
        },
        .destroy, .delete => {
            try expectArity(args, 0, 0);
            try dbDestroy(object, env, allocator, writer);
            return .{ .object = object };
        },
        .@"destroyed?" => {
            try expectArity(args, 0, 0);
            return .{ .boolean = dbIsDestroyed(object) };
        },
        .@"new_record?" => {
            try expectArity(args, 0, 0);
            _ = try dbAttributes(object, env, allocator, writer);
            return .{ .boolean = dbIsNew(object) };
        },
        .@"persisted?" => {
            try expectArity(args, 0, 0);
            _ = try dbAttributes(object, env, allocator, writer);
            return .{ .boolean = !dbIsNew(object) and !dbIsDestroyed(object) };
        },
        .reload => {
            try expectArity(args, 0, 0);
            try dbReload(object, env, allocator, writer);
            return .{ .object = object };
        },
        .@"changed?" => {
            try expectArity(args, 0, 0);
            return .{ .boolean = (try dbChangedNames(object, env, allocator, writer)).len > 0 };
        },
        .changed => {
            try expectArity(args, 0, 0);
            const list = array.create(allocator) catch return error.OutOfMemory;
            for (try dbChangedNames(object, env, allocator, writer)) |name| list.append(allocator, .{ .string = name }) catch return error.OutOfMemory;
            return .{ .array = list };
        },
        .changes => {
            try expectArity(args, 0, 0);
            return .{ .hash = try dbChangesHash(object, try dbChangedNames(object, env, allocator, writer), allocator) };
        },
        .previous_changes => {
            try expectArity(args, 0, 0);
            _ = try dbAttributes(object, env, allocator, writer);
            return object.ivars.get("fola_db_previous").?;
        },
        .restore_attributes => {
            try expectArity(args, 0, 0);
            _ = try dbAttributes(object, env, allocator, writer);
            try specialIvar(object, allocator, "fola_db_attributes", .{ .hash = hash.copy(allocator, dbOriginal(object)) catch |err| return mapHashError(err) });
            return .{ .nil = {} };
        },
        .inspect, .to_s => {
            try expectArity(args, 0, 0);
            _ = try dbAttributes(object, env, allocator, writer);
            return .{ .string = (try dbInspect(object, allocator)).? };
        },
        .@"==", .@"eql?" => {
            try expectArity(args, 1, 1);
            return .{ .boolean = try dbSameRecord(object, args[0], env, allocator, writer) };
        },
    }
}

/// Record equality: the same object, or both persisted rows of the same
/// table with the same primary key.
fn dbSameRecord(object: *value.Object, other_value: Value, env: *Environment, allocator: std.mem.Allocator, writer: *std.Io.Writer) EvalError!bool {
    if (other_value != .object) return false;
    const other = other_value.object;
    if (other == object) return true;
    if (!isDbModelClass(env, other.class)) return false;
    _ = try dbAttributes(object, env, allocator, writer);
    _ = try dbAttributes(other, env, allocator, writer);
    if (dbIsNew(object) or dbIsNew(other)) return false;
    if (!std.mem.eql(u8, try dbTableName(object.class, env, allocator), try dbTableName(other.class, env, allocator))) return false;
    const mine = try dbReadAttribute(object, dbPrimaryKey(object.class, env), env, allocator, writer);
    const theirs = try dbReadAttribute(other, dbPrimaryKey(other.class, env), env, allocator, writer);
    return mine != .nil and mine.equals(theirs);
}
