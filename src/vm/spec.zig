//! FolaSpec registration tree and per-example execution context.
const std = @import("std");
const ast = @import("ast");
const value = @import("value");
const Environment = @import("env.zig").Environment;
const evaluator = @import("eval.zig");
const Value = value.Value;
const Error = evaluator.EvalError;

pub const Group = struct {
    name: []const u8,
    described: Value,
    parent: ?*Group,
    entries: std.ArrayList(Entry) = .empty,
    before: std.ArrayList(value.Closure) = .empty,
    after: std.ArrayList(value.Closure) = .empty,
    helpers: std.StringHashMapUnmanaged(value.Closure) = .empty,
    subject_name: ?[]const u8 = null,
};
pub const Entry = union(enum) { group: *Group, example: struct { name: []const u8, block: value.Closure } };
const Example = struct {
    group: *Group,
    receiver: Value,
    memo: std.StringHashMapUnmanaged(Value) = .empty,
    evaluating: std.StringHashMapUnmanaged(void) = .empty,
};
pub const State = struct {
    arena: std.heap.ArenaAllocator,
    roots: std.ArrayList(*Group) = .empty,
    current: ?*Group = null,
    example: ?*Example = null,
    running: bool = false,
    pub fn deinit(self: *State, a: std.mem.Allocator) void {
        self.arena.deinit();
        a.destroy(self);
    }
};
pub fn state(env: *Environment, a: std.mem.Allocator) Error!*State {
    const root = env.root();
    if (root.spec_state) |s| return s;
    const s = try root.allocator.create(State);
    s.* = .{ .arena = .init(root.allocator) };
    _ = a;
    root.spec_state = s;
    return s;
}
fn invalid(env: *Environment, a: std.mem.Allocator, message: []const u8) Error {
    return evaluator.raiseNamed(env, a, "ArgumentError", message, null);
}
fn capture(n: *ast.CallNode, env: *Environment) Error!value.Closure {
    const b = n.block orelse return error.NoBlockGiven;
    if (b != .block) return error.UnsupportedNode;
    env.markEscaped();
    return .{ .params = b.block.params, .body = b.block.body, .env = env };
}

