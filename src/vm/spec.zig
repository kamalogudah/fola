//! FolaSpec registration tree and per-example execution context.
const std = @import("std");
const ast = @import("ast");
const value = @import("value");
const Environment = @import("env.zig").Environment;
const evaluator = @import("eval.zig");
const Value = value.Value;
const Error = evaluator.EvalError;

/// Set by the ruby/spec runner (`fola spec --mspec`): `describe`, `it` and
/// the other spec calls are ordinary methods, defined by the MSpec shim,
/// instead of FolaSpec's DSL.
pub var passthrough = false;
/// Under `passthrough`, `require_relative` of a file that fails to load
/// doesn't abort the spec file; the problem lands here instead.
pub var load_warnings: std.ArrayList([]const u8) = .empty;

/// A `describe`/`context` block: its description, the class or value it
/// describes, its parent group, and its examples, hooks and `let`s.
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
/// A child of a group, in definition order: a nested group or an `it` example.
pub const Entry = union(enum) { group: *Group, example: struct { name: []const u8, block: value.Closure } };
const Example = struct {
    group: *Group,
    receiver: Value,
    memo: std.StringHashMapUnmanaged(Value) = .empty,
    evaluating: std.StringHashMapUnmanaged(void) = .empty,
    mocks: std.ArrayList(Mock) = .empty,
};
const Mock = struct { target: Value, method: []const u8, result: Value = .nil, required: bool, calls: usize = 0 };
/// The FolaSpec state of one interpreter: the registered group tree, the
/// example being run, and coverage counters. Lives on the root environment.
pub const State = struct {
    arena: std.heap.ArenaAllocator,
    roots: std.ArrayList(*Group) = .empty,
    current: ?*Group = null,
    example: ?*Example = null,
    running: bool = false,
    coverage: bool = false,
    covered_nodes: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    coverage_lines: std.ArrayList(CoverageLine) = .empty,
    /// Free the tree and the state itself.
    pub fn deinit(self: *State, a: std.mem.Allocator) void {
        self.arena.deinit();
        a.destroy(self);
    }
};
/// The interpreter's spec state, created on first use.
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

