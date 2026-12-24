//! Conservative whole-unit type and call summaries for native specialization.
//! Unknown values remain dynamic; consumers must guard every native operation.
const std = @import("std");
const ast = @import("ast");

/// `union_type` means two or more distinct known primitive types. It is
/// deliberately not decomposed: native consumers must treat it as dynamic.
pub const Type = enum { bottom, unknown, integer, float, string, symbol, boolean, nil, union_type };
pub const CallTarget = union(enum) { known: []const u8, unknown };
pub const CallSite = struct { node: *ast.CallNode, target: CallTarget };
pub const Binding = struct { name: []const u8, ty: Type, captured: bool = false };

pub const Analysis = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    methods: std.StringHashMap(*ast.DefNode),
    method_returns: std.StringHashMap(Type),
    method_arguments: std.StringHashMap([]Type),
    expression_types: std.AutoHashMap(usize, Type),
    calls: std.ArrayList(CallSite) = .empty,
    constants: std.StringHashMap(Type),
    bindings: std.ArrayList(Binding) = .empty,
    dynamic_operations: std.ArrayList(*ast.CallNode) = .empty,
    widenings: usize = 0,
    changed: bool = false,

    pub fn init(allocator: std.mem.Allocator) Analysis {
        return .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator), .methods = std.StringHashMap(*ast.DefNode).init(allocator), .method_returns = std.StringHashMap(Type).init(allocator), .method_arguments = std.StringHashMap([]Type).init(allocator), .expression_types = std.AutoHashMap(usize, Type).init(allocator), .constants = std.StringHashMap(Type).init(allocator) };
    }
    pub fn deinit(self: *Analysis) void {
        self.methods.deinit();
        self.method_returns.deinit();
        self.method_arguments.deinit();
        self.expression_types.deinit();
        self.constants.deinit();
        self.calls.deinit(self.allocator);
        self.bindings.deinit(self.allocator);
        self.dynamic_operations.deinit(self.allocator);
        self.arena.deinit();
    }
    pub fn expressionType(self: *const Analysis, node: ast.Node) Type {
        return self.expression_types.get(@intFromPtr(nodePtr(node))) orelse .unknown;
    }
    pub fn analyze(self: *Analysis, root: ast.Node) !void {
        try self.collectMethods(root);
        // Monotone return summaries converge quickly for finite unions. A hard
        // cap is a final safety net; exceeding it widens every summary.
        var top = std.StringHashMap(Type).init(self.allocator);
        defer top.deinit();
        _ = try self.eval(root, &top, null);
        var changed = true;
        var rounds: usize = 0;
        while (changed and rounds < self.methods.count() * 8 + 8) : (rounds += 1) {
            changed = false;
            self.changed = false;
            self.calls.clearRetainingCapacity();
            var it = self.methods.iterator();
            while (it.next()) |entry| {
                var scope = std.StringHashMap(Type).init(self.allocator);
                defer scope.deinit();
                const params = self.method_arguments.get(entry.key_ptr.*) orelse &.{};
                for (entry.value_ptr.*.params, 0..) |param, i| try scope.put(param.name, if (i < params.len) params[i] else .unknown);
                var outer_it = top.iterator();
                while (outer_it.next()) |binding| try scope.put(binding.key_ptr.*, binding.value_ptr.*);
                const inferred = try self.eval(entry.value_ptr.*.body, &scope, entry.key_ptr.*);
                const old = self.method_returns.get(entry.key_ptr.*) orelse .bottom;
                const joined = join(old, inferred);
                if (joined != old) {
                    try self.method_returns.put(entry.key_ptr.*, joined);
                    changed = true;
                }
            }
            changed = changed or self.changed;
        }
        if (changed) {
            self.widenings += 1;
            var it = self.method_returns.iterator();
            while (it.next()) |e| e.value_ptr.* = .unknown;
        }
        self.calls.clearRetainingCapacity();
        self.dynamic_operations.clearRetainingCapacity();
        var final_methods = self.methods.iterator();
        while (final_methods.next()) |entry| {
            var scope = std.StringHashMap(Type).init(self.allocator);
            defer scope.deinit();
            const params = self.method_arguments.get(entry.key_ptr.*) orelse &.{};
            for (entry.value_ptr.*.params, 0..) |param, i| try scope.put(param.name, if (i < params.len) params[i] else .unknown);
            var outer_it = top.iterator();
            while (outer_it.next()) |binding| try scope.put(binding.key_ptr.*, binding.value_ptr.*);
            _ = try self.eval(entry.value_ptr.*.body, &scope, entry.key_ptr.*);
        }
        _ = try self.eval(root, &top, null);
    }
    fn collectMethods(self: *Analysis, node: ast.Node) anyerror!void {
        switch (node) {
            .program => |n| for (n.statements) |s| try self.collectMethods(s),
            .statements => |n| for (n.statements) |s| try self.collectMethods(s),
            .def => |n| {
                try self.methods.put(n.name, n);
                try self.method_returns.put(n.name, .bottom);
                const initial = try self.arena.allocator().alloc(Type, n.params.len);
                @memset(initial, .bottom);
                try self.method_arguments.put(n.name, initial);
                try self.collectMethods(n.body);
            },
            .class_def => |n| try self.collectMethods(n.body),
            .module_def => |n| try self.collectMethods(n.body),
            .if_node => |n| {
                try self.collectMethods(n.then_branch);
                if (n.else_branch) |b| try self.collectMethods(b);
                for (n.elsif_branches) |e| try self.collectMethods(e.body);
            },
            .block => |n| try self.collectMethods(n.body),
            else => {},
        }
    }
    fn eval(self: *Analysis, node: ast.Node, scope: ?*std.StringHashMap(Type), owner: ?[]const u8) anyerror!Type {
        const t: Type = switch (node) {
            .integer_literal => .integer,
            .float_literal => .float,
            .string_literal => .string,
            .symbol_literal => .symbol,
            .true_literal, .false_literal => .boolean,
            .nil_literal, .no_op => .nil,
            .local_variable_read => |n| if (scope) |s| s.get(n.name) orelse .unknown else .unknown,
            .local_variable_write => |n| blk: {
                const v = try self.eval(n.value, scope, owner);
                if (scope) |s| {
                    const old = s.get(n.name) orelse .bottom;
                    const merged = join(old, v);
                    try s.put(n.name, merged);
                    try self.recordBinding(n.name, merged, false);
                    break :blk merged;
                }
                break :blk v;
            },
            .constant_write => |n| blk: {
                const v = try self.eval(n.value, scope, owner);
                const old = self.constants.get(n.name) orelse .bottom;
                try self.constants.put(n.name, join(old, v));
                break :blk v;
            },
            .constant_read => |n| self.constants.get(n.name) orelse .unknown,
            .binary => |n| blk: {
                const l = try self.eval(n.left, scope, owner);
                const r = try self.eval(n.right, scope, owner);
                if (n.op == .eq or n.op == .neq or n.op == .lt or n.op == .gt or n.op == .leq or n.op == .geq or n.op == .and_ or n.op == .or_) break :blk .boolean;
                break :blk if (l == r and l == .integer) .integer else if (l == r and l == .float) .float else if (l == .unknown or r == .unknown or l == .bottom or r == .bottom) .unknown else .union_type;
            },
            .unary => |n| try self.eval(n.operand, scope, owner),
            .call => |n| blk: {
                if (n.receiver) |receiver| _ = try self.eval(receiver, scope, owner);
                const args = try self.arena.allocator().alloc(Type, n.args.len);
                for (n.args, 0..) |a, i| args[i] = try self.eval(a, scope, owner);
                if (n.block_arg) |block_arg| _ = try self.eval(block_arg, scope, owner);
                if (n.receiver == null and self.methods.contains(n.method)) {
                    try self.calls.append(self.allocator, .{ .node = n, .target = .{ .known = n.method } });
                    const old_args = self.method_arguments.get(n.method).?;
                    const next_args = try self.arena.allocator().alloc(Type, old_args.len);
                    for (old_args, 0..) |old, i| {
                        next_args[i] = join(old, if (i < args.len) args[i] else .unknown);
                        if (next_args[i] != old) self.changed = true;
                    }
                    try self.method_arguments.put(n.method, next_args);
                    break :blk self.method_returns.get(n.method) orelse .unknown;
                }
                try self.calls.append(self.allocator, .{ .node = n, .target = .unknown });
                try self.dynamic_operations.append(self.allocator, n);
                break :blk .unknown;
            },
            .program => |n| try self.evalSeq(n.statements, scope, owner),
            .statements => |n| try self.evalSeq(n.statements, scope, owner),
            .def => .nil,
            .if_node => |n| blk: {
                _ = try self.eval(n.condition, scope, owner);
                var result = join(try self.eval(n.then_branch, scope, owner), if (n.else_branch) |e| try self.eval(e, scope, owner) else .nil);
                for (n.elsif_branches) |branch| {
                    _ = try self.eval(branch.condition, scope, owner);
                    result = join(result, try self.eval(branch.body, scope, owner));
                }
                break :blk result;
            },
            .unless_node => |n| blk: {
                _ = try self.eval(n.condition, scope, owner);
                break :blk join(try self.eval(n.then_branch, scope, owner), if (n.else_branch) |e| try self.eval(e, scope, owner) else .nil);
            },
            .while_node => |n| blk: {
                _ = try self.eval(n.condition, scope, owner);
                _ = try self.eval(n.body, scope, owner);
                break :blk .unknown;
            },
            .for_node => |n| blk: {
                const iter = try self.eval(n.iterable, scope, owner);
                for (n.vars) |v| if (scope) |s| try s.put(v.name, .unknown);
                _ = try self.eval(n.body, scope, owner);
                break :blk iter;
            },
            .hash_literal => |n| blk: {
                for (n.elements) |e| {
                    _ = try self.eval(e.key, scope, owner);
                    _ = try self.eval(e.value, scope, owner);
                }
                break :blk .unknown;
            },
            .index => |n| blk: {
                _ = try self.eval(n.object, scope, owner);
                _ = try self.eval(n.index, scope, owner);
                break :blk .unknown;
            },
            .range => |n| blk: {
                _ = try self.eval(n.start, scope, owner);
                _ = try self.eval(n.end, scope, owner);
                break :blk .unknown;
            },
            .splat => |n| try self.eval(n.value, scope, owner),
            .instance_variable_write => |n| try self.eval(n.value, scope, owner),
            .class_variable_write => |n| try self.eval(n.value, scope, owner),
            .global_variable_write => |n| try self.eval(n.value, scope, owner),
            .instance_variable_read, .class_variable_read, .global_variable_read, .self, .yield_node, .super_node, .assignment, .multi_write, .op_assign, .and_node, .or_node, .case_node, .when_node, .case_match_node, .begin, .rescue, .ensure, .break_node, .next_node, .redo_node, .retry, .constant_path_write, .alias => .unknown,
            .return_node => |n| if (n.value) |v| try self.eval(v, scope, owner) else .nil,
            .array_literal => |n| blk: {
                for (n.elements) |e| _ = try self.eval(e, scope, owner);
                break :blk .unknown;
            },
            .block => |n| blk: {
                var local = std.StringHashMap(Type).init(self.allocator);
                defer local.deinit();
                if (scope) |outer| {
                    var it = outer.iterator();
                    while (it.next()) |entry| try local.put(entry.key_ptr.*, entry.value_ptr.*);
                }
                for (n.params) |param| try local.put(param.name, .unknown);
                _ = try self.eval(n.body, &local, owner);
                if (scope) |outer| {
                    var it = local.iterator();
                    while (it.next()) |entry| {
                        if (outer.contains(entry.key_ptr.*)) {
                            try outer.put(entry.key_ptr.*, join(outer.get(entry.key_ptr.*).?, entry.value_ptr.*));
                            try self.recordBinding(entry.key_ptr.*, outer.get(entry.key_ptr.*).?, true);
                        }
                    }
                }
                break :blk .unknown;
            },
            else => .unknown,
        };
        try self.expression_types.put(@intFromPtr(nodePtr(node)), t);
        if (owner) |name| if (node == .return_node) {
            const old = self.method_returns.get(name) orelse .unknown;
            try self.method_returns.put(name, join(old, t));
        };
        return t;
    }
    fn evalSeq(self: *Analysis, nodes: []ast.Node, scope: ?*std.StringHashMap(Type), owner: ?[]const u8) anyerror!Type {
        var t: Type = .nil;
        for (nodes) |n| t = try self.eval(n, scope, owner);
        return t;
    }
    fn recordBinding(self: *Analysis, name: []const u8, ty: Type, captured: bool) !void {
        for (self.bindings.items) |*binding| if (std.mem.eql(u8, binding.name, name)) {
            binding.ty = join(binding.ty, ty);
            binding.captured = binding.captured or captured;
            return;
        };
        try self.bindings.append(self.allocator, .{ .name = name, .ty = ty, .captured = captured });
    }
};

