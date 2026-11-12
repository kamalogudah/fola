//! Static checks for the annotated portion of a Fola AST.
const std = @import("std");
const ast = @import("ast");
const inference = @import("type_inference.zig");
const Type = ast.TypeExpr;
const Binding = struct { ty: *Type, annotated: bool = false };
const Scope = std.StringHashMap(Binding);

pub const Diagnostic = struct {
    loc: ast.Location,
    message: []const u8,
};

const Flow = struct {
    ty: *Type,
    falls_through: bool = true,
};

pub const Checker = struct {
    arena: std.heap.ArenaAllocator,
    engine: inference.Engine,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    methods: std.StringHashMap(*ast.DefNode),
    classes: std.StringHashMap([]const u8),

    pub fn init(allocator: std.mem.Allocator) Checker {
        return .{
            .arena = .init(allocator),
            .engine = .init(allocator),
            .methods = .init(allocator),
            .classes = .init(allocator),
        };
    }

    pub fn deinit(self: *Checker) void {
        self.methods.deinit();
        self.classes.deinit();
        self.diagnostics.deinit(self.arena.allocator());
        self.engine.deinit();
        self.arena.deinit();
    }

    pub fn check(self: *Checker, root: ast.Node) error{OutOfMemory}!bool {
        self.diagnostics.clearRetainingCapacity();
        self.methods.clearRetainingCapacity();
        self.classes.clearRetainingCapacity();
        self.engine.locals.clearRetainingCapacity();
        self.engine.methods.clearRetainingCapacity();
        try self.collect(root);
        var scope = Scope.init(self.arena.allocator());
        defer scope.deinit();
        _ = try self.visit(root, &scope, null);
        return self.diagnostics.items.len == 0;
    }

    fn collect(self: *Checker, node: ast.Node) error{OutOfMemory}!void {
        switch (node) {
            .program => |n| for (n.statements) |child| try self.collect(child),
            .statements => |n| for (n.statements) |child| try self.collect(child),
            .def => |n| {
                try self.methods.put(n.name, n);
                try self.engine.methods.put(n.name, n);
            },
            .class_def => |n| {
                const parent: []const u8 = if (n.superclass) |s| if (s == .constant_read) s.constant_read.name else "" else "";
                try self.classes.put(n.name, parent);
                try self.collect(n.body);
            },
            .module_def => |n| try self.collect(n.body),
            else => {},
        }
    }

    fn named(self: *Checker, name: []const u8) error{OutOfMemory}!*Type {
        const t = try self.arena.allocator().create(Type);
        t.* = .{ .named = .{ .name = name } };
        return t;
    }

    fn infer(self: *Checker, node: ast.Node, scope: *Scope) error{OutOfMemory}!*Type {
        self.engine.locals.clearRetainingCapacity();
        var it = scope.iterator();
        while (it.next()) |entry| try self.engine.locals.put(entry.key_ptr.*, entry.value_ptr.ty);
        return self.engine.infer(node);
    }

    fn visit(self: *Checker, node: ast.Node, scope: *Scope, expected_return: ?*Type) error{OutOfMemory}!Flow {
        switch (node) {
            .program => |n| return self.sequence(n.statements, scope, expected_return),
            .statements => |n| return self.sequence(n.statements, scope, expected_return),
            .local_variable_write => |n| {
                const value = try self.visit(n.value, scope, expected_return);
                const prior = scope.get(n.name);
                const expected = n.type_annotation orelse if (prior) |binding| if (binding.annotated) binding.ty else null else null;
                if (expected) |dest| try self.require(dest, value.ty, n.loc, "assignment to '{s}'", .{n.name});
                const result = expected orelse value.ty;
                try scope.put(n.name, .{ .ty = result, .annotated = n.type_annotation != null or (prior != null and prior.?.annotated) });
                return .{ .ty = result };
            },
            .assignment => |n| {
                const value = try self.visit(n.value, scope, expected_return);
                if (n.target == .local_variable_read) {
                    const name = n.target.local_variable_read.name;
                    const prior = scope.get(name);
                    if (prior) |binding| if (binding.annotated) try self.require(binding.ty, value.ty, n.loc, "assignment to '{s}'", .{name});
                    try scope.put(name, if (prior) |binding| if (binding.annotated) binding else .{ .ty = value.ty } else .{ .ty = value.ty });
                } else _ = try self.visit(n.target, scope, expected_return);
                return value;
            },
            .def => |n| {
                var inner = Scope.init(self.arena.allocator());
                defer inner.deinit();
                for (n.params) |param| {
                    if (param.type_annotation) |annotation| {
                        try self.validate(annotation, param.loc);
                        if (param.default_value) |default| {
                            const actual = try self.visit(default, &inner, null);
                            try self.require(annotation, actual.ty, param.loc, "default for '{s}'", .{param.name});
                        }
                    }
                    try inner.put(param.name, .{ .ty = param.type_annotation orelse try self.named("Any"), .annotated = param.type_annotation != null });
                }
                if (n.return_type) |ret| try self.validate(ret, n.loc);
                const body = try self.visit(n.body, &inner, n.return_type);
                if (n.return_type) |ret| if (body.falls_through) {
                    try self.require(ret, body.ty, n.loc, "implicit return from '{s}'", .{n.name});
                };
                return .{ .ty = try self.named("Nil") };
            },
            .return_node => |n| {
                const value = if (n.value) |v| try self.visit(v, scope, expected_return) else Flow{ .ty = try self.named("Nil") };
                if (expected_return) |ret| try self.require(ret, value.ty, n.loc, "return value", .{});
                return .{ .ty = value.ty, .falls_through = false };
            },
            .call => |n| {
                if (n.receiver) |recv| _ = try self.visit(recv, scope, expected_return);
                for (n.args) |arg| _ = try self.visit(arg, scope, expected_return);
                if (n.block) |block| _ = try self.visit(block, scope, expected_return);
                if (n.receiver == null) if (self.methods.get(n.method)) |method| if (annotatedMethod(method)) {
                    var required: usize = 0;
                    var positional: usize = 0;
                    var rest = false;
                    for (method.params) |param| {
                        if (param.kind == .rest) {
                            rest = true;
                            continue;
                        }
                        if (param.kind != .positional) continue;
                        positional += 1;
                        if (param.default_value == null) required += 1;
                    }
                    if (n.args.len < required or (!rest and n.args.len > positional)) {
                        try self.report(n.loc, "call to '{s}' expects {d}..{d} arguments, got {d}", .{ n.method, required, positional, n.args.len });
                    }
                    var index: usize = 0;
                    for (method.params) |param| {
                        if (param.kind != .positional) continue;
                        if (index >= n.args.len) break;
                        if (param.type_annotation) |annotation| {
                            const actual = try self.infer(n.args[index], scope);
                            try self.require(annotation, actual, location(n.args[index]), "argument {d} to '{s}'", .{ index + 1, n.method });
                        }
                        index += 1;
                    }
                };
                return .{ .ty = try self.infer(node, scope) };
            },
            .if_node => |n| {
                _ = try self.visit(n.condition, scope, expected_return);
                var then_scope = try cloneScope(scope);
                defer then_scope.deinit();
                const first = try self.visit(n.then_branch, &then_scope, expected_return);
                var result = first;
                for (n.elsif_branches) |branch| {
                    _ = try self.visit(branch.condition, scope, expected_return);
                    var branch_scope = try cloneScope(scope);
                    defer branch_scope.deinit();
                    result = try self.merge(result, try self.visit(branch.body, &branch_scope, expected_return));
                }
                if (n.else_branch) |other| {
                    var else_scope = try cloneScope(scope);
                    defer else_scope.deinit();
                    result = try self.merge(result, try self.visit(other, &else_scope, expected_return));
                } else result = try self.merge(result, .{ .ty = try self.named("Nil") });
                return result;
            },
            .unless_node => |n| {
                _ = try self.visit(n.condition, scope, expected_return);
                var body_scope = try cloneScope(scope);
                defer body_scope.deinit();
                const body = try self.visit(n.then_branch, &body_scope, expected_return);
                if (n.else_branch) |other| {
                    var else_scope = try cloneScope(scope);
                    defer else_scope.deinit();
                    return self.merge(body, try self.visit(other, &else_scope, expected_return));
                }
                return self.merge(body, .{ .ty = try self.named("Nil") });
            },
            .while_node => |n| {
                _ = try self.visit(n.condition, scope, expected_return);
                _ = try self.visit(n.body, scope, expected_return);
                return .{ .ty = try self.named("Nil") };
            },
            .for_node => |n| {
                _ = try self.visit(n.iterable, scope, expected_return);
                var inner = try cloneScope(scope);
                defer inner.deinit();
                for (n.vars) |v| try inner.put(v.name, .{ .ty = try self.named("Any") });
                _ = try self.visit(n.body, &inner, expected_return);
                return .{ .ty = try self.named("Nil") };
            },
            .class_def => |n| {
                _ = try self.visit(n.body, scope, null);
                return .{ .ty = try self.named("Nil") };
            },
            .module_def => |n| {
                _ = try self.visit(n.body, scope, null);
                return .{ .ty = try self.named("Nil") };
            },
            .block => |n| {
                var inner = try cloneScope(scope);
                defer inner.deinit();
                for (n.params) |param| try inner.put(param.name, .{ .ty = param.type_annotation orelse try self.named("Any"), .annotated = param.type_annotation != null });
                return self.visit(n.body, &inner, expected_return);
            },
            .begin => |n| {
                const body = try self.visit(n.body, scope, expected_return);
                var result = body;
                for (n.rescues) |rescue| {
                    var inner = try cloneScope(scope);
                    defer inner.deinit();
                    for (rescue.exceptions) |exception| _ = try self.visit(exception, &inner, expected_return);
                    if (rescue.variable) |variable| try inner.put(variable.name, .{ .ty = try self.named("Any") });
                    result = try self.merge(result, try self.visit(rescue.body, &inner, expected_return));
                }
                if (n.else_branch) |other| result = try self.visit(other, scope, expected_return);
                if (n.ensure_branch) |ensure| _ = try self.visit(ensure.body, scope, expected_return);
                return result;
            },
            .case_node => |n| {
                if (n.expression) |expression| _ = try self.visit(expression, scope, expected_return);
                var result: ?Flow = null;
                for (n.whens) |when| {
                    for (when.conditions) |condition| _ = try self.visit(condition, scope, expected_return);
                    var inner = try cloneScope(scope);
                    defer inner.deinit();
                    const branch = try self.visit(when.body, &inner, expected_return);
                    result = if (result) |prior| try self.merge(prior, branch) else branch;
                }
                const fallback = if (n.else_branch) |other| try self.visit(other, scope, expected_return) else Flow{ .ty = try self.named("Nil") };
                return if (result) |prior| self.merge(prior, fallback) else fallback;
            },
            .case_match_node => |n| {
                _ = try self.visit(n.expression, scope, expected_return);
                var result: ?Flow = null;
                for (n.clauses) |clause| {
                    var inner = try cloneScope(scope);
                    defer inner.deinit();
                    try self.visitPattern(clause.pattern, &inner, expected_return);
                    if (clause.guard) |guard| _ = try self.visit(guard, &inner, expected_return);
                    const branch = try self.visit(clause.body, &inner, expected_return);
                    result = if (result) |prior| try self.merge(prior, branch) else branch;
                }
                const fallback = if (n.else_branch) |other| try self.visit(other, scope, expected_return) else Flow{ .ty = try self.named("Nil") };
                return if (result) |prior| self.merge(prior, fallback) else fallback;
            },
            .yield_node => |n| for (n.args) |arg| {
                _ = try self.visit(arg, scope, expected_return);
            },
            .super_node => |n| {
                for (n.args) |arg| _ = try self.visit(arg, scope, expected_return);
                if (n.block) |block| _ = try self.visit(block, scope, expected_return);
            },
            .array_literal => |n| for (n.elements) |child| {
                _ = try self.visit(child, scope, expected_return);
            },
            .hash_literal => |n| for (n.elements) |pair| {
                _ = try self.visit(pair.key, scope, expected_return);
                _ = try self.visit(pair.value, scope, expected_return);
            },
            .binary => |n| {
                _ = try self.visit(n.left, scope, expected_return);
                _ = try self.visit(n.right, scope, expected_return);
            },
            .unary => |n| _ = try self.visit(n.operand, scope, expected_return),
            .index => |n| {
                _ = try self.visit(n.object, scope, expected_return);
                _ = try self.visit(n.index, scope, expected_return);
            },
            .range => |n| {
                _ = try self.visit(n.start, scope, expected_return);
                _ = try self.visit(n.end, scope, expected_return);
            },
            .and_node => |n| {
                _ = try self.visit(n.left, scope, expected_return);
                _ = try self.visit(n.right, scope, expected_return);
            },
            .or_node => |n| {
                _ = try self.visit(n.left, scope, expected_return);
                _ = try self.visit(n.right, scope, expected_return);
            },
            else => {},
        }
        return .{ .ty = try self.infer(node, scope) };
    }

    fn sequence(self: *Checker, nodes: []ast.Node, scope: *Scope, ret: ?*Type) error{OutOfMemory}!Flow {
        var result = Flow{ .ty = try self.named("Nil") };
        for (nodes) |node| {
            const next = try self.visit(node, scope, ret);
            if (result.falls_through) result = next;
        }
        return result;
    }

    fn visitPattern(self: *Checker, pattern: ast.Pattern, scope: *Scope, ret: ?*Type) error{OutOfMemory}!void {
        switch (pattern) {
            .value => |node| _ = try self.visit(node, scope, ret),
            .binding => |name| try scope.put(name, .{ .ty = try self.named("Any") }),
            .capture => |c| {
                try self.visitPattern(c.pattern.*, scope, ret);
                try scope.put(c.name, .{ .ty = try self.named("Any") });
            },
            .array => |p| {
                if (p.constant) |c| _ = try self.visit(c, scope, ret);
                for (p.requireds) |element| try self.visitPattern(element, scope, ret);
                for (p.posts) |element| try self.visitPattern(element, scope, ret);
                if (p.rest) |name| try scope.put(name, .{ .ty = try self.named("Array") });
            },
            .hash => |p| {
                if (p.constant) |c| _ = try self.visit(c, scope, ret);
                for (p.entries) |entry| {
                    _ = try self.visit(entry.key, scope, ret);
                    try self.visitPattern(entry.pattern, scope, ret);
                }
                if (p.rest == .binding) try scope.put(p.rest.binding, .{ .ty = try self.named("Hash") });
            },
            .find => |p| {
                if (p.constant) |c| _ = try self.visit(c, scope, ret);
                for (p.requireds) |element| try self.visitPattern(element, scope, ret);
                if (p.left) |name| try scope.put(name, .{ .ty = try self.named("Array") });
                if (p.right) |name| try scope.put(name, .{ .ty = try self.named("Array") });
            },
            .alternative => |alt| {
                try self.visitPattern(alt.left.*, scope, ret);
                try self.visitPattern(alt.right.*, scope, ret);
            },
            .wildcard, .unsupported => {},
        }
    }

    fn merge(self: *Checker, a: Flow, b: Flow) error{OutOfMemory}!Flow {
        if (!a.falls_through) return b;
        if (!b.falls_through) return a;
        if (consistent(a.ty, b.ty, &self.classes) and consistent(b.ty, a.ty, &self.classes)) return a;
        const pair = try self.arena.allocator().alloc(*Type, 2);
        pair[0] = a.ty;
        pair[1] = b.ty;
        const result = try self.arena.allocator().create(Type);
        result.* = .{ .union_type = pair };
        return .{ .ty = result };
    }

    fn validate(self: *Checker, t: *const Type, loc: ast.Location) error{OutOfMemory}!void {
        switch (t.*) {
            .named => |n| {
                const arity: ?usize = if (std.mem.eql(u8, n.name, "Array") or std.mem.eql(u8, n.name, "Range")) 1 else if (std.mem.eql(u8, n.name, "Hash")) 2 else 0;
                if (arity.? == 0 and n.arguments.len > 0 or arity.? > 0 and n.arguments.len != 0 and n.arguments.len != arity.?)
                    try self.report(loc, "type '{s}' expects {d} type arguments, got {d}", .{ n.name, arity.?, n.arguments.len });
                if (!builtin(n.name) and !self.classes.contains(n.name) and !(n.name.len == 1 and std.ascii.isUpper(n.name[0])))
                    try self.report(loc, "unknown type '{s}'", .{n.name});
                for (n.arguments) |arg| try self.validate(arg, loc);
            },
            .union_type => |members| for (members) |member| try self.validate(member, loc),
        }
    }

    fn require(self: *Checker, dest: *const Type, actual: *const Type, loc: ast.Location, comptime context: []const u8, args: anytype) error{OutOfMemory}!void {
        try self.validate(dest, loc);
        if (consistent(actual, dest, &self.classes)) return;
        const target = try formatType(self.arena.allocator(), dest);
        const source = try formatType(self.arena.allocator(), actual);
        const prefix = try std.fmt.allocPrint(self.arena.allocator(), context, args);
        try self.report(loc, "{s}: expected {s}, got {s}", .{ prefix, target, source });
    }

    fn report(self: *Checker, loc: ast.Location, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try self.diagnostics.append(self.arena.allocator(), .{ .loc = loc, .message = try std.fmt.allocPrint(self.arena.allocator(), fmt, args) });
    }
};