/// Handle a receiverless call that belongs to the spec DSL (`describe`, `it`,
/// `let`, `expect`, matchers, ...). Returns null when `n` isn't a spec call,
/// so the evaluator dispatches it normally.
pub fn call(n: *ast.CallNode, env: *Environment, a: std.mem.Allocator, w: *std.Io.Writer) Error!?Value {
    if (passthrough) return null;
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
        if (std.mem.eql(u8, m, "expect") or std.mem.eql(u8, m, "allow")) {
            const args = try evaluator.evalArguments(n.args, env, a, w);
            defer a.free(args);
            if (std.mem.eql(u8, m, "allow") and s.example == null) return invalid(env, a, "mocks require a running example");
            const actual: Value = if (n.block != null and args.len == 0) blk: {
                const b = try a.create(value.Closure);
                b.* = try capture(n, env);
                break :blk .{ .closure = b };
            } else if (args.len == 1 and n.block == null) args[0] else return error.ArgumentError;
            const obj = try object(env, a, "FolaSpec::Expectation");
            try obj.ivars.put(a, "@value", actual);
            try obj.ivars.put(a, "@allow", .{ .boolean = std.mem.eql(u8, m, "allow") });
            return .{ .object = obj };
        }
        const matcher_names = [_][]const u8{ "eq", "be_nil", "be_true", "be_false", "be_within", "match_array", "include", "raise_error", "receive" };
        for (matcher_names) |name| {
            if (!std.mem.eql(u8, m, name)) continue;
            // Module inclusion keeps its normal meaning in class/module bodies.
            if (std.mem.eql(u8, m, "include")) {
                if (env.findSelf()) |self| if (self == .class) return null;
            }
            const args = try evaluator.evalArguments(n.args, env, a, w);
            defer a.free(args);
            const no_args = std.mem.eql(u8, m, "be_nil") or std.mem.eql(u8, m, "be_true") or std.mem.eql(u8, m, "be_false");
            if (n.block != null or (no_args and args.len != 0) or
                (!no_args and !std.mem.eql(u8, m, "include") and !std.mem.eql(u8, m, "raise_error") and args.len != 1) or
                (std.mem.eql(u8, m, "include") and args.len == 0) or
                (std.mem.eql(u8, m, "raise_error") and args.len > 2)) return error.ArgumentError;
            const obj = try object(env, a, "FolaSpec::Matcher");
            try obj.ivars.put(a, "@kind", .{ .string = name });
            const list = try a.create(value.Array);
            list.* = .empty;
            try list.appendSlice(a, args);
            try obj.ivars.put(a, "@args", .{ .array = list });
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
fn object(env: *Environment, a: std.mem.Allocator, name: []const u8) Error!*value.Object {
    const obj = try a.create(value.Object);
    obj.* = .{ .class = try evaluator.getBuiltinClass(env.root(), a, name) };
    try env.registerObject(obj);
    return obj;
}
fn sameTarget(x: Value, y: Value) bool {
    return switch (x) {
        .array => |v| y == .array and v == y.array,
        .hash => |v| y == .hash and v == y.hash,
        else => x.equals(y),
    };
}
fn number(v: Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}
fn contains(actual: Value, expected: Value, a: std.mem.Allocator) Error!bool {
    return switch (actual) {
        .array => |list| blk: {
            for (list.items) |v| if (v.equals(expected)) break :blk true;
            break :blk false;
        },
        .string => |str| expected == .string and std.mem.indexOf(u8, str, expected.string) != null,
        .hash => |h| if (expected == .hash) blk: {
            var it = expected.hash.entries.iterator();
            while (it.next()) |entry| {
                const v = h.entries.get(entry.key_ptr.*) orelse break :blk false;
                if (!v.equals(entry.value_ptr.*)) break :blk false;
            }
            break :blk true;
        } else (try @import("hash.zig").get(h, a, expected)) != null,
        else => false,
    };
}
fn matches(actual: Value, matcher: *value.Object, env: *Environment, a: std.mem.Allocator, w: *std.Io.Writer) Error!bool {
    const kind = matcher.ivars.get("@kind").?.string;
    const args = matcher.ivars.get("@args").?.array.items;
    if (std.mem.eql(u8, kind, "eq")) return actual.equals(args[0]);
    if (std.mem.eql(u8, kind, "be_nil")) return actual == .nil;
    if (std.mem.eql(u8, kind, "be_true")) return actual == .boolean and actual.boolean;
    if (std.mem.eql(u8, kind, "be_false")) return actual == .boolean and !actual.boolean;
    if (std.mem.eql(u8, kind, "be_within")) {
        const delta = number(args[0]) orelse return error.ArgumentError;
        if (delta < 0 or !std.math.isFinite(delta)) return error.ArgumentError;
        const expected = matcher.ivars.get("@expected") orelse return error.ArgumentError;
        const target = number(expected) orelse return error.ArgumentError;
        const v = number(actual) orelse return false;
        return @abs(v - target) <= delta;
    }
    if (std.mem.eql(u8, kind, "include")) {
        for (args) |v| if (!try contains(actual, v, a)) return false;
        return true;
    }
    if (std.mem.eql(u8, kind, "match_array")) {
        if (actual != .array or args[0] != .array) return false;
        const expected = args[0].array.items;
        if (actual.array.items.len != expected.len) return false;
        const used = try a.alloc(bool, expected.len);
        defer a.free(used);
        @memset(used, false);
        for (actual.array.items) |v| {
            var found = false;
            for (expected, 0..) |e, i| {
                if (!used[i] and v.equals(e)) {
                    used[i] = true;
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }
        return true;
    }
    if (std.mem.eql(u8, kind, "raise_error")) {
        if (actual != .closure) return error.ArgumentError;
        if (args.len > 0 and args[0] != .class and args[0] != .string) return error.ArgumentError;
        if (args.len == 2 and (args[0] != .class or args[1] != .string)) return error.ArgumentError;
        const root = env.root();
        const pending = root.pending_exception;
        const current = root.current_exception;
        defer {
            root.pending_exception = pending;
            root.current_exception = current;
        }
        _ = evaluator.invokeClosureValues(actual.closure, &.{}, a, w) catch |err| {
            if (err != error.RaisedException) return err;
            const exc = root.pending_exception;
            if (exc != .object) return false;
            if (args.len > 0 and args[0] == .class) {
                var cls: ?*value.Class = exc.object.class;
                var found = false;
                while (cls) |c| : (cls = c.superclass) {
                    if (c == args[0].class) {
                        found = true;
                        break;
                    }
                }
                if (!found) return false;
            }
            const message = if (args.len == 2) args[1] else if (args.len == 1 and args[0] == .string) args[0] else return true;
            return (exc.object.ivars.get("@message") orelse @as(Value, .nil)).equals(message);
        };
        return false;
    }
    return error.ArgumentError;
}
/// Handle a call with a receiver that the spec DSL owns: inside a running
/// example, a method stubbed on that receiver returns its stubbed result
/// (counting the call); and the builder methods of matchers and mocks
/// (`and_return`, `be_within(...).of`). Returns null to let the evaluator
/// dispatch normally.
pub fn receiverCall(receiver: Value, n: *ast.CallNode, env: *Environment, a: std.mem.Allocator, w: *std.Io.Writer) Error!?Value {
    // Intercept sends without modifying the target's method table. The list is
    // owned by the example, so even failed hooks cannot leak stubs to siblings.
    if (env.root().spec_state) |s| if (s.example) |ex| {
        var i = ex.mocks.items.len;
        while (i > 0) {
            i -= 1;
            const mock = &ex.mocks.items[i];
            if (sameTarget(mock.target, receiver) and std.mem.eql(u8, mock.method, n.method)) {
                const args = try evaluator.evalArguments(n.args, env, a, w);
                defer a.free(args);
                // Argument evaluation may itself register a stub and grow the list.
                ex.mocks.items[i].calls += 1;
                return ex.mocks.items[i].result;
            }
        }
    };
    if (receiver != .object) return null;
    const obj = receiver.object;
    if (std.mem.eql(u8, obj.class.name, "FolaSpec::Matcher")) {
        const kind = obj.ivars.get("@kind").?.string;
        if (std.mem.eql(u8, kind, "receive") and std.mem.eql(u8, n.method, "and_return")) {
            const args = try evaluator.evalArguments(n.args, env, a, w);
            defer a.free(args);
            if (args.len != 1 or n.block != null) return error.ArgumentError;
            try obj.ivars.put(a, "@return", args[0]);
            return receiver;
        }
        if (std.mem.eql(u8, kind, "be_within") and std.mem.eql(u8, n.method, "of")) {
            const args = try evaluator.evalArguments(n.args, env, a, w);
            defer a.free(args);
            if (args.len != 1 or n.block != null) return error.ArgumentError;
            try obj.ivars.put(a, "@expected", args[0]);
            return receiver;
        }
    }
    if (std.mem.eql(u8, obj.class.name, "FolaSpec::Mock") and std.mem.eql(u8, n.method, "and_return")) {
        const args = try evaluator.evalArguments(n.args, env, a, w);
        defer a.free(args);
        if (args.len != 1 or n.block != null) return error.ArgumentError;
        const s = try state(env, a);
        const ex = s.example orelse return error.ArgumentError;
        if (!obj.ivars.get("@owner").?.equals(ex.receiver)) return error.ArgumentError;
        ex.mocks.items[@intCast(obj.ivars.get("@index").?.integer)].result = args[0];
        return receiver;
    }
    if (!std.mem.eql(u8, obj.class.name, "FolaSpec::Expectation")) return null;
    const negate = std.mem.eql(u8, n.method, "not_to") or std.mem.eql(u8, n.method, "to_not");
    if (!negate and !std.mem.eql(u8, n.method, "to")) return null;
    const args = try evaluator.evalArguments(n.args, env, a, w);
    defer a.free(args);
    if (args.len != 1 or n.block != null or args[0] != .object or !std.mem.eql(u8, args[0].object.class.name, "FolaSpec::Matcher")) return error.ArgumentError;
    const matcher = args[0].object;
    const actual = obj.ivars.get("@value").?;
    const allowing = obj.ivars.get("@allow").?.boolean;
    if (std.mem.eql(u8, matcher.ivars.get("@kind").?.string, "receive")) {
        if (negate) return invalid(env, a, "negative receive expectations are not supported");
        const s = try state(env, a);
        const ex = s.example orelse return invalid(env, a, "mocks require a running example");
        const method = matcher.ivars.get("@args").?.array.items[0];
        if (method != .symbol and method != .string) return error.ArgumentError;
        const proxy = try object(env, a, "FolaSpec::Mock");
        try proxy.ivars.put(a, "@owner", ex.receiver);
        try proxy.ivars.put(a, "@index", .{ .integer = @intCast(ex.mocks.items.len) });
        try ex.mocks.append(a, .{ .target = actual, .method = if (method == .symbol) method.symbol else method.string, .required = !allowing, .result = matcher.ivars.get("@return") orelse .nil });
        return .{ .object = proxy };
    }
    if (allowing) return error.ArgumentError;
    if ((try matches(actual, matcher, env, a, w)) == negate) {
        const message = try std.fmt.allocPrint(a, "FolaSpec expectation failed: {s}{s}", .{ if (negate) "not " else "", matcher.ivars.get("@kind").?.string });
        return evaluator.raiseNamed(env, a, "RuntimeError", message, null);
    }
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
/// How many examples ran and how many failed.
pub const Result = struct { examples: usize = 0, failures: usize = 0 };
/// `FolaSpec.run`: run every registered example, writing progress and a
/// failure report to `w` (with ANSI color when `color`).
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
            try env.registerObject(obj);
            var ex: Example = .{ .group = g, .receiver = .{ .object = obj } };
            defer ex.memo.deinit(a);
            defer ex.evaluating.deinit(a);
            defer ex.mocks.deinit(a);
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
            for (ex.mocks.items) |mock| {
                if (mock.required and mock.calls == 0 and failure == null) {
                    failure = evaluator.raiseNamed(env, a, "RuntimeError", "FolaSpec expected message was not received", null);
                }
            }
            result.examples += 1;
            if (failure != null) result.failures += 1;
            w.print("{s}  {s} {s}{s}\n", .{ if (!color) "" else if (failure == null) "\x1b[32m" else "\x1b[31m", if (failure == null) "PASS" else "FAIL", it.name, if (color) "\x1b[0m" else "" }) catch return error.WriteFailed;
            if (failure) |err| w.print("    {s}\n", .{@errorName(err)}) catch return error.WriteFailed;
            env.root().pending_exception = .nil;
        },
    };
}

const CoverageLine = struct { path: []const u8, line: u32, hits: usize = 0 };

/// Register before evaluation, including bodies that may never be entered.
/// Node identity retains the defining file when a method runs from another file.
pub fn registerSource(node: ast.Node, path: []const u8, env: *Environment) Error!void {
    const s = env.root().spec_state orelse return;
    if (!s.coverage) return;
    try walkCoverage(node, path, s);
}
fn walkCoverage(item: anytype, path: []const u8, s: *State) Error!void {
    const T = @TypeOf(item);
    const a = s.arena.allocator();
    if (T == ast.Node) {
        switch (item) {
            inline else => |n, tag| {
                if (tag != .program and tag != .statements and tag != .block and tag != .no_op and n.loc.line > 0) {
                    var index: usize = 0;
                    while (index < s.coverage_lines.items.len) : (index += 1) {
                        const line = s.coverage_lines.items[index];
                        if (line.line == n.loc.line and std.mem.eql(u8, line.path, path)) break;
                    }
                    if (index == s.coverage_lines.items.len) try s.coverage_lines.append(a, .{ .path = try a.dupe(u8, path), .line = n.loc.line });
                    try s.covered_nodes.put(a, @intFromPtr(n), index);
                }
                try walkCoverage(n.*, path, s);
            },
        }
        return;
    }
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.fields) |field| {
            try walkCoverage(@field(item, field.name), path, s);
        },
        .optional => if (item) |v| {
            try walkCoverage(v, path, s);
        },
        .pointer => |info| {
            if (comptime info.size == .slice and info.child != u8) {
                for (item) |v| try walkCoverage(v, path, s);
            } else if (comptime info.size == .one and @typeInfo(info.child) == .@"struct") {
                try walkCoverage(item.*, path, s);
            }
        },
        else => {},
    }
}
/// Set by `fola spec --coverage` alongside `State.coverage`. `recordHit` runs
/// before every node is evaluated, so it checks this flag first rather than
/// walking to the root scope on every node when coverage is off.
pub var coverage_enabled: bool = false;

