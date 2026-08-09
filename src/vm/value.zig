//! Runtime value system for the Fola tree-walking interpreter.
//!
//! `Value` is the tagged union every expression evaluates to. `Object`/`Class`
//! are intentionally minimal placeholders until `object.zig`/`gc.zig` exist —
//! they carry just enough (`class`, `ivars`) for `typeName()` to work.

const std = @import("std");
const ast = @import("ast");

pub const Class = struct {
    name: []const u8,
    is_module: bool = false,
    superclass: ?*Class = null,
    included_modules: std.ArrayListUnmanaged(*Class) = .empty,
    methods: std.StringHashMapUnmanaged(*UserFunction) = .empty,
    singleton_methods: std.StringHashMapUnmanaged(*UserFunction) = .empty,
    ivars: std.StringHashMapUnmanaged(Value) = .empty,
    /// Owned byte buffers backing synthesized `attr_*` accessors: ivar keys
    /// (e.g. `@x`) and setter method names (e.g. `x=`). Allocated by the
    /// evaluator, freed wholesale in `deinit()`.
    accessor_keys: std.ArrayListUnmanaged([]u8) = .empty,
    /// Synthesized accessor body AST nodes (referenced by the accessor
    /// `UserFunction`s in `methods`). Each variant's pointee is freed in
    /// `deinit()`.
    accessor_bodies: std.ArrayListUnmanaged(ast.Node) = .empty,
    /// Parameter slices for synthesized setter methods. Freed in `deinit()`.
    accessor_params: std.ArrayListUnmanaged([]ast.ParameterNode) = .empty,

    /// Free the accessor support allocations, then the method table,
    /// including every `*UserFunction` it owns.
    pub fn deinit(self: *Class, allocator: std.mem.Allocator) void {
        self.included_modules.deinit(allocator);
        for (self.accessor_keys.items) |key| allocator.free(key);
        self.accessor_keys.deinit(allocator);
        for (self.accessor_bodies.items) |body| switch (body) {
            .instance_variable_read => |node| allocator.destroy(node),
            .instance_variable_write => |node| allocator.destroy(node),
            .local_variable_read => |node| allocator.destroy(node),
            else => unreachable,
        };
        self.accessor_bodies.deinit(allocator);
        for (self.accessor_params.items) |params| allocator.free(params);
        self.accessor_params.deinit(allocator);
        var it = self.methods.valueIterator();
        while (it.next()) |f| allocator.destroy(f.*);
        self.methods.deinit(allocator);
        var singleton_it = self.singleton_methods.valueIterator();
        while (singleton_it.next()) |f| allocator.destroy(f.*);
        self.singleton_methods.deinit(allocator);
        self.ivars.deinit(allocator);
    }
};

pub const Object = struct {
    class: *Class,
    ivars: std.StringHashMapUnmanaged(Value) = .empty,

    pub fn deinit(self: *Object, allocator: std.mem.Allocator) void {
        self.ivars.deinit(allocator);
    }
};

pub const UserFunction = struct {
    name: []const u8,
    params: []const ast.ParameterNode,
    body: ast.Node,
    owner: ?*Class = null,
    kind: ast.MethodKind = .instance,
};

/// A block/closure passed to a method call (e.g. `foo { |x| x * 2 }`).
/// `env` is the lexically-enclosing `env.Environment` captured at the point
/// the block literal was evaluated, stored as `*anyopaque` to avoid a
/// circular import between this module and `env.zig` (which already
/// imports `value.zig` for `Value`/`UserFunction`); callers cast it back
/// via `@ptrCast`/`@alignCast`.
pub const Closure = struct {
    params: []const ast.ParameterNode,
    body: ast.Node,
    env: *anyopaque,
};

pub const BuiltinFunction = *const fn (allocator: std.mem.Allocator, args: []const Value) anyerror!Value;

/// Heap-allocated array element storage. Arrays are reference types: a
/// `*Array` is shared by every `Value` copy that mentions it, so in-place
/// mutation (`push`, `[]=`, `shift`, …) is visible through all aliases,
/// matching Ruby.
pub const Array = std.ArrayList(Value);

/// Heap-allocated hash map storage. Hashes are reference types: a `*Hash`
/// is shared by every `Value` copy that mentions it, so in-place mutation
/// (`[]=`, `delete`, `clear`, `merge!`, …) is visible through all aliases,
/// matching Ruby. Keys are stored as type-preserving encoded byte strings
/// (see `hash.zig`) and `StringArrayHashMap` preserves insertion order, like
/// Ruby's `Hash`.
pub const Hash = struct {
    entries: std.StringArrayHashMapUnmanaged(Value) = .empty,
};