fn cloneScope(scope: *Scope) error{OutOfMemory}!Scope {
    var clone = Scope.init(scope.allocator);
    var it = scope.iterator();
    while (it.next()) |entry| try clone.put(entry.key_ptr.*, entry.value_ptr.*);
    return clone;
}

fn builtin(name: []const u8) bool {
    for ([_][]const u8{ "Any", "Nil", "Integer", "Float", "String", "Symbol", "Boolean", "Array", "Hash", "Range", "Object", "TrueClass", "FalseClass" }) |item| if (std.mem.eql(u8, name, item)) return true;
    return false;
}

fn annotatedMethod(method: *const ast.DefNode) bool {
    if (method.return_type != null) return true;
    for (method.params) |param| if (param.type_annotation != null) return true;
    return false;
}

/// Gradual consistency: Any is accepted at either boundary. Generic arguments are invariant.
pub fn consistent(source: *const Type, dest: *const Type, classes: *const std.StringHashMap([]const u8)) bool {
    if (is(source, "Any") or is(dest, "Any")) return true;
    if (source.* == .union_type) {
        for (source.union_type) |member| if (!consistent(member, dest, classes)) return false;
        return true;
    }
    if (dest.* == .union_type) {
        for (dest.union_type) |member| if (consistent(source, member, classes)) return true;
        return false;
    }
    const a = source.named;
    const b = dest.named;
    if (std.mem.eql(u8, a.name, b.name)) {
        if (a.arguments.len == 0 or b.arguments.len == 0) return true;
        if (a.arguments.len != b.arguments.len) return false;
        for (a.arguments, b.arguments) |x, y| {
            if (!consistent(x, y, classes) or !consistent(y, x, classes)) return false;
        }
        return true;
    }
    if (std.mem.eql(u8, b.name, "Object")) return true;
    if (std.mem.eql(u8, b.name, "Boolean") and (std.mem.eql(u8, a.name, "TrueClass") or std.mem.eql(u8, a.name, "FalseClass"))) return true;
    var parent = classes.get(a.name);
    var steps: usize = 0;
    while (parent) |name| : (steps += 1) {
        if (steps >= classes.count() or name.len == 0) break;
        if (std.mem.eql(u8, name, b.name)) return true;
        parent = classes.get(name);
    }
    return false;
}