pub fn call(n: *ast.CallNode, env: *Environment, a: std.mem.Allocator, w: *std.Io.Writer) Error!?Value {
    const m = n.method;
    const group_call = std.mem.eql(u8, m, "describe") or std.mem.eql(u8, m, "context");
    if (!group_call and env.root().spec_state == null) return null;
    const s = try state(env, a);
    const sa = s.arena.allocator();
    if (s.example) |ex| {
        if (n.args.len == 0 and n.block == null) {
            if (std.mem.eql(u8, m, "described_class")) return if (ex.group.described == .class) ex.group.described else .nil;
            if (try helper(s, ex, m, env, a, w)) |v| return v;
        }
    }
    const declaration = group_call or std.mem.eql(u8, m, "it") or std.mem.eql(u8, m, "before") or std.mem.eql(u8, m, "after") or std.mem.eql(u8, m, "let") or (std.mem.eql(u8, m, "subject") and n.block != null);
    if (!declaration) {
        if (std.mem.eql(u8, m, "expect") or std.mem.eql(u8, m, "eq")) {
            const args = try evaluator.evalArguments(n.args, env, a, w);
            defer a.free(args);
            if (args.len != 1 or n.block != null) return error.ArgumentError;
            const obj = try a.create(value.Object);
            obj.* = .{ .class = try evaluator.getBuiltinClass(env.root(), a, if (std.mem.eql(u8, m, "expect")) "FolaSpec::Expectation" else "FolaSpec::Equality") };
            try env.root().objects.append(a, obj);
            try obj.ivars.put(a, "@value", args[0]);
            return .{ .object = obj };
        }
        return null;
    }
    if (s.running) return invalid(env, a, "FolaSpec declarations are only valid while defining groups");
    const args = try evaluator.evalArguments(n.args, env, a, w);
    defer a.free(args);
    const block = try capture(n, env);
    if (group_call) {
        if (args.len != 1 or (args[0] != .string and args[0] != .class)) return invalid(env, a, "describe/context requires a string or class");
        const g = try sa.create(Group);
        g.* = .{ .name = if (args[0] == .string) args[0].string else args[0].class.name, .described = if (args[0] == .class) args[0] else if (s.current) |p| p.described else args[0], .parent = s.current };
        if (s.current) |p| try p.entries.append(sa, .{ .group = g }) else try s.roots.append(sa, g);
        const previous = s.current;
        s.current = g;
        defer s.current = previous;
        var b = block;
        _ = try evaluator.invokeClosureValues(&b, &.{}, a, w);
        return .nil;
    }
    const g = s.current orelse return invalid(env, a, "FolaSpec declaration requires a describe/context group");
    if (std.mem.eql(u8, m, "it")) {
        if (args.len != 1 or args[0] != .string) return error.ArgumentError;
        try g.entries.append(sa, .{ .example = .{ .name = args[0].string, .block = block } });
    } else if (std.mem.eql(u8, m, "before") or std.mem.eql(u8, m, "after")) {
        if (args.len > 1 or (args.len == 1 and (args[0] != .symbol or !std.mem.eql(u8, args[0].symbol, "each")))) return invalid(env, a, "only before/after(:each) hooks are supported");
        if (std.mem.eql(u8, m, "before")) try g.before.append(sa, block) else try g.after.append(sa, block);
    } else {
        const subject = std.mem.eql(u8, m, "subject");
        if (args.len > 1 or (!subject and args.len != 1) or (args.len == 1 and args[0] != .symbol and args[0] != .string)) return error.ArgumentError;
        const name = if (args.len == 0) "subject" else if (args[0] == .symbol) args[0].symbol else args[0].string;
        try g.helpers.put(sa, name, block);
        if (subject) g.subject_name = name;
    }
    return .nil;
}
fn execute(block: value.Closure, ex: *Example, a: std.mem.Allocator, w: *std.Io.Writer) Error!Value {
    const captured: *Environment = @ptrCast(@alignCast(block.env));
    const scope = try Environment.create(a, captured);
    defer scope.release();
    scope.current_self = ex.receiver;
    var b = block;
    b.env = scope;
    return evaluator.invokeClosureValues(&b, &.{}, a, w);
}
fn helper(s: *State, ex: *Example, name: []const u8, env: *Environment, a: std.mem.Allocator, w: *std.Io.Writer) Error!?Value {
    if (std.mem.eql(u8, name, "subject")) {
        var current: ?*Group = ex.group;
        while (current) |g| : (current = g.parent) {
            if (g.subject_name) |alias| {
                if (!std.mem.eql(u8, alias, "subject")) return helper(s, ex, alias, env, a, w);
                break;
            }
        }
    }
    if (ex.memo.get(name)) |v| return v;
    var group: ?*Group = ex.group;
    while (group) |g| : (group = g.parent) {
        if (g.helpers.get(name)) |b| {
            if (ex.evaluating.contains(name)) return invalid(env, a, "recursive FolaSpec helper");
            try ex.evaluating.put(a, name, {});
            defer _ = ex.evaluating.remove(name);
            const v = try execute(b, ex, a, w);
            try ex.memo.put(a, name, v);
            return v;
        }
    }
    if (std.mem.eql(u8, name, "subject")) {
        const v: Value = if (ex.group.described == .class) blk: {
            var call_node: ast.CallNode = .{ .loc = .none(), .receiver = null, .method = "new", .args = &.{}, .block = null };
            break :blk try evaluator.evalReceiverCall(ex.group.described, &call_node, env, a, w);
        } else ex.group.described;
        try ex.memo.put(a, name, v);
        return v;
    }
    return null;
}
pub fn receiverCall(receiver: Value, n: *ast.CallNode, env: *Environment, a: std.mem.Allocator, w: *std.Io.Writer) Error!?Value {
    if (receiver != .object or !std.mem.eql(u8, receiver.object.class.name, "FolaSpec::Expectation")) return null;
    if (!std.mem.eql(u8, n.method, "to")) return null;
    const args = try evaluator.evalArguments(n.args, env, a, w);
    defer a.free(args);
    if (args.len != 1 or args[0] != .object or !std.mem.eql(u8, args[0].object.class.name, "FolaSpec::Equality")) return error.ArgumentError;
    if (!receiver.object.ivars.get("@value").?.equals(args[0].object.ivars.get("@value").?)) return evaluator.raiseNamed(env, a, "RuntimeError", "FolaSpec equality expectation failed", null);
    return .{ .boolean = true };
}
fn before(g: *Group, ex: *Example, a: std.mem.Allocator, w: *std.Io.Writer) Error!void {
    if (g.parent) |p| try before(p, ex, a, w);
    for (g.before.items) |b| _ = try execute(b, ex, a, w);
}
fn after(g: *Group, ex: *Example, a: std.mem.Allocator, w: *std.Io.Writer) ?Error {
    var failure: ?Error = null;
    var i = g.after.items.len;
    while (i > 0) {
        i -= 1;
        _ = execute(g.after.items[i], ex, a, w) catch |err| {
            failure = failure orelse err;
        };
    }
    if (g.parent) |p| {
        const outer = after(p, ex, a, w);
        failure = failure orelse outer;
    }
    return failure;
}
pub const Result = struct { examples: usize = 0, failures: usize = 0 };
pub fn run(env: *Environment, a: std.mem.Allocator, w: *std.Io.Writer, color: bool) Error!Result {
    const s = try state(env, a);
    if (s.running or s.current != null) return invalid(env, a, "FolaSpec.run requires completed group definitions");
    s.running = true;
    defer s.running = false;
    var result: Result = .{};
    for (s.roots.items) |g| try runGroup(s, g, env, a, w, color, &result);
    w.print("{d} examples, {d} failures\n", .{ result.examples, result.failures }) catch return error.WriteFailed;
    return result;
}
fn runGroup(s: *State, g: *Group, env: *Environment, a: std.mem.Allocator, w: *std.Io.Writer, color: bool, result: *Result) Error!void {
    w.print("{s}\n", .{g.name}) catch return error.WriteFailed;
    for (g.entries.items) |entry| switch (entry) {
        .group => |child| try runGroup(s, child, env, a, w, color, result),
        .example => |it| {
            const obj = try a.create(value.Object);
            obj.* = .{ .class = try evaluator.getBuiltinClass(env.root(), a, "FolaSpec::Example") };
            try env.root().objects.append(a, obj);
            var ex: Example = .{ .group = g, .receiver = .{ .object = obj } };
            defer ex.memo.deinit(a);
            defer ex.evaluating.deinit(a);
            s.example = &ex;
            defer s.example = null;
            var failure: ?Error = null;
            before(g, &ex, a, w) catch |err| {
                failure = err;
            };
            if (failure == null) {
                _ = execute(it.block, &ex, a, w) catch |err| {
                    failure = err;
                };
            }
            const cleanup = after(g, &ex, a, w);
            failure = failure orelse cleanup;
            result.examples += 1;
            if (failure != null) result.failures += 1;
            w.print("{s}  {s} {s}{s}\n", .{ if (!color) "" else if (failure == null) "\x1b[32m" else "\x1b[31m", if (failure == null) "PASS" else "FAIL", it.name, if (color) "\x1b[0m" else "" }) catch return error.WriteFailed;
            if (failure) |err| w.print("    {s}\n", .{@errorName(err)}) catch return error.WriteFailed;
            env.root().pending_exception = .nil;
        },
    };
}
