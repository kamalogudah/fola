//! Local, best-effort type inference over the Fola AST. Unknown dispatch is
//! represented by Any; this pass does not reject programs.
const std = @import("std");
const ast = @import("ast");

pub const Type = ast.TypeExpr;

pub const Engine = struct {
    arena: std.heap.ArenaAllocator,
    locals: std.StringHashMap(*Type),
    methods: std.StringHashMap(*ast.DefNode),
    active_methods: std.StringHashMap(void),

    pub fn init(allocator: std.mem.Allocator) Engine {
        return .{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .locals = std.StringHashMap(*Type).init(allocator),
            .methods = std.StringHashMap(*ast.DefNode).init(allocator),
            .active_methods = std.StringHashMap(void).init(allocator),
        };
    }

    pub fn deinit(self: *Engine) void {
        self.locals.deinit();
        self.methods.deinit();
        self.active_methods.deinit();
        self.arena.deinit();
    }

    pub fn local(self: *const Engine, name: []const u8) ?*Type {
        return self.locals.get(name);
    }

    pub fn infer(self: *Engine, node: ast.Node) error{OutOfMemory}!*Type {
        return self.inferIn(node, &self.locals);
    }

    fn named(self: *Engine, name: []const u8) error{OutOfMemory}!*Type {
        return self.make(.{ .named = .{ .name = name } });
    }

    fn make(self: *Engine, value: Type) error{OutOfMemory}!*Type {
        const out = try self.arena.allocator().create(Type);
        out.* = value;
        return out;
    }

    fn generic(self: *Engine, name: []const u8, args: []const *Type) error{OutOfMemory}!*Type {
        return self.make(.{ .named = .{ .name = name, .arguments = args } });
    }

    fn same(a: *const Type, b: *const Type) bool {
        if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
        switch (a.*) {
            .named => |an| {
                const bn = b.named;
                if (!std.mem.eql(u8, an.name, bn.name) or an.arguments.len != bn.arguments.len) return false;
                for (an.arguments, bn.arguments) |x, y| if (!same(x, y)) return false;
                return true;
            },
            .union_type => |am| {
                const bm = b.union_type;
                if (am.len != bm.len) return false;
                for (am, bm) |x, y| if (!same(x, y)) return false;
                return true;
            },
        }
    }

    fn is(t: *const Type, name: []const u8) bool {
        return switch (t.*) {
            .named => |n| std.mem.eql(u8, n.name, name),
            else => false,
        };
    }

    fn join(self: *Engine, a: *Type, b: *Type) error{OutOfMemory}!*Type {
        if (same(a, b)) return a;
        if (is(a, "Any") or is(b, "Any")) return self.named("Any");
        var members: std.ArrayList(*Type) = .empty;
        for ([_]*Type{ a, b }) |t| {
            switch (t.*) {
                .union_type => |items| for (items) |item| try appendUnique(&members, self.arena.allocator(), item),
                else => try appendUnique(&members, self.arena.allocator(), t),
            }
        }
        return self.make(.{ .union_type = try members.toOwnedSlice(self.arena.allocator()) });
    }

    fn appendUnique(items: *std.ArrayList(*Type), allocator: std.mem.Allocator, t: *Type) error{OutOfMemory}!void {
        for (items.items) |item| if (same(item, t)) return;
        try items.append(allocator, t);
    }

    fn inferIn(self: *Engine, node: ast.Node, scope: *std.StringHashMap(*Type)) error{OutOfMemory}!*Type {
        switch (node) {
            .program => |n| return self.sequence(n.statements, scope),
            .statements => |n| return self.sequence(n.statements, scope),
            .integer_literal => return self.named("Integer"),
            .float_literal => return self.named("Float"),
            .string_literal => return self.named("String"),
            .symbol_literal => return self.named("Symbol"),
            .true_literal, .false_literal => return self.named("Boolean"),
            .nil_literal, .no_op => return self.named("Nil"),
            .local_variable_read => |n| return scope.get(n.name) orelse try self.named("Any"),
            .local_variable_write => |n| {
                const value = try self.inferIn(n.value, scope);
                const result = n.type_annotation orelse value;
                try scope.put(n.name, result);
                return result;
            },
            .assignment => |n| {
                const value = try self.inferIn(n.value, scope);
                if (n.target == .local_variable_read) try scope.put(n.target.local_variable_read.name, value);
                return value;
            },
            .array_literal => |n| {
                var item_type = try self.named("Any");
                if (n.elements.len > 0) {
                    item_type = try self.inferIn(n.elements[0], scope);
                    for (n.elements[1..]) |item| item_type = try self.join(item_type, try self.inferIn(item, scope));
                }
                const args = try self.arena.allocator().alloc(*Type, 1);
                args[0] = item_type;
                return self.generic("Array", args);
            },
            .hash_literal => |n| {
                var key = try self.named("Any");
                var value = try self.named("Any");
                for (n.elements, 0..) |pair, i| {
                    const k = try self.inferIn(pair.key, scope);
                    const v = try self.inferIn(pair.value, scope);
                    if (i == 0) {
                        key = k;
                        value = v;
                    } else {
                        key = try self.join(key, k);
                        value = try self.join(value, v);
                    }
                }
                const args = try self.arena.allocator().alloc(*Type, 2);
                args[0] = key;
                args[1] = value;
                return self.generic("Hash", args);
            },
            .binary => |n| {
                const lhs = try self.inferIn(n.left, scope);
                const rhs = try self.inferIn(n.right, scope);
                return self.binary(n.op, lhs, rhs);
            },
            .unary => |n| {
                const operand = try self.inferIn(n.operand, scope);
                return if (n.op == .not) self.named("Boolean") else if (is(operand, "Integer") or is(operand, "Float")) operand else self.named("Any");
            },
            .index => |n| {
                const obj = try self.inferIn(n.object, scope);
                _ = try self.inferIn(n.index, scope);
                return self.element(obj, if (is(obj, "Hash")) 1 else 0);
            },
            .range => |n| {
                const start = try self.inferIn(n.start, scope);
                _ = try self.inferIn(n.end, scope);
                const args = try self.arena.allocator().alloc(*Type, 1);
                args[0] = start;
                return self.generic("Range", args);
            },
            .call => |n| return self.call(n, scope),
            .block => |n| return self.block(n, &.{}, scope),
            .def => |n| {
                try self.methods.put(n.name, n);
                return self.named("Nil");
            },
            .return_node => |n| return if (n.value) |v| self.inferIn(v, scope) else self.named("Nil"),
            .if_node => |n| {
                _ = try self.inferIn(n.condition, scope);
                var result = try self.inferIn(n.then_branch, scope);
                for (n.elsif_branches) |branch| {
                    _ = try self.inferIn(branch.condition, scope);
                    result = try self.join(result, try self.inferIn(branch.body, scope));
                }
                result = try self.join(result, if (n.else_branch) |b| try self.inferIn(b, scope) else try self.named("Nil"));
                return result;
            },
            .unless_node => |n| {
                _ = try self.inferIn(n.condition, scope);
                return self.join(try self.inferIn(n.then_branch, scope), if (n.else_branch) |b| try self.inferIn(b, scope) else try self.named("Nil"));
            },
            .and_node => |n| return self.join(try self.inferIn(n.left, scope), try self.inferIn(n.right, scope)),
            .or_node => |n| return self.join(try self.inferIn(n.left, scope), try self.inferIn(n.right, scope)),
            .while_node => |n| {
                _ = try self.inferIn(n.condition, scope);
                _ = try self.inferIn(n.body, scope);
                return self.named("Nil");
            },
            .for_node => |n| {
                _ = try self.inferIn(n.iterable, scope);
                _ = try self.inferIn(n.body, scope);
                return self.named("Nil");
            },
            .class_def => |n| {
                _ = try self.inferIn(n.body, scope);
                return self.named("Nil");
            },
            .module_def => |n| {
                _ = try self.inferIn(n.body, scope);
                return self.named("Nil");
            },
            else => return self.named("Any"),
        }
    }

    fn sequence(self: *Engine, nodes: []ast.Node, scope: *std.StringHashMap(*Type)) error{OutOfMemory}!*Type {
        // Register declarations first, so a call may precede its definition.
        for (nodes) |node| if (node == .def) try self.methods.put(node.def.name, node.def);
        var result = try self.named("Nil");
        for (nodes) |node| result = try self.inferIn(node, scope);
        return result;
    }

    fn binary(self: *Engine, op: ast.BinOp, lhs: *Type, rhs: *Type) error{OutOfMemory}!*Type {
        switch (op) {
            .eq, .neq, .lt, .gt, .leq, .geq, .and_, .or_ => return self.named("Boolean"),
            .add => if (is(lhs, "String") and is(rhs, "String")) return self.named("String"),
            else => {},
        }
        if (is(lhs, "Integer") and is(rhs, "Integer")) return self.named("Integer");
        if ((is(lhs, "Integer") or is(lhs, "Float")) and (is(rhs, "Integer") or is(rhs, "Float"))) return self.named("Float");
        return self.named("Any");
    }

    fn element(self: *Engine, t: *Type, index: usize) error{OutOfMemory}!*Type {
        if (t.* == .named and index < t.named.arguments.len) return t.named.arguments[index];
        return self.named("Any");
    }

    fn block(self: *Engine, node: *ast.BlockNode, params: []const *Type, outer: *std.StringHashMap(*Type)) error{OutOfMemory}!*Type {
        var scope = try cloneScope(outer);
        defer scope.deinit();
        for (node.params, 0..) |param, i| {
            const t = param.type_annotation orelse if (i < params.len) params[i] else try self.named("Any");
            try scope.put(param.name, t);
        }
        return self.inferIn(node.body, &scope);
    }

    fn cloneScope(scope: *std.StringHashMap(*Type)) error{OutOfMemory}!std.StringHashMap(*Type) {
        var clone = std.StringHashMap(*Type).init(scope.allocator);
        errdefer clone.deinit();
        var it = scope.iterator();
        while (it.next()) |entry| try clone.put(entry.key_ptr.*, entry.value_ptr.*);
        return clone;
    }

    fn call(self: *Engine, node: *ast.CallNode, scope: *std.StringHashMap(*Type)) error{OutOfMemory}!*Type {
        const receiver = if (node.receiver) |r| try self.inferIn(r, scope) else null;
        const args = try self.arena.allocator().alloc(*Type, node.args.len);
        for (node.args, 0..) |arg, i| args[i] = try self.inferIn(arg, scope);

        if (receiver) |recv| {
            if (node.block) |block_node| {
                if (block_node == .block) {
                    if (is(recv, "Array") and (std.mem.eql(u8, node.method, "each") or std.mem.eql(u8, node.method, "map"))) {
                        const params = [_]*Type{try self.element(recv, 0)};
                        const result = try self.block(block_node.block, &params, scope);
                        if (std.mem.eql(u8, node.method, "each")) return recv;
                        const types = try self.arena.allocator().alloc(*Type, 1);
                        types[0] = result;
                        return self.generic("Array", types);
                    }
                    if (is(recv, "Hash") and std.mem.eql(u8, node.method, "each")) {
                        const params = [_]*Type{ try self.element(recv, 0), try self.element(recv, 1) };
                        _ = try self.block(block_node.block, &params, scope);
                        return recv;
                    }
                    if (is(recv, "Integer") and std.mem.eql(u8, node.method, "times")) {
                        const params = [_]*Type{try self.named("Integer")};
                        _ = try self.block(block_node.block, &params, scope);
                        return recv;
                    }
                }
            }
            if (std.mem.eql(u8, node.method, "to_s")) return self.named("String");
            if (std.mem.eql(u8, node.method, "to_i")) return self.named("Integer");
            if (std.mem.eql(u8, node.method, "length") or std.mem.eql(u8, node.method, "size")) return self.named("Integer");
            if (std.mem.eql(u8, node.method, "first") or std.mem.eql(u8, node.method, "last")) return self.element(recv, 0);
            if (std.mem.eql(u8, node.method, "[]")) return self.element(recv, if (is(recv, "Hash")) 1 else 0);
            if (is(recv, "Hash") and std.mem.eql(u8, node.method, "fetch")) return self.element(recv, 1);
        } else if (self.methods.get(node.method)) |method| {
            if (self.active_methods.contains(node.method)) return self.named("Any");
            try self.active_methods.put(node.method, {});
            defer _ = self.active_methods.remove(node.method);
            var method_scope = std.StringHashMap(*Type).init(scope.allocator);
            defer method_scope.deinit();
            var variables = std.StringHashMap(*Type).init(scope.allocator);
            defer variables.deinit();
            for (method.params, 0..) |param, i| {
                const actual = if (i < args.len) args[i] else if (param.default_value) |d| try self.inferIn(d, scope) else try self.named("Any");
                if (param.type_annotation) |annotation| try self.bindVariables(annotation, actual, &variables);
                try method_scope.put(param.name, if (param.type_annotation) |annotation| try self.substitute(annotation, &variables) else actual);
            }
            const body = try self.inferIn(method.body, &method_scope);
            return if (method.return_type) |annotation| self.substitute(annotation, &variables) else body;
        }
        if (node.block) |block_node| {
            if (block_node == .block) _ = try self.block(block_node.block, &.{}, scope);
        }
        return self.named("Any");
    }

    fn bindVariables(self: *Engine, pattern: *Type, actual: *Type, variables: *std.StringHashMap(*Type)) error{OutOfMemory}!void {
        switch (pattern.*) {
            .named => |p| {
                if (p.arguments.len == 0 and p.name.len == 1 and p.name[0] >= 'A' and p.name[0] <= 'Z') {
                    if (variables.get(p.name)) |old| {
                        try variables.put(p.name, try self.join(old, actual));
                    } else try variables.put(p.name, actual);
                } else if (actual.* == .named and std.mem.eql(u8, p.name, actual.named.name) and p.arguments.len == actual.named.arguments.len) {
                    for (p.arguments, actual.named.arguments) |x, y| try self.bindVariables(x, y, variables);
                }
            },
            else => {},
        }
    }

    fn substitute(self: *Engine, pattern: *Type, variables: *std.StringHashMap(*Type)) error{OutOfMemory}!*Type {
        switch (pattern.*) {
            .named => |p| {
                if (p.arguments.len == 0) return variables.get(p.name) orelse pattern;
                const args = try self.arena.allocator().alloc(*Type, p.arguments.len);
                for (p.arguments, 0..) |arg, i| args[i] = try self.substitute(arg, variables);
                return self.generic(p.name, args);
            },
            .union_type => |items| {
                var result = try self.substitute(items[0], variables);
                for (items[1..]) |item| result = try self.join(result, try self.substitute(item, variables));
                return result;
            },
        }
    }
};