fn join(a: Type, b: Type) Type {
    if (a == .bottom) return b;
    if (b == .bottom) return a;
    if (a == b) return a;
    if (a == .unknown or b == .unknown) return .unknown;
    return .union_type;
}
fn nodePtr(node: ast.Node) *anyopaque {
    return switch (node) {
        inline else => |p| @ptrCast(p),
    };
}

test "whole program summaries resolve calls and preserve dynamic unknowns" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    var analysis = Analysis.init(std.testing.allocator);
    defer analysis.deinit();
    const a = tree.toArena();
    const body = ast.makeInteger(a, 4);
    const method = ast.makeNode(a, ast.DefNode{ .loc = .none(), .name = "answer", .params = &.{}, .body = body });
    const call = ast.makeNode(a, ast.CallNode{ .loc = .none(), .method = "answer", .args = &.{}, .receiver = null, .block = null });
    const nodes = a.alloc(ast.Node, 2);
    nodes[0] = method;
    nodes[1] = call;
    try analysis.analyze(ast.makeProgram(a, nodes));
    try std.testing.expectEqual(Type.integer, analysis.expressionType(call));
    try std.testing.expectEqual(@as(usize, 1), analysis.calls.items.len);
    try std.testing.expect(analysis.calls.items[0].target == .known);
}