pub inline fn recordHit(node: ast.Node, env: *Environment) void {
    if (!coverage_enabled) return;
    recordHitSlow(node, env);
}

fn recordHitSlow(node: ast.Node, env: *Environment) void {
    const s = env.root().spec_state orelse return;
    if (!s.coverage) return;
    const key = switch (node) {
        inline else => |n| @intFromPtr(n),
    };
    if (s.covered_nodes.get(key)) |index| s.coverage_lines.items[index].hits +|= 1;
}
/// Write the line coverage report when coverage was requested.
pub fn reportCoverage(env: *Environment, w: *std.Io.Writer) Error!void {
    const s = env.root().spec_state orelse return;
    if (!s.coverage) return;
    // Sort a copy: node-to-line indices remain valid if the suite runs again.
    const lines = try s.arena.allocator().dupe(CoverageLine, s.coverage_lines.items);
    std.mem.sort(CoverageLine, lines, {}, struct {
        fn less(_: void, x: CoverageLine, y: CoverageLine) bool {
            return if (std.mem.eql(u8, x.path, y.path)) x.line < y.line else std.mem.lessThan(u8, x.path, y.path);
        }
    }.less);
    var covered: usize = 0;
    w.writeAll("Coverage (line execution events):\n") catch return error.WriteFailed;
    for (lines) |line| {
        if (line.hits > 0) covered += 1;
        w.print("  {s}:{d}: {d}\n", .{ line.path, line.line, line.hits }) catch return error.WriteFailed;
    }
    const percent: f64 = if (lines.len == 0) 100 else 100 * @as(f64, @floatFromInt(covered)) / @as(f64, @floatFromInt(lines.len));
    w.print("Coverage: {d}/{d} lines ({d:.1}%)\n", .{ covered, lines.len, percent }) catch return error.WriteFailed;
}