test "assignment and expression inference" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    var engine = Engine.init(std.testing.allocator);
    defer engine.deinit();
    const a = tree.toArena();
    const assign = ast.makeNode(a, ast.LocalVariableWriteNode{
        .loc = .none(),
        .name = "x",
        .value = ast.makeInteger(a, 10),
    });
    const read = ast.makeNode(a, ast.LocalVariableReadNode{ .loc = .none(), .name = "x" });
    const sum = ast.makeBinary(a, .add, read, ast.makeInteger(a, 2));
    const statements = a.alloc(ast.Node, 2);
    statements[0] = assign;
    statements[1] = sum;
    const program = ast.makeProgram(a, statements);
    try std.testing.expect(Engine.is(try engine.infer(program), "Integer"));
    try std.testing.expect(Engine.is(engine.local("x").?, "Integer"));
    try std.testing.expect(Engine.is(try engine.infer(ast.makeBinary(a, .div, sum, ast.makeFloat(a, 2.0))), "Float"));
    const to_s = ast.makeNode(a, ast.CallNode{ .loc = .none(), .receiver = read, .method = "to_s", .args = &.{}, .block = null });
    try std.testing.expect(Engine.is(try engine.infer(to_s), "String"));
}

test "collection element and block parameter inference" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    var engine = Engine.init(std.testing.allocator);
    defer engine.deinit();
    const a = tree.toArena();
    const elements = a.alloc(ast.Node, 2);
    elements[0] = ast.makeInteger(a, 1);
    elements[1] = ast.makeInteger(a, 2);
    const array = ast.makeArray(a, elements);
    const param = ast.ParameterNode{ .loc = .none(), .name = "n", .default_value = null, .kind = .positional };
    const read = ast.makeNode(a, ast.LocalVariableReadNode{ .loc = .none(), .name = "n" });
    const body = read;
    const block_params = a.alloc(ast.ParameterNode, 1);
    block_params[0] = param;
    const block_node = ast.makeNode(a, ast.BlockNode{ .loc = .none(), .params = block_params, .body = body });
    const call_node = ast.makeNode(a, ast.CallNode{ .loc = .none(), .receiver = array, .method = "map", .args = &.{}, .block = block_node });
    const result = try engine.infer(call_node);
    try std.testing.expect(Engine.is(result, "Array"));
    try std.testing.expect(Engine.is(result.named.arguments[0], "Integer"));
    try std.testing.expect(engine.local("n") == null);
}