pub const Value = union(enum) {
    integer: i64,
    float: f64,
    string: []const u8,
    symbol: []const u8,
    boolean: bool,
    nil,
    array: *Array,
    hash: *Hash,
    object: *Object,
    class: *Class,
    function: *UserFunction,
    closure: *Closure,
    builtin: BuiltinFunction,

    /// Ruby-like truthiness: only `false` and `nil` are falsy.
    pub fn isTruthy(self: Value) bool {
        return switch (self) {
            .boolean => |b| b,
            .nil => false,
            else => true,
        };
    }

    pub fn typeName(self: Value) []const u8 {
        return switch (self) {
            .integer => "Integer",
            .float => "Float",
            .string => "String",
            .symbol => "Symbol",
            .boolean => "Boolean",
            .nil => "NilClass",
            .array => "Array",
            .hash => "Hash",
            .object => |o| o.class.name,
            .class => |c| if (c.is_module) "Module" else "Class",
            .function => "Proc",
            .closure => "Proc",
            .builtin => "Builtin",
        };
    }

    pub const OpError = error{ TypeMismatch, DivisionByZero, OutOfMemory };

    /// Numeric addition (with int->float promotion) or string concatenation.
    /// String concatenation allocates a new buffer via `allocator`.
    pub fn add(self: Value, other: Value, allocator: std.mem.Allocator) OpError!Value {
        switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| return .{ .integer = a + b },
                .float => |b| return .{ .float = @as(f64, @floatFromInt(a)) + b },
                else => return error.TypeMismatch,
            },
            .float => |a| switch (other) {
                .integer => |b| return .{ .float = a + @as(f64, @floatFromInt(b)) },
                .float => |b| return .{ .float = a + b },
                else => return error.TypeMismatch,
            },
            .string => |a| switch (other) {
                .string => |b| {
                    const buf = try allocator.alloc(u8, a.len + b.len);
                    @memcpy(buf[0..a.len], a);
                    @memcpy(buf[a.len..], b);
                    return .{ .string = buf };
                },
                else => return error.TypeMismatch,
            },
            else => return error.TypeMismatch,
        }
    }

    /// Numeric subtraction, with int->float promotion.
    pub fn sub(self: Value, other: Value) OpError!Value {
        switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| return .{ .integer = a - b },
                .float => |b| return .{ .float = @as(f64, @floatFromInt(a)) - b },
                else => return error.TypeMismatch,
            },
            .float => |a| switch (other) {
                .integer => |b| return .{ .float = a - @as(f64, @floatFromInt(b)) },
                .float => |b| return .{ .float = a - b },
                else => return error.TypeMismatch,
            },
            else => return error.TypeMismatch,
        }
    }

    /// Numeric multiplication, with int->float promotion.
    pub fn mul(self: Value, other: Value) OpError!Value {
        switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| return .{ .integer = a * b },
                .float => |b| return .{ .float = @as(f64, @floatFromInt(a)) * b },
                else => return error.TypeMismatch,
            },
            .float => |a| switch (other) {
                .integer => |b| return .{ .float = a * @as(f64, @floatFromInt(b)) },
                .float => |b| return .{ .float = a * b },
                else => return error.TypeMismatch,
            },
            else => return error.TypeMismatch,
        }
    }

    /// Numeric division, with int->float promotion. Division by zero is a
    /// `DivisionByZero` error for both integer and float operands, rather
    /// than silently producing an IEEE infinity/NaN.
    pub fn div(self: Value, other: Value) OpError!Value {
        switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| {
                    if (b == 0) return error.DivisionByZero;
                    return .{ .integer = @divTrunc(a, b) };
                },
                .float => |b| {
                    if (b == 0) return error.DivisionByZero;
                    return .{ .float = @as(f64, @floatFromInt(a)) / b };
                },
                else => return error.TypeMismatch,
            },
            .float => |a| switch (other) {
                .integer => |b| {
                    if (b == 0) return error.DivisionByZero;
                    return .{ .float = a / @as(f64, @floatFromInt(b)) };
                },
                .float => |b| {
                    if (b == 0) return error.DivisionByZero;
                    return .{ .float = a / b };
                },
                else => return error.TypeMismatch,
            },
            else => return error.TypeMismatch,
        }
    }

    /// Numeric modulo, with int->float promotion. Division by zero is a
    /// `DivisionByZero` error.
    pub fn mod(self: Value, other: Value) OpError!Value {
        switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| {
                    if (b == 0) return error.DivisionByZero;
                    return .{ .integer = @mod(a, b) };
                },
                .float => |b| {
                    if (b == 0) return error.DivisionByZero;
                    return .{ .float = @mod(@as(f64, @floatFromInt(a)), b) };
                },
                else => return error.TypeMismatch,
            },
            .float => |a| switch (other) {
                .integer => |b| {
                    if (b == 0) return error.DivisionByZero;
                    return .{ .float = @mod(a, @as(f64, @floatFromInt(b))) };
                },
                .float => |b| {
                    if (b == 0) return error.DivisionByZero;
                    return .{ .float = @mod(a, b) };
                },
                else => return error.TypeMismatch,
            },
            else => return error.TypeMismatch,
        }
    }

    /// Exponentiation. Integer base raised to a non-negative integer exponent
    /// stays an integer; any float operand or a negative integer exponent
    /// promotes the whole computation to float.
    pub fn pow(self: Value, other: Value) OpError!Value {
        switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| {
                    if (b < 0) return .{ .float = std.math.pow(f64, @floatFromInt(a), @floatFromInt(b)) };
                    var result: i64 = 1;
                    var exp = b;
                    while (exp > 0) : (exp -= 1) result *= a;
                    return .{ .integer = result };
                },
                .float => |b| return .{ .float = std.math.pow(f64, @floatFromInt(a), b) },
                else => return error.TypeMismatch,
            },
            .float => |a| switch (other) {
                .integer => |b| return .{ .float = std.math.pow(f64, a, @floatFromInt(b)) },
                .float => |b| return .{ .float = std.math.pow(f64, a, b) },
                else => return error.TypeMismatch,
            },
            else => return error.TypeMismatch,
        }
    }

    /// Bitwise AND. Integers only.
    pub fn bitwiseAnd(self: Value, other: Value) OpError!Value {
        return switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| .{ .integer = a & b },
                else => error.TypeMismatch,
            },
            else => error.TypeMismatch,
        };
    }

    /// Bitwise OR. Integers only.
    pub fn bitwiseOr(self: Value, other: Value) OpError!Value {
        return switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| .{ .integer = a | b },
                else => error.TypeMismatch,
            },
            else => error.TypeMismatch,
        };
    }

    /// Bitwise XOR. Integers only.
    pub fn bitwiseXor(self: Value, other: Value) OpError!Value {
        return switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| .{ .integer = a ^ b },
                else => error.TypeMismatch,
            },
            else => error.TypeMismatch,
        };
    }

    /// Left shift. Integers only.
    pub fn lshift(self: Value, other: Value) OpError!Value {
        return switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| .{ .integer = a << @intCast(b) },
                else => error.TypeMismatch,
            },
            else => error.TypeMismatch,
        };
    }

    /// Right shift. Integers only.
    pub fn rshift(self: Value, other: Value) OpError!Value {
        return switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| .{ .integer = a >> @intCast(b) },
                else => error.TypeMismatch,
            },
            else => error.TypeMismatch,
        };
    }

    /// Structural equality. Numeric types compare across int/float. Objects
    /// and functions compare by identity (pointer equality).
    pub fn equals(self: Value, other: Value) bool {
        return switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| a == b,
                .float => |b| @as(f64, @floatFromInt(a)) == b,
                else => false,
            },
            .float => |a| switch (other) {
                .integer => |b| a == @as(f64, @floatFromInt(b)),
                .float => |b| a == b,
                else => false,
            },
            .string => |a| switch (other) {
                .string => |b| std.mem.eql(u8, a, b),
                else => false,
            },
            .symbol => |a| switch (other) {
                .symbol => |b| std.mem.eql(u8, a, b),
                else => false,
            },
            .boolean => |a| switch (other) {
                .boolean => |b| a == b,
                else => false,
            },
            .nil => other == .nil,
            .object => |a| switch (other) {
                .object => |b| a == b,
                else => false,
            },
            .class => |a| switch (other) {
                .class => |b| a == b,
                else => false,
            },
            .function => |a| switch (other) {
                .function => |b| a == b,
                else => false,
            },
            .closure => |a| switch (other) {
                .closure => |b| a == b,
                else => false,
            },
            .builtin => |a| switch (other) {
                .builtin => |b| a == b,
                else => false,
            },
            .array => |a| switch (other) {
                .array => |b| a == b,
                else => false,
            },
            .hash => |a| switch (other) {
                .hash => |b| a == b,
                else => false,
            },
        };
    }

    /// Numeric (cross int/float) or lexicographic string ordering.
    pub fn compare(self: Value, other: Value) error{Incomparable}!std.math.Order {
        switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| return std.math.order(a, b),
                .float => |b| return std.math.order(@as(f64, @floatFromInt(a)), b),
                else => return error.Incomparable,
            },
            .float => |a| switch (other) {
                .integer => |b| return std.math.order(a, @as(f64, @floatFromInt(b))),
                .float => |b| return std.math.order(a, b),
                else => return error.Incomparable,
            },
            .string => |a| switch (other) {
                .string => |b| return std.mem.order(u8, a, b),
                else => return error.Incomparable,
            },
            else => return error.Incomparable,
        }
    }
};