test "argument and return types propagate through direct calls" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    var analysis = Analysis.init(std.testing.allocator);
    defer analysis.deinit();
    const a = tree.toArena();
    const param = ast.ParameterNode{ .loc = .none(), .name = "x", .default_value = null, .kind = .positional };
    const params = a.alloc(ast.ParameterNode, 1);
    params[0] = param;
    const read = ast.makeNode(a, ast.LocalVariableReadNode{ .loc = .none(), .name = "x" });
    const method = ast.makeNode(a, ast.DefNode{ .loc = .none(), .name = "echo", .params = params, .body = read });
    const args = a.alloc(ast.Node, 1);
    args[0] = ast.makeInteger(a, 7);
    const call = ast.makeNode(a, ast.CallNode{ .loc = .none(), .method = "echo", .args = args, .receiver = null, .block = null });
    const nodes = a.alloc(ast.Node, 2);
    nodes[0] = method;
    nodes[1] = call;
    try analysis.analyze(ast.makeProgram(a, nodes));
    try std.testing.expectEqual(Type.integer, analysis.method_arguments.get("echo").?[0]);
    try std.testing.expectEqual(Type.integer, analysis.method_returns.get("echo").?);
    try std.testing.expectEqual(Type.integer, analysis.expressionType(call));
}