fn is(t: *const Type, name: []const u8) bool {
    return t.* == .named and std.mem.eql(u8, t.named.name, name);
}

fn location(node: ast.Node) ast.Location {
    return switch (node) {
        inline else => |n| n.loc,
    };
}

pub fn formatType(allocator: std.mem.Allocator, t: *const Type) error{OutOfMemory}![]const u8 {
    switch (t.*) {
        .named => |n| {
            if (n.arguments.len == 0) return n.name;
            var result = try std.fmt.allocPrint(allocator, "{s}[", .{n.name});
            for (n.arguments, 0..) |arg, i| result = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ result, if (i == 0) "" else ", ", try formatType(allocator, arg) });
            return std.fmt.allocPrint(allocator, "{s}]", .{result});
        },
        .union_type => |members| {
            var result: []const u8 = "";
            for (members, 0..) |member, i| result = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ result, if (i == 0) "" else " | ", try formatType(allocator, member) });
            return result;
        },
    }
}

fn testType(a: ast.AstArena, name: []const u8) *Type {
    const t = a.create(Type);
    t.* = .{ .named = .{ .name = name } };
    return t;
}

fn testInt(a: ast.AstArena, value: i64) ast.Node {
    return ast.makeNode(a, ast.IntegerLiteralNode{ .loc = .none(), .value = value });
}