test "isTruthy: only false and nil are falsy" {
    var list: Array = .empty;
    var hash: Hash = .{};
    try std.testing.expect(!(Value{ .boolean = false }).isTruthy());
    try std.testing.expect(!(Value{ .nil = {} }).isTruthy());
    try std.testing.expect((Value{ .boolean = true }).isTruthy());
    try std.testing.expect((Value{ .integer = 0 }).isTruthy());
    try std.testing.expect((Value{ .string = "" }).isTruthy());
    try std.testing.expect((Value{ .array = &list }).isTruthy());
    try std.testing.expect((Value{ .hash = &hash }).isTruthy());
}

test "typeName: all variants" {
    var class = Class{ .name = "Widget" };
    var object = Object{ .class = &class };
    var func = UserFunction{ .name = "f", .params = &.{}, .body = undefined };
    const builtin: BuiltinFunction = struct {
        fn call(allocator: std.mem.Allocator, args: []const Value) anyerror!Value {
            _ = allocator;
            _ = args;
            return Value{ .nil = {} };
        }
    }.call;

    try std.testing.expectEqualStrings("Integer", (Value{ .integer = 1 }).typeName());
    try std.testing.expectEqualStrings("Float", (Value{ .float = 1.0 }).typeName());
    try std.testing.expectEqualStrings("String", (Value{ .string = "s" }).typeName());
    try std.testing.expectEqualStrings("Symbol", (Value{ .symbol = "s" }).typeName());
    try std.testing.expectEqualStrings("Boolean", (Value{ .boolean = true }).typeName());
    var list: Array = .empty;
    var hash: Hash = .{};
    try std.testing.expectEqualStrings("NilClass", (Value{ .nil = {} }).typeName());
    try std.testing.expectEqualStrings("Array", (Value{ .array = &list }).typeName());
    try std.testing.expectEqualStrings("Hash", (Value{ .hash = &hash }).typeName());
    try std.testing.expectEqualStrings("Widget", (Value{ .object = &object }).typeName());
    try std.testing.expectEqualStrings("Class", (Value{ .class = &class }).typeName());
    try std.testing.expectEqualStrings("Proc", (Value{ .function = &func }).typeName());
    try std.testing.expectEqualStrings("Builtin", (Value{ .builtin = builtin }).typeName());
}