test "recursive calls converge and local writes widen to a union" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    var analysis = Analysis.init(std.testing.allocator);
    defer analysis.deinit();
    const a = tree.toArena();
    const rec = ast.makeNode(a, ast.CallNode{ .loc = .none(), .method = "loop", .args = &.{}, .receiver = null, .block = null });
    const branch = ast.makeNode(a, ast.IfNode{ .loc = .none(), .condition = ast.makeNode(a, ast.TrueNode{ .loc = .none() }), .then_branch = ast.makeInteger(a, 1), .elsif_branches = &.{}, .else_branch = rec });
    const method = ast.makeNode(a, ast.DefNode{ .loc = .none(), .name = "loop", .params = &.{}, .body = branch });
    const first = ast.makeNode(a, ast.LocalVariableWriteNode{ .loc = .none(), .name = "v", .value = ast.makeInteger(a, 1) });
    const second = ast.makeNode(a, ast.LocalVariableWriteNode{ .loc = .none(), .name = "v", .value = ast.makeString(a, "s") });
    const nodes = a.alloc(ast.Node, 3);
    nodes[0] = first;
    nodes[1] = second;
    nodes[2] = method;
    try analysis.analyze(ast.makeProgram(a, nodes));
    try std.testing.expectEqual(Type.union_type, analysis.expressionType(first));
    try std.testing.expectEqual(Type.union_type, analysis.expressionType(second));
    try std.testing.expectEqual(Type.integer, analysis.method_returns.get("loop").?);
}

test "constants retain known types and unknown calls stay dynamic" {
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    var analysis = Analysis.init(std.testing.allocator);
    defer analysis.deinit();
    const a = tree.toArena();
    const constant = ast.makeNode(a, ast.ConstantWriteNode{ .loc = .none(), .name = "VALUE", .value = ast.makeInteger(a, 9) });
    const read = ast.makeNode(a, ast.ConstantReadNode{ .loc = .none(), .name = "VALUE" });
    const dynamic_call = ast.makeNode(a, ast.CallNode{ .loc = .none(), .method = "unknown_method", .args = &.{}, .receiver = null, .block = null });
    const nodes = a.alloc(ast.Node, 3);
    nodes[0] = constant;
    nodes[1] = read;
    nodes[2] = dynamic_call;
    try analysis.analyze(ast.makeProgram(a, nodes));
    try std.testing.expectEqual(Type.integer, analysis.expressionType(read));
    try std.testing.expectEqual(Type.unknown, analysis.expressionType(dynamic_call));
    try std.testing.expectEqual(@as(usize, 1), analysis.dynamic_operations.items.len);
}