test "generic method binds type variable from argument" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    var engine = Engine.init(std.testing.allocator);
    defer engine.deinit();
    const a = tree.toArena();
    const type_var = try engine.named("T");
    const parameter = ast.ParameterNode{ .loc = .none(), .name = "value", .default_value = null, .kind = .positional, .type_annotation = type_var };
    const read = ast.makeNode(a, ast.LocalVariableReadNode{ .loc = .none(), .name = "value" });
    const method_params = a.alloc(ast.ParameterNode, 1);
    method_params[0] = parameter;
    const method = ast.makeNode(a, ast.DefNode{ .loc = .none(), .name = "identity", .params = method_params, .body = read, .return_type = type_var });
    const int_args = a.alloc(ast.Node, 1);
    int_args[0] = ast.makeInteger(a, 7);
    const string_args = a.alloc(ast.Node, 1);
    string_args[0] = ast.makeString(a, "hi");
    const call_int = ast.makeNode(a, ast.CallNode{ .loc = .none(), .receiver = null, .method = "identity", .args = int_args, .block = null });
    const call_string = ast.makeNode(a, ast.CallNode{ .loc = .none(), .receiver = null, .method = "identity", .args = string_args, .block = null });
    _ = try engine.infer(method);
    try std.testing.expect(Engine.is(try engine.infer(call_int), "Integer"));
    try std.testing.expect(Engine.is(try engine.infer(call_string), "String"));
}

test "unannotated method return follows its argument" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    var engine = Engine.init(std.testing.allocator);
    defer engine.deinit();
    const a = tree.toArena();
    const params = a.alloc(ast.ParameterNode, 1);
    params[0] = .{ .loc = .none(), .name = "item", .default_value = null, .kind = .positional };
    const body = ast.makeNode(a, ast.LocalVariableReadNode{ .loc = .none(), .name = "item" });
    const method = ast.makeNode(a, ast.DefNode{ .loc = .none(), .name = "echo", .params = params, .body = body });
    const args = a.alloc(ast.Node, 1);
    args[0] = ast.makeString(a, "hello");
    const call_node = ast.makeNode(a, ast.CallNode{ .loc = .none(), .receiver = null, .method = "echo", .args = args, .block = null });
    const statements = a.alloc(ast.Node, 2);
    statements[0] = call_node;
    statements[1] = method;
    _ = try engine.infer(ast.makeProgram(a, statements));
    try std.testing.expect(Engine.is(try engine.infer(call_node), "String"));
    try std.testing.expect(engine.local("item") == null);
}