fn testString(a: ast.AstArena) ast.Node {
    return ast.makeNode(a, ast.StringLiteralNode{ .loc = .none(), .value = "hello" });
}

fn testWrite(a: ast.AstArena, name: []const u8, value: ast.Node, annotation: ?*Type) ast.Node {
    return ast.makeNode(a, ast.LocalVariableWriteNode{ .loc = .none(), .name = name, .value = value, .type_annotation = annotation });
}

fn testProgram(a: ast.AstArena, nodes: []const ast.Node) ast.Node {
    return ast.makeNode(a, ast.ProgramNode{ .loc = .none(), .statements = a.allocator.dupe(ast.Node, nodes) catch unreachable });
}

test "annotated locals reject initializer and later assignments" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    const a = tree.toArena();
    const integer = testType(a, "Integer");
    const root = testProgram(a, &.{
        testWrite(a, "x", testString(a), integer),
        testWrite(a, "x", testInt(a, 1), null),
        testWrite(a, "x", testString(a), null),
    });
    var checker = Checker.init(std.testing.allocator);
    defer checker.deinit();
    try std.testing.expect(!try checker.check(root));
    try std.testing.expectEqual(@as(usize, 2), checker.diagnostics.items.len);
    try std.testing.expectEqualStrings("assignment to 'x': expected Integer, got String", checker.diagnostics.items[0].message);
}