test "add: integer + integer" {
    const result = try (Value{ .integer = 2 }).add(.{ .integer = 3 }, std.testing.allocator);
    try std.testing.expectEqual(@as(i64, 5), result.integer);
}

test "add: integer + float promotes to float" {
    const result = try (Value{ .integer = 2 }).add(.{ .float = 1.5 }, std.testing.allocator);
    try std.testing.expectEqual(@as(f64, 3.5), result.float);
}

test "add: string concatenation allocates a new buffer" {
    const result = try (Value{ .string = "foo" }).add(.{ .string = "bar" }, std.testing.allocator);
    defer std.testing.allocator.free(result.string);
    try std.testing.expectEqualStrings("foobar", result.string);
}

test "add: mismatched types return TypeMismatch" {
    const result = (Value{ .integer = 1 }).add(.{ .string = "s" }, std.testing.allocator);
    try std.testing.expectError(error.TypeMismatch, result);
}

test "sub: integer - integer and integer - float promotion" {
    try std.testing.expectEqual(@as(i64, 2), (try (Value{ .integer = 5 }).sub(.{ .integer = 3 })).integer);
    try std.testing.expectEqual(@as(f64, 3.5), (try (Value{ .integer = 5 }).sub(.{ .float = 1.5 })).float);
}

test "mul: integer * integer and integer * float promotion" {
    try std.testing.expectEqual(@as(i64, 15), (try (Value{ .integer = 5 }).mul(.{ .integer = 3 })).integer);
    try std.testing.expectEqual(@as(f64, 7.5), (try (Value{ .integer = 5 }).mul(.{ .float = 1.5 })).float);
}