test "method parameter defaults, calls and returns are checked" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    const a = tree.toArena();
    const integer = testType(a, "Integer");
    const param = ast.ParameterNode{ .loc = .none(), .name = "n", .kind = .positional, .default_value = testString(a), .type_annotation = integer };
    const ret = ast.makeNode(a, ast.ReturnNode{ .loc = .none(), .value = testString(a) });
    const definition = ast.makeNode(a, ast.DefNode{ .loc = .none(), .name = "id", .params = a.allocator.dupe(ast.ParameterNode, &.{param}) catch unreachable, .body = ret, .return_type = integer });
    const call = ast.makeNode(a, ast.CallNode{ .loc = .none(), .receiver = null, .method = "id", .args = a.allocator.dupe(ast.Node, &.{testString(a)}) catch unreachable, .block = null });
    const root = testProgram(a, &.{ call, definition });
    var checker = Checker.init(std.testing.allocator);
    defer checker.deinit();
    try std.testing.expect(!try checker.check(root));
    try std.testing.expectEqual(@as(usize, 3), checker.diagnostics.items.len);
    try std.testing.expect(std.mem.indexOf(u8, checker.diagnostics.items[0].message, "argument 1") != null);
}

test "implicit return on a branch includes Nil without an else" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    const a = tree.toArena();
    const condition = ast.makeNode(a, ast.TrueNode{ .loc = .none() });
    const branch = ast.makeNode(a, ast.IfNode{ .loc = .none(), .condition = condition, .then_branch = testInt(a, 1), .elsif_branches = &.{}, .else_branch = null });
    const definition = ast.makeNode(a, ast.DefNode{ .loc = .none(), .name = "f", .params = &.{}, .body = branch, .return_type = testType(a, "Integer") });
    var checker = Checker.init(std.testing.allocator);
    defer checker.deinit();
    try std.testing.expect(!try checker.check(definition));
    try std.testing.expectEqualStrings("implicit return from 'f': expected Integer, got Integer | Nil", checker.diagnostics.items[0].message);
}