test "div: integer / integer truncates, promotes with float operand" {
    try std.testing.expectEqual(@as(i64, 2), (try (Value{ .integer = 7 }).div(.{ .integer = 3 })).integer);
    try std.testing.expectEqual(@as(f64, 2.0), (try (Value{ .integer = 5 }).div(.{ .float = 2.5 })).float);
}

test "div: division by zero returns DivisionByZero" {
    try std.testing.expectError(error.DivisionByZero, (Value{ .integer = 1 }).div(.{ .integer = 0 }));
    try std.testing.expectError(error.DivisionByZero, (Value{ .float = 1.0 }).div(.{ .float = 0.0 }));
}

test "mod: integer % integer, and mod by zero returns DivisionByZero" {
    try std.testing.expectEqual(@as(i64, 1), (try (Value{ .integer = 7 }).mod(.{ .integer = 3 })).integer);
    try std.testing.expectError(error.DivisionByZero, (Value{ .integer = 1 }).mod(.{ .integer = 0 }));
}

test "pow: integer ** integer stays integer, negative/float promotes" {
    try std.testing.expectEqual(@as(i64, 8), (try (Value{ .integer = 2 }).pow(.{ .integer = 3 })).integer);
    try std.testing.expectEqual(@as(f64, 0.5), (try (Value{ .integer = 2 }).pow(.{ .integer = -1 })).float);
}

test "bitwise ops: and/or/xor/shifts on integers, TypeMismatch otherwise" {
    try std.testing.expectEqual(@as(i64, 0b1000), (try (Value{ .integer = 0b1100 }).bitwiseAnd(.{ .integer = 0b1001 })).integer);
    try std.testing.expectEqual(@as(i64, 0b1101), (try (Value{ .integer = 0b1100 }).bitwiseOr(.{ .integer = 0b0001 })).integer);
    try std.testing.expectEqual(@as(i64, 0b0101), (try (Value{ .integer = 0b1100 }).bitwiseXor(.{ .integer = 0b1001 })).integer);
    try std.testing.expectEqual(@as(i64, 8), (try (Value{ .integer = 1 }).lshift(.{ .integer = 3 })).integer);
    try std.testing.expectEqual(@as(i64, 1), (try (Value{ .integer = 8 }).rshift(.{ .integer = 3 })).integer);
    try std.testing.expectError(error.TypeMismatch, (Value{ .string = "x" }).bitwiseAnd(.{ .integer = 1 }));
}

test "equals: same and cross-type numeric equality" {
    try std.testing.expect((Value{ .integer = 1 }).equals(.{ .integer = 1 }));
    try std.testing.expect(!(Value{ .integer = 1 }).equals(.{ .integer = 2 }));
    try std.testing.expect((Value{ .integer = 1 }).equals(.{ .float = 1.0 }));
    try std.testing.expect((Value{ .string = "a" }).equals(.{ .string = "a" }));
    try std.testing.expect(!(Value{ .string = "a" }).equals(.{ .string = "b" }));
}

test "equals: object identity" {
    var class = Class{ .name = "Widget" };
    var a = Object{ .class = &class };
    var b = Object{ .class = &class };
    try std.testing.expect((Value{ .object = &a }).equals(.{ .object = &a }));
    try std.testing.expect(!(Value{ .object = &a }).equals(.{ .object = &b }));
}

test "equals: class identity" {
    var a = Class{ .name = "Widget" };
    var b = Class{ .name = "Gadget" };
    try std.testing.expect((Value{ .class = &a }).equals(.{ .class = &a }));
    try std.testing.expect(!(Value{ .class = &a }).equals(.{ .class = &b }));
    try std.testing.expect(!(Value{ .class = &a }).equals(.{ .object = @ptrCast(&b) }));
}

test "compare: numeric and string ordering" {
    try std.testing.expectEqual(std.math.Order.lt, try (Value{ .integer = 1 }).compare(.{ .integer = 2 }));
    try std.testing.expectEqual(std.math.Order.eq, try (Value{ .integer = 2 }).compare(.{ .float = 2.0 }));
    try std.testing.expectEqual(std.math.Order.lt, try (Value{ .string = "a" }).compare(.{ .string = "b" }));
}

test "compare: incomparable types" {
    const result = (Value{ .boolean = true }).compare(.{ .boolean = false });
    try std.testing.expectError(error.Incomparable, result);
}