test "union and generic consistency" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    const a = tree.toArena();
    const integer = testType(a, "Integer");
    const string = testType(a, "String");
    const union_type = a.create(Type);
    union_type.* = .{ .union_type = a.allocator.dupe(*Type, &.{ integer, string }) catch unreachable };
    var classes = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer classes.deinit();
    try std.testing.expect(consistent(integer, union_type, &classes));
    try std.testing.expect(!consistent(union_type, integer, &classes));
    const first = a.create(Type);
    first.* = .{ .named = .{ .name = "Array", .arguments = a.allocator.dupe(*Type, &.{integer}) catch unreachable } };
    const second = a.create(Type);
    second.* = .{ .named = .{ .name = "Array", .arguments = a.allocator.dupe(*Type, &.{string}) catch unreachable } };
    try std.testing.expect(!consistent(first, second, &classes));
}

test "unannotated local may change type and diagnostics retain location" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    const a = tree.toArena();
    const changed = testWrite(a, "free", testString(a), null);
    const typed = testWrite(a, "fixed", testInt(a, 1), testType(a, "Integer"));
    const bad = testWrite(a, "fixed", testString(a), null);
    bad.local_variable_write.loc = .{ .offset = 19, .length = 7, .line = 3, .column = 2 };
    const root = testProgram(a, &.{ testWrite(a, "free", testInt(a, 1), null), changed, typed, bad });
    var checker = Checker.init(std.testing.allocator);
    defer checker.deinit();
    try std.testing.expect(!try checker.check(root));
    try std.testing.expectEqual(@as(usize, 1), checker.diagnostics.items.len);
    try std.testing.expectEqual(@as(u32, 3), checker.diagnostics.items[0].loc.line);
    try std.testing.expectEqual(@as(u32, 2), checker.diagnostics.items[0].loc.column);
}

test "method call arity and unknown annotation types are diagnosed" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    const a = tree.toArena();
    const param = ast.ParameterNode{ .loc = .none(), .name = "value", .kind = .positional, .default_value = null, .type_annotation = testType(a, "MissingType") };
    const definition = ast.makeNode(a, ast.DefNode{ .loc = .none(), .name = "take", .params = a.allocator.dupe(ast.ParameterNode, &.{param}) catch unreachable, .body = testInt(a, 1) });
    const call = ast.makeNode(a, ast.CallNode{ .loc = .none(), .receiver = null, .method = "take", .args = &.{}, .block = null });
    var checker = Checker.init(std.testing.allocator);
    defer checker.deinit();
    try std.testing.expect(!try checker.check(testProgram(a, &.{ definition, call })));
    try std.testing.expectEqual(@as(usize, 2), checker.diagnostics.items.len);
    try std.testing.expect(std.mem.indexOf(u8, checker.diagnostics.items[0].message, "unknown type") != null);
    try std.testing.expect(std.mem.indexOf(u8, checker.diagnostics.items[1].message, "expects 1..1 arguments") != null);
}

test "valid annotated method and call pass" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    const a = tree.toArena();
    const integer = testType(a, "Integer");
    const param = ast.ParameterNode{ .loc = .none(), .name = "value", .kind = .positional, .default_value = null, .type_annotation = integer };
    const read = ast.makeNode(a, ast.LocalVariableReadNode{ .loc = .none(), .name = "value" });
    const definition = ast.makeNode(a, ast.DefNode{ .loc = .none(), .name = "identity", .params = a.allocator.dupe(ast.ParameterNode, &.{param}) catch unreachable, .body = read, .return_type = integer });
    const call = ast.makeNode(a, ast.CallNode{ .loc = .none(), .receiver = null, .method = "identity", .args = a.allocator.dupe(ast.Node, &.{testInt(a, 3)}) catch unreachable, .block = null });
    var checker = Checker.init(std.testing.allocator);
    defer checker.deinit();
    try std.testing.expect(try checker.check(testProgram(a, &.{ call, definition })));
    try std.testing.expectEqual(@as(usize, 0), checker.diagnostics.items.len);
}
