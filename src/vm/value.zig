//! Runtime value system for the Fola tree-walking interpreter.
//!
//! `Value` is the tagged union every expression evaluates to. `Object`/`Class`
//! are intentionally minimal placeholders until `object.zig` exists — they
//! carry just enough (`class`, `ivars`) for `typeName()` to work.

const std = @import("std");
const ast = @import("ast");
/// The generic data structures behind `Collection`, re-exported.
pub const collections = @import("collections.zig");

/// Heap-allocated arbitrary-precision integer. Stored by pointer so that `Value`
/// copies remain cheap and the backing `std.math.big.int.Managed` is not
/// bitwise-duplicated. Lifetimes are tied to the arena allocator used by the
/// evaluator, so individual `Value` copies do not manage the pointer.
pub const BigInteger = struct {
    managed: std.math.big.int.Managed,
};

/// A Fola class or module: its methods, constants, superclass and mixins.
pub const Class = struct {
    name: []const u8,
    native_ffi: ?*anyopaque = null,
    native_ffi_deinit: ?*const fn (*anyopaque, std.mem.Allocator) void = null,
    is_module: bool = false,
    /// Set on classes made by the evaluator's `getBuiltinClass` (`Object`,
    /// `Time`, `Thread`, ...), whose instances may get native behavior
    /// before user methods are looked up.
    is_builtin: bool = false,
    superclass: ?*Class = null,
    included_modules: std.ArrayListUnmanaged(*Class) = .empty,
    methods: std.StringHashMapUnmanaged(*UserFunction) = .empty,
    singleton_methods: std.StringHashMapUnmanaged(*UserFunction) = .empty,
    ivars: std.StringHashMapUnmanaged(Value) = .empty,
    /// Constants defined in this class or module's body (`MAX = 10`, and
    /// nested `class`/`module` statements). Top-level constants live with
    /// the engine instead (the root scope, or the VM's `named_constants`).
    constants: std.StringHashMapUnmanaged(Value) = .empty,
    /// Class variables (`@@count`), keyed by name including the `@@`.
    class_variables: std.StringHashMapUnmanaged(Value) = .empty,
    /// The class or module whose body this one was first defined in
    /// (`M` for `module M; class C; end; end`), or `null` at the top
    /// level. Constant lookup walks this chain before the ancestors (see
    /// `lookupConstant`).
    lexical_parent: ?*Class = null,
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
    /// Lazily created by `Object#singleton_class` (introspection only — there
    /// is no `def SomeClass.singleton_class.foo` syntax to populate it).
    /// Owned by the root scope's `classes` list like any other runtime
    /// class, so it's freed by `Environment.deinit()`, not by `Class.deinit`.
    singleton_class: ?*Class = null,
    /// Methods replaced by a later definition of the same name (a reopened
    /// class, or a repeated `attr_*`). Kept alive, not freed on the spot,
    /// because the old method may still be running; freed in `deinit()`.
    retired_methods: std.ArrayListUnmanaged(*UserFunction) = .empty,

    /// Put `func` into `table` (`methods` or `singleton_methods`) under
    /// `name`, retiring any method it replaces (see `retired_methods`).
    /// Use this for any class that owns its methods, rather than
    /// `table.put`, which would leak the replaced one.
    pub fn installMethod(
        self: *Class,
        allocator: std.mem.Allocator,
        table: *std.StringHashMapUnmanaged(*UserFunction),
        name: []const u8,
        func: *UserFunction,
    ) !void {
        try self.retired_methods.ensureUnusedCapacity(allocator, 1);
        const gop = try table.getOrPut(allocator, name);
        if (gop.found_existing and gop.value_ptr.* != func) self.retired_methods.appendAssumeCapacity(gop.value_ptr.*);
        gop.value_ptr.* = func;
    }

    /// Free the accessor support allocations, then the method table,
    /// including every `*UserFunction` it owns.
    pub fn deinit(self: *Class, allocator: std.mem.Allocator) void {
        if (self.native_ffi) |data| self.native_ffi_deinit.?(data, allocator);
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
        for (self.retired_methods.items) |f| allocator.destroy(f);
        self.retired_methods.deinit(allocator);
        self.ivars.deinit(allocator);
        self.constants.deinit(allocator);
        self.class_variables.deinit(allocator);
    }

    /// Ruby's lookup of a bare constant `name` written inside `self`'s body
    /// (or in a method of it): first the lexical scopes, innermost out (each
    /// class's own constants, following `lexical_parent`), then `self`'s
    /// ancestors. `null` if none has it; the engine then tries the top
    /// level. Shared by the tree-walker and the VM.
    pub fn lookupConstant(self: *Class, name: []const u8) ?Value {
        var scope: ?*Class = self;
        while (scope) |c| : (scope = c.lexical_parent) {
            if (c.constants.get(name)) |v| return v;
        }
        return self.scopedConstant(name);
    }

    /// `Foo::name`: the constant in `self` or one of its ancestors (its
    /// included modules, then its superclass and theirs), but not the top
    /// level, as in Ruby.
    pub fn scopedConstant(self: *Class, name: []const u8) ?Value {
        var cls: ?*Class = self;
        while (cls) |c| : (cls = c.superclass) {
            if (c.constants.get(name)) |v| return v;
            if (includedConstant(c, name)) |v| return v;
        }
        return null;
    }

    /// A constant of a module `self` includes (directly or through another
    /// included module), the last included first.
    fn includedConstant(self: *Class, name: []const u8) ?Value {
        var i = self.included_modules.items.len;
        while (i > 0) {
            i -= 1;
            const module = self.included_modules.items[i];
            if (module.constants.get(name)) |v| return v;
            if (includedConstant(module, name)) |v| return v;
        }
        return null;
    }

    /// The class holding class variable `name` as seen from `self`: `self`
    /// or the nearest ancestor (included module or superclass) that has
    /// it. `null` if none does; a write then defines it on `self`.
    pub fn classVariableOwner(self: *Class, name: []const u8) ?*Class {
        var cls: ?*Class = self;
        while (cls) |c| : (cls = c.superclass) {
            if (c.class_variables.contains(name)) return c;
            if (includedClassVariableOwner(c, name)) |owner| return owner;
        }
        return null;
    }

    fn includedClassVariableOwner(self: *Class, name: []const u8) ?*Class {
        var i = self.included_modules.items.len;
        while (i > 0) {
            i -= 1;
            const module = self.included_modules.items[i];
            if (module.class_variables.contains(name)) return module;
            if (includedClassVariableOwner(module, name)) |owner| return owner;
        }
        return null;
    }
};

/// An instance of a Fola class: its class, instance variables, and the
/// native state some builtin classes attach (ranges, lazy enumerators,
/// collections, threads, FFI memory, ...).
pub const Object = struct {
    class: *Class,
    native_ffi: ?*anyopaque = null,
    native_ffi_deinit: ?*const fn (*anyopaque, std.mem.Allocator) void = null,
    ivars: std.StringHashMapUnmanaged(Value) = .empty,
    native_range: ?Range = null,
    native_lazy: ?*Lazy = null,
    native_collection: ?*Collection = null,
    native_match_data: ?*anyopaque = null,
    native_match_data_deinit: ?*const fn (*anyopaque, std.mem.Allocator) void = null,
    /// A `Thread`'s `thread.Thread`, owned by the interpreter's scheduler.
    native_thread: ?*anyopaque = null,
    /// An actor's mailbox and private scope, owned by this object.
    native_actor: ?*anyopaque = null,
    native_actor_deinit: ?*const fn (*anyopaque, std.mem.Allocator) void = null,
    /// A `Mutex`'s `thread.Mutex`, owned by the interpreter's scheduler.
    native_mutex: ?*anyopaque = null,
    /// Queue and ConditionVariable storage, owned by this object.
    native_sync: ?*anyopaque = null,
    native_sync_deinit: ?*const fn (*anyopaque, std.mem.Allocator) void = null,
    /// Fiber storage is owned by the scheduler, like native_thread.
    native_fiber: ?*anyopaque = null,
    /// Lazily created by `Object#singleton_class` (introspection only, see
    /// `Class.singleton_class`). Owned by the root scope's `classes` list;
    /// freed by `Environment.deinit()`, not by `Object.deinit`.
    singleton_class: ?*Class = null,

    /// Free the native state attached to this object.
    pub fn deinit(self: *Object, allocator: std.mem.Allocator) void {
        if (self.native_ffi) |data| self.native_ffi_deinit.?(data, allocator);
        if (self.native_lazy) |lazy| {
            if (lazy.zip_sources.len > 0) allocator.free(lazy.zip_sources);
            allocator.destroy(lazy);
        }
        if (self.native_collection) |collection| {
            collection.deinit(allocator);
            allocator.destroy(collection);
        }
        if (self.native_match_data) |data| self.native_match_data_deinit.?(data, allocator);
        if (self.native_actor) |data| self.native_actor_deinit.?(data, allocator);
        if (self.native_sync) |data| self.native_sync_deinit.?(data, allocator);
        self.ivars.deinit(allocator);
    }
};

/// An Integer range; `end` is null for an endless range (`1..`).
pub const Range = struct {
    start: i64,
    end: ?i64,
    inclusive: bool,
};

/// A lazy stage stores its source and operation; iteration state belongs to
/// a fresh cursor, so repeated terminal calls start at the beginning.
pub const Lazy = struct {
    source: Value,
    operation: Operation = .source,
    block: ?Closure = null,
    count: usize = 0,
    zip_sources: []const Value = &.{},

    /// What a lazy stage does to the elements of its source.
    pub const Operation = enum { source, map, select, reject, flat_map, take, drop, zip };
};

/// The native storage behind `Heap`/`MinHeap`/`MaxHeap`/`PriorityQueue`,
/// `SortedSet`, `SortedMap`, `LRUCache`, and `Trie` (see `collections.zig`).
pub const Collection = struct {
    data: Data,
    /// Heaps only: whether the greatest element comes out first.
    descending: bool = false,
    /// Heaps only: a `{ |a, b| ... }` ordering block, overriding `<=>`.
    block: ?Closure = null,
    /// Heaps only: the next insertion number, which breaks ties so equal
    /// elements come out first in, first out.
    next_seq: u64 = 0,

    /// A heap element: its ordering key, the stored item, and its insertion
    /// number.
    pub const HeapEntry = struct { key: Value, item: Value, seq: u64 };
    /// A map entry.
    pub const Pair = struct { key: Value, value: Value };

    /// The structure behind each collection class.
    pub const Data = union(enum) {
        heap: collections.BinaryHeap(HeapEntry),
        priority_queue: collections.BinaryHeap(HeapEntry),
        sorted_set: collections.SortedList(Value),
        sorted_map: collections.SortedList(Pair),
        /// Keyed by `hash.zig`'s encoding of the key; `Pair.key` keeps the
        /// original for `keys`/`each`.
        lru: collections.LruCache(Pair),
        trie: collections.Trie(Value),
    };

    /// Free the structure's storage.
    pub fn deinit(self: *Collection, allocator: std.mem.Allocator) void {
        switch (self.data) {
            inline else => |*data| data.deinit(allocator),
        }
    }
};

/// A method or function defined in Fola code: its name, parameters, body,
/// and the class it belongs to.
pub const UserFunction = struct {
    name: []const u8,
    params: []const ast.ParameterNode,
    body: ast.Node,
    owner: ?*Class = null,
    kind: ast.MethodKind = .instance,
    /// Bytecode entry point for a VM-compiled function: an offset into its
    /// `Chunk`'s code buffer where `call` should jump. `null` for
    /// tree-walker functions, whose `body` is interpreted directly instead.
    bytecode_start: ?usize = null,
    /// A private method (a top-level `def`, on the VM): only a call without
    /// an explicit receiver, or on `self`, reaches it.
    private: bool = false,
    /// What an `attr_reader`/`attr_writer`/`attr_accessor` method does on
    /// the VM, with no code behind it: read or write `accessor_ivar`.
    accessor: enum { none, getter, setter } = .none,
    accessor_ivar: []const u8 = "",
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
    /// Bytecode entry point for a VM-compiled block: an offset into its
    /// `Chunk`'s code buffer where `yield` should jump. `null` for
    /// tree-walker closures, whose `body`/`env` are interpreted directly
    /// instead. Mirrors `UserFunction.bytecode_start`.
    bytecode_start: ?usize = null,
    /// Made by `lambda { }` / `-> { }` rather than `proc { }` or a block
    /// (`Proc#lambda?`).
    is_lambda: bool = false,
};

/// A host function callable from Fola with already-evaluated arguments.
pub const BuiltinFunction = *const fn (allocator: std.mem.Allocator, args: []const Value) anyerror!Value;

/// A `Method` (bound, `receiver` present) or `UnboundMethod` (`receiver ==
/// null`) object, e.g. from `obj.method(:foo)` or `SomeClass.instance_method
/// (:foo)`. `unbind`/`bind` convert between the two by copying this struct
/// with `receiver` cleared/set.
pub const MethodObject = struct {
    func: *UserFunction,
    owner: *Class,
    receiver: ?Value = null,
};

/// An execution-context capture from `Kernel#binding`. `env` is the
/// `env.Environment` active at the point `binding` was called, stored as
/// `*anyopaque` to avoid a circular import between this module and
/// `env.zig`, exactly like `Closure.env` above; callers cast it back via
/// `@ptrCast`/`@alignCast`.
pub const BindingObject = struct {
    env: *anyopaque,
    /// Where `binding` was called, for `Binding#source_location`.
    path: []const u8 = "(eval)",
    line: u32 = 0,
};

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

/// A Fola value. Scalars are stored inline; strings, arrays, hashes and
/// objects are references, so copying a `Value` aliases the same data.
pub const Value = union(enum) {
    integer: i64,
    big_integer: *BigInteger,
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
    method: *MethodObject,
    binding: *BindingObject,

    /// Ruby-like truthiness: only `false` and `nil` are falsy.
    pub fn isTruthy(self: Value) bool {
        return switch (self) {
            .boolean => |b| b,
            .nil => false,
            else => true,
        };
    }

    /// The name of the value's class (`Integer`, `String`, ...).
    pub fn typeName(self: Value) []const u8 {
        return switch (self) {
            .integer, .big_integer => "Integer",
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
            .method => |m| if (m.receiver == null) "UnboundMethod" else "Method",
            .binding => "Binding",
        };
    }

    /// Errors from the arithmetic and comparison operators.
    pub const OpError = error{ TypeMismatch, DivisionByZero, OutOfMemory };

    /// Helpers for arbitrary-precision integer arithmetic. Big integers are
    /// allocated from the supplied allocator and returned as `Value.big_integer`.
    fn createBigInt(allocator: std.mem.Allocator, value: i64) OpError!*BigInteger {
        const big = try allocator.create(BigInteger);
        errdefer allocator.destroy(big);
        big.managed = std.math.big.int.Managed.initSet(allocator, value) catch return error.OutOfMemory;
        return big;
    }

    fn createBigIntEmpty(allocator: std.mem.Allocator) OpError!*BigInteger {
        const big = try allocator.create(BigInteger);
        errdefer allocator.destroy(big);
        big.managed = std.math.big.int.Managed.init(allocator) catch return error.OutOfMemory;
        return big;
    }

    /// Numeric addition (with int->float promotion) or string concatenation.
    /// String concatenation allocates a new buffer via `allocator`.
    /// Integer overflow promotes to an arbitrary-precision integer instead of
    /// panicking.
    pub fn add(self: Value, other: Value, allocator: std.mem.Allocator) OpError!Value {
        switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| {
                    const result, const overflow = @addWithOverflow(a, b);
                    if (overflow != 0) {
                        const big_a = try createBigInt(allocator, a);
                        var temp = std.math.big.int.Managed.initSet(allocator, b) catch return error.OutOfMemory;
                        defer temp.deinit();
                        try big_a.managed.add(&big_a.managed, &temp);
                        return .{ .big_integer = big_a };
                    }
                    return .{ .integer = result };
                },
                .big_integer => |b| {
                    const big_a = try createBigInt(allocator, a);
                    try big_a.managed.add(&big_a.managed, &b.managed);
                    return .{ .big_integer = big_a };
                },
                .float => |b| return .{ .float = @as(f64, @floatFromInt(a)) + b },
                else => return error.TypeMismatch,
            },
            .big_integer => |a| switch (other) {
                .integer => |b| {
                    const result = try createBigIntEmpty(allocator);
                    var temp = std.math.big.int.Managed.initSet(allocator, b) catch return error.OutOfMemory;
                    defer temp.deinit();
                    try result.managed.add(&a.managed, &temp);
                    return .{ .big_integer = result };
                },
                .big_integer => |b| {
                    const result = try createBigIntEmpty(allocator);
                    try result.managed.add(&a.managed, &b.managed);
                    return .{ .big_integer = result };
                },
                .float => |b| {
                    const a_float, _ = a.managed.toFloat(f64, .nearest_even);
                    return .{ .float = a_float + b };
                },
                else => return error.TypeMismatch,
            },
            .float => |a| switch (other) {
                .integer => |b| return .{ .float = a + @as(f64, @floatFromInt(b)) },
                .big_integer => |b| {
                    const b_float, _ = b.managed.toFloat(f64, .nearest_even);
                    return .{ .float = a + b_float };
                },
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
    /// Integer overflow promotes to an arbitrary-precision integer instead of
    /// panicking.
    pub fn sub(self: Value, other: Value, allocator: std.mem.Allocator) OpError!Value {
        switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| {
                    const result, const overflow = @subWithOverflow(a, b);
                    if (overflow != 0) {
                        const big_a = try createBigInt(allocator, a);
                        var temp = std.math.big.int.Managed.initSet(allocator, b) catch return error.OutOfMemory;
                        defer temp.deinit();
                        try big_a.managed.sub(&big_a.managed, &temp);
                        return .{ .big_integer = big_a };
                    }
                    return .{ .integer = result };
                },
                .big_integer => |b| {
                    const result = try createBigIntEmpty(allocator);
                    var temp = std.math.big.int.Managed.initSet(allocator, a) catch return error.OutOfMemory;
                    defer temp.deinit();
                    try result.managed.sub(&temp, &b.managed);
                    return .{ .big_integer = result };
                },
                .float => |b| return .{ .float = @as(f64, @floatFromInt(a)) - b },
                else => return error.TypeMismatch,
            },
            .big_integer => |a| switch (other) {
                .integer => |b| {
                    const result = try createBigIntEmpty(allocator);
                    var temp = std.math.big.int.Managed.initSet(allocator, b) catch return error.OutOfMemory;
                    defer temp.deinit();
                    try result.managed.sub(&a.managed, &temp);
                    return .{ .big_integer = result };
                },
                .big_integer => |b| {
                    const result = try createBigIntEmpty(allocator);
                    try result.managed.sub(&a.managed, &b.managed);
                    return .{ .big_integer = result };
                },
                .float => |b| {
                    const a_float, _ = a.managed.toFloat(f64, .nearest_even);
                    return .{ .float = a_float - b };
                },
                else => return error.TypeMismatch,
            },
            .float => |a| switch (other) {
                .integer => |b| return .{ .float = a - @as(f64, @floatFromInt(b)) },
                .big_integer => |b| {
                    const b_float, _ = b.managed.toFloat(f64, .nearest_even);
                    return .{ .float = a - b_float };
                },
                .float => |b| return .{ .float = a - b },
                else => return error.TypeMismatch,
            },
            else => return error.TypeMismatch,
        }
    }

    /// Numeric multiplication, with int->float promotion.
    /// Integer overflow promotes to an arbitrary-precision integer instead of
    /// panicking.
    pub fn mul(self: Value, other: Value, allocator: std.mem.Allocator) OpError!Value {
        switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| {
                    const result, const overflow = @mulWithOverflow(a, b);
                    if (overflow != 0) {
                        const big_a = try createBigInt(allocator, a);
                        var temp = std.math.big.int.Managed.initSet(allocator, b) catch return error.OutOfMemory;
                        defer temp.deinit();
                        try big_a.managed.mul(&big_a.managed, &temp);
                        return .{ .big_integer = big_a };
                    }
                    return .{ .integer = result };
                },
                .big_integer => |b| {
                    const big_a = try createBigInt(allocator, a);
                    try big_a.managed.mul(&big_a.managed, &b.managed);
                    return .{ .big_integer = big_a };
                },
                .float => |b| return .{ .float = @as(f64, @floatFromInt(a)) * b },
                else => return error.TypeMismatch,
            },
            .big_integer => |a| switch (other) {
                .integer => |b| {
                    const result = try createBigIntEmpty(allocator);
                    var temp = std.math.big.int.Managed.initSet(allocator, b) catch return error.OutOfMemory;
                    defer temp.deinit();
                    try result.managed.mul(&a.managed, &temp);
                    return .{ .big_integer = result };
                },
                .big_integer => |b| {
                    const result = try createBigIntEmpty(allocator);
                    try result.managed.mul(&a.managed, &b.managed);
                    return .{ .big_integer = result };
                },
                .float => |b| {
                    const a_float, _ = a.managed.toFloat(f64, .nearest_even);
                    return .{ .float = a_float * b };
                },
                else => return error.TypeMismatch,
            },
            .float => |a| switch (other) {
                .integer => |b| return .{ .float = a * @as(f64, @floatFromInt(b)) },
                .big_integer => |b| {
                    const b_float, _ = b.managed.toFloat(f64, .nearest_even);
                    return .{ .float = a * b_float };
                },
                .float => |b| return .{ .float = a * b },
                else => return error.TypeMismatch,
            },
            else => return error.TypeMismatch,
        }
    }

    /// Numeric division, with int->float promotion. Division by zero is a
    /// `DivisionByZero` error for both integer and float operands, rather
    /// than silently producing an IEEE infinity/NaN. Integer overflow
    /// (`i64.MIN / -1`) promotes to an arbitrary-precision integer.
    pub fn div(self: Value, other: Value, allocator: std.mem.Allocator) OpError!Value {
        switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| {
                    if (b == 0) return error.DivisionByZero;
                    if (a == std.math.minInt(i64) and b == -1) {
                        const big_a = try createBigInt(allocator, a);
                        var temp = std.math.big.int.Managed.initSet(allocator, b) catch return error.OutOfMemory;
                        defer temp.deinit();
                        try big_a.managed.divTrunc(&big_a.managed, &temp, &big_a.managed);
                        return .{ .big_integer = big_a };
                    }
                    return .{ .integer = @divTrunc(a, b) };
                },
                .big_integer => |b| {
                    const result = try createBigIntEmpty(allocator);
                    var temp = std.math.big.int.Managed.initSet(allocator, a) catch return error.OutOfMemory;
                    defer temp.deinit();
                    try result.managed.divTrunc(&temp, &b.managed, &result.managed);
                    return .{ .big_integer = result };
                },
                .float => |b| {
                    if (b == 0) return error.DivisionByZero;
                    return .{ .float = @as(f64, @floatFromInt(a)) / b };
                },
                else => return error.TypeMismatch,
            },
            .big_integer => |a| switch (other) {
                .integer => |b| {
                    if (b == 0) return error.DivisionByZero;
                    const result = try createBigIntEmpty(allocator);
                    var temp = std.math.big.int.Managed.initSet(allocator, b) catch return error.OutOfMemory;
                    defer temp.deinit();
                    try result.managed.divTrunc(&a.managed, &temp, &result.managed);
                    return .{ .big_integer = result };
                },
                .big_integer => |b| {
                    const result = try createBigIntEmpty(allocator);
                    try result.managed.divTrunc(&a.managed, &b.managed, &result.managed);
                    return .{ .big_integer = result };
                },
                .float => |b| {
                    if (b == 0) return error.DivisionByZero;
                    const a_float, _ = a.managed.toFloat(f64, .nearest_even);
                    return .{ .float = a_float / b };
                },
                else => return error.TypeMismatch,
            },
            .float => |a| switch (other) {
                .integer => |b| {
                    if (b == 0) return error.DivisionByZero;
                    return .{ .float = a / @as(f64, @floatFromInt(b)) };
                },
                .big_integer => |b| {
                    if (b.managed.eqlZero()) return error.DivisionByZero;
                    const b_float, _ = b.managed.toFloat(f64, .nearest_even);
                    return .{ .float = a / b_float };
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
    /// `DivisionByZero` error. Integer overflow (`i64.MIN % -1`) promotes to
    /// an arbitrary-precision integer.
    pub fn mod(self: Value, other: Value, allocator: std.mem.Allocator) OpError!Value {
        switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| {
                    if (b == 0) return error.DivisionByZero;
                    if (a == std.math.minInt(i64) and b == -1) {
                        const big_a = try createBigInt(allocator, a);
                        var temp = std.math.big.int.Managed.initSet(allocator, b) catch return error.OutOfMemory;
                        defer temp.deinit();
                        var quotient = try std.math.big.int.Managed.init(allocator);
                        defer quotient.deinit();
                        try big_a.managed.divTrunc(&quotient, &temp, &big_a.managed);
                        return .{ .big_integer = big_a };
                    }
                    return .{ .integer = @mod(a, b) };
                },
                .big_integer => |b| {
                    const result = try createBigIntEmpty(allocator);
                    var temp = std.math.big.int.Managed.initSet(allocator, a) catch return error.OutOfMemory;
                    defer temp.deinit();
                    var quotient = try std.math.big.int.Managed.init(allocator);
                    defer quotient.deinit();
                    try result.managed.divTrunc(&quotient, &temp, &b.managed);
                    return .{ .big_integer = result };
                },
                .float => |b| {
                    if (b == 0) return error.DivisionByZero;
                    return .{ .float = @mod(@as(f64, @floatFromInt(a)), b) };
                },
                else => return error.TypeMismatch,
            },
            .big_integer => |a| switch (other) {
                .integer => |b| {
                    if (b == 0) return error.DivisionByZero;
                    const result = try createBigIntEmpty(allocator);
                    var temp = std.math.big.int.Managed.initSet(allocator, b) catch return error.OutOfMemory;
                    defer temp.deinit();
                    var quotient = try std.math.big.int.Managed.init(allocator);
                    defer quotient.deinit();
                    try result.managed.divTrunc(&quotient, &a.managed, &temp);
                    return .{ .big_integer = result };
                },
                .big_integer => |b| {
                    const result = try createBigIntEmpty(allocator);
                    var quotient = try std.math.big.int.Managed.init(allocator);
                    defer quotient.deinit();
                    try result.managed.divTrunc(&quotient, &a.managed, &b.managed);
                    return .{ .big_integer = result };
                },
                .float => |b| {
                    if (b == 0) return error.DivisionByZero;
                    const a_float, _ = a.managed.toFloat(f64, .nearest_even);
                    return .{ .float = @mod(a_float, b) };
                },
                else => return error.TypeMismatch,
            },
            .float => |a| switch (other) {
                .integer => |b| {
                    if (b == 0) return error.DivisionByZero;
                    return .{ .float = @mod(a, @as(f64, @floatFromInt(b))) };
                },
                .big_integer => |b| {
                    if (b.managed.eqlZero()) return error.DivisionByZero;
                    const b_float, _ = b.managed.toFloat(f64, .nearest_even);
                    return .{ .float = @mod(a, b_float) };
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
    /// stays an integer; any float operand, a negative integer exponent, or
    /// integer overflow promotes to an arbitrary-precision integer (or float
    /// for very large exponents).
    pub fn pow(self: Value, other: Value, allocator: std.mem.Allocator) OpError!Value {
        switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| {
                    if (b < 0) return .{ .float = std.math.pow(f64, @floatFromInt(a), @floatFromInt(b)) };
                    var result: i64 = 1;
                    var exp = b;
                    while (exp > 0) : (exp -= 1) {
                        const new_result, const overflow = @mulWithOverflow(result, a);
                        if (overflow != 0) {
                            const big_a = try createBigInt(allocator, a);
                            const exp_usize = std.math.cast(usize, b) orelse {
                                const a_float, _ = big_a.managed.toFloat(f64, .nearest_even);
                                return .{ .float = std.math.pow(f64, a_float, @floatFromInt(b)) };
                            };
                            try bigIntPow(&big_a.managed, exp_usize);
                            return .{ .big_integer = big_a };
                        }
                        result = new_result;
                    }
                    return .{ .integer = result };
                },
                .big_integer => |b| {
                    const exp_i64 = b.managed.toInt(i64) catch {
                        const a_float, _ = b.managed.toFloat(f64, .nearest_even);
                        return .{ .float = std.math.pow(f64, @floatFromInt(a), a_float) };
                    };
                    if (exp_i64 < 0) return .{ .float = std.math.pow(f64, @floatFromInt(a), @floatFromInt(exp_i64)) };
                    const exp_usize = std.math.cast(usize, exp_i64) orelse {
                        const a_float, _ = b.managed.toFloat(f64, .nearest_even);
                        return .{ .float = std.math.pow(f64, @floatFromInt(a), a_float) };
                    };
                    const big_a = try createBigInt(allocator, a);
                    try bigIntPow(&big_a.managed, exp_usize);
                    return .{ .big_integer = big_a };
                },
                .float => |b| return .{ .float = std.math.pow(f64, @floatFromInt(a), b) },
                else => return error.TypeMismatch,
            },
            .big_integer => |a| switch (other) {
                .integer => |b| {
                    if (b < 0) {
                        const a_float, _ = a.managed.toFloat(f64, .nearest_even);
                        return .{ .float = std.math.pow(f64, a_float, @floatFromInt(b)) };
                    }
                    const exp_usize = std.math.cast(usize, b) orelse {
                        const a_float, _ = a.managed.toFloat(f64, .nearest_even);
                        return .{ .float = std.math.pow(f64, a_float, @floatFromInt(b)) };
                    };
                    const result = try createBigIntEmpty(allocator);
                    try result.managed.copy(a.managed.toConst());
                    try bigIntPow(&result.managed, exp_usize);
                    return .{ .big_integer = result };
                },
                .big_integer => |b| {
                    const exp_i64 = b.managed.toInt(i64) catch {
                        const a_float, _ = a.managed.toFloat(f64, .nearest_even);
                        const b_float, _ = b.managed.toFloat(f64, .nearest_even);
                        return .{ .float = std.math.pow(f64, a_float, b_float) };
                    };
                    if (exp_i64 < 0) {
                        const a_float, _ = a.managed.toFloat(f64, .nearest_even);
                        const b_float, _ = b.managed.toFloat(f64, .nearest_even);
                        return .{ .float = std.math.pow(f64, a_float, b_float) };
                    }
                    const exp_usize = std.math.cast(usize, exp_i64) orelse {
                        const a_float, _ = a.managed.toFloat(f64, .nearest_even);
                        const b_float, _ = b.managed.toFloat(f64, .nearest_even);
                        return .{ .float = std.math.pow(f64, a_float, b_float) };
                    };
                    const result = try createBigIntEmpty(allocator);
                    try result.managed.copy(a.managed.toConst());
                    try bigIntPow(&result.managed, exp_usize);
                    return .{ .big_integer = result };
                },
                .float => |b| {
                    const a_float, _ = a.managed.toFloat(f64, .nearest_even);
                    return .{ .float = std.math.pow(f64, a_float, b) };
                },
                else => return error.TypeMismatch,
            },
            .float => |a| switch (other) {
                .integer => |b| return .{ .float = std.math.pow(f64, a, @floatFromInt(b)) },
                .big_integer => |b| {
                    const b_float, _ = b.managed.toFloat(f64, .nearest_even);
                    return .{ .float = std.math.pow(f64, a, b_float) };
                },
                .float => |b| return .{ .float = std.math.pow(f64, a, b) },
                else => return error.TypeMismatch,
            },
            else => return error.TypeMismatch,
        }
    }

    /// Compute `base` raised to `exp` in place using binary exponentiation.
    /// `base` must already be initialized and will hold the result.
    fn bigIntPow(base: *std.math.big.int.Managed, exp: usize) OpError!void {
        if (exp == 0) {
            try base.set(1);
            return;
        }
        var result = std.math.big.int.Managed.init(base.allocator) catch return error.OutOfMemory;
        defer result.deinit();
        try result.set(1);
        var base_copy = std.math.big.int.Managed.init(base.allocator) catch return error.OutOfMemory;
        defer base_copy.deinit();
        try base_copy.copy(base.toConst());
        var e = exp;
        while (e > 0) {
            if (e & 1 == 1) {
                try result.mul(&result, &base_copy);
            }
            e >>= 1;
            if (e > 0) {
                try base_copy.mul(&base_copy, &base_copy);
            }
        }
        try base.copy(result.toConst());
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

    /// Left shift (`Integer#<<`), as in Ruby: a result that overflows 64
    /// bits becomes a big integer, and a negative count shifts right.
    /// Integers only.
    pub fn lshift(self: Value, other: Value, allocator: std.mem.Allocator) OpError!Value {
        const count = switch (other) {
            .integer => |b| b,
            else => return error.TypeMismatch,
        };
        if (count < 0) return self.rshift(.{ .integer = if (count == std.math.minInt(i64)) std.math.maxInt(i64) else -count }, allocator);
        switch (self) {
            .integer => |a| {
                if (a == 0 or count == 0) return self;
                if (count < 63) {
                    if (std.math.shlExact(i64, a, @intCast(count))) |result| return .{ .integer = result } else |_| {}
                }
                const big = try createBigInt(allocator, a);
                big.managed.shiftLeft(&big.managed, std.math.cast(usize, count) orelse return error.OutOfMemory) catch return error.OutOfMemory;
                return .{ .big_integer = big };
            },
            .big_integer => |a| {
                const result = try createBigIntEmpty(allocator);
                result.managed.shiftLeft(&a.managed, std.math.cast(usize, count) orelse return error.OutOfMemory) catch return error.OutOfMemory;
                return .{ .big_integer = result };
            },
            else => return error.TypeMismatch,
        }
    }

    /// Arithmetic right shift (`Integer#>>`), as in Ruby: rounds toward
    /// negative infinity, so a large count gives 0 or -1, and a negative
    /// count shifts left. Integers only.
    pub fn rshift(self: Value, other: Value, allocator: std.mem.Allocator) OpError!Value {
        const count = switch (other) {
            .integer => |b| b,
            else => return error.TypeMismatch,
        };
        if (count < 0) return self.lshift(.{ .integer = if (count == std.math.minInt(i64)) std.math.maxInt(i64) else -count }, allocator);
        switch (self) {
            .integer => |a| return .{ .integer = if (count >= 64) (if (a < 0) -1 else 0) else a >> @intCast(count) },
            .big_integer => |a| {
                const result = try createBigIntEmpty(allocator);
                result.managed.shiftRight(&a.managed, std.math.cast(usize, count) orelse std.math.maxInt(usize)) catch return error.OutOfMemory;
                return .{ .big_integer = result };
            },
            else => return error.TypeMismatch,
        }
    }

    /// Structural equality. Numeric types compare across int/float; Arrays
    /// compare element by element and Hashes by their key/value pairs, in
    /// any order (Ruby's `Array#==` and `Hash#==`). Objects and functions
    /// compare by identity (pointer equality).
    pub fn equals(self: Value, other: Value) bool {
        return switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| a == b,
                .big_integer => |b| b.managed.toConst().orderAgainstScalar(a) == .eq,
                .float => |b| @as(f64, @floatFromInt(a)) == b,
                else => false,
            },
            .big_integer => |a| switch (other) {
                .integer => |b| a.managed.toConst().orderAgainstScalar(b) == .eq,
                .big_integer => |b| a.managed.eql(b.managed),
                .float => |b| {
                    const a_float, _ = a.managed.toFloat(f64, .nearest_even);
                    return a_float == b;
                },
                else => false,
            },
            .float => |a| switch (other) {
                .integer => |b| a == @as(f64, @floatFromInt(b)),
                .big_integer => |b| {
                    const b_float, _ = b.managed.toFloat(f64, .nearest_even);
                    return a == b_float;
                },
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
                .array => |b| a == b or itemsEqual(a.items, b.items),
                else => false,
            },
            .hash => |a| switch (other) {
                .hash => |b| a == b or hashesEqual(a, b),
                else => false,
            },
            .method => |a| switch (other) {
                .method => |b| a == b,
                else => false,
            },
            .binding => |a| switch (other) {
                .binding => |b| a == b,
                else => false,
            },
        };
    }

    fn itemsEqual(a: []const Value, b: []const Value) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| {
            if (!x.equals(y)) return false;
        }
        return true;
    }

    /// Hash keys are stored type-tagged (see `hash.zig`), so matching
    /// stored keys means `eql?` keys, as Ruby requires.
    fn hashesEqual(a: *const Hash, b: *const Hash) bool {
        if (a.entries.count() != b.entries.count()) return false;
        var it = a.entries.iterator();
        while (it.next()) |entry| {
            const other = b.entries.get(entry.key_ptr.*) orelse return false;
            if (!entry.value_ptr.equals(other)) return false;
        }
        return true;
    }

    /// Numeric (cross int/float) or lexicographic string ordering.
    pub fn compare(self: Value, other: Value) error{Incomparable}!std.math.Order {
        switch (self) {
            .integer => |a| switch (other) {
                .integer => |b| return std.math.order(a, b),
                .big_integer => |b| return b.managed.toConst().orderAgainstScalar(a).invert(),
                .float => |b| return std.math.order(@as(f64, @floatFromInt(a)), b),
                else => return error.Incomparable,
            },
            .big_integer => |a| switch (other) {
                .integer => |b| return a.managed.toConst().orderAgainstScalar(b),
                .big_integer => |b| return a.managed.order(b.managed),
                .float => |b| {
                    const a_float, _ = a.managed.toFloat(f64, .nearest_even);
                    return std.math.order(a_float, b);
                },
                else => return error.Incomparable,
            },
            .float => |a| switch (other) {
                .integer => |b| return std.math.order(a, @as(f64, @floatFromInt(b))),
                .big_integer => |b| {
                    const b_float, _ = b.managed.toFloat(f64, .nearest_even);
                    return std.math.order(a, b_float);
                },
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
    try std.testing.expectEqual(@as(i64, 2), (try (Value{ .integer = 5 }).sub(.{ .integer = 3 }, std.testing.allocator)).integer);
    try std.testing.expectEqual(@as(f64, 3.5), (try (Value{ .integer = 5 }).sub(.{ .float = 1.5 }, std.testing.allocator)).float);
}

test "mul: integer * integer and integer * float promotion" {
    try std.testing.expectEqual(@as(i64, 15), (try (Value{ .integer = 5 }).mul(.{ .integer = 3 }, std.testing.allocator)).integer);
    try std.testing.expectEqual(@as(f64, 7.5), (try (Value{ .integer = 5 }).mul(.{ .float = 1.5 }, std.testing.allocator)).float);
}

test "div: integer / integer truncates, promotes with float operand" {
    try std.testing.expectEqual(@as(i64, 2), (try (Value{ .integer = 7 }).div(.{ .integer = 3 }, std.testing.allocator)).integer);
    try std.testing.expectEqual(@as(f64, 2.0), (try (Value{ .integer = 5 }).div(.{ .float = 2.5 }, std.testing.allocator)).float);
}

test "div: division by zero returns DivisionByZero" {
    try std.testing.expectError(error.DivisionByZero, (Value{ .integer = 1 }).div(.{ .integer = 0 }, std.testing.allocator));
    try std.testing.expectError(error.DivisionByZero, (Value{ .float = 1.0 }).div(.{ .float = 0.0 }, std.testing.allocator));
}

test "mod: integer % integer, and mod by zero returns DivisionByZero" {
    try std.testing.expectEqual(@as(i64, 1), (try (Value{ .integer = 7 }).mod(.{ .integer = 3 }, std.testing.allocator)).integer);
    try std.testing.expectError(error.DivisionByZero, (Value{ .integer = 1 }).mod(.{ .integer = 0 }, std.testing.allocator));
}

test "pow: integer ** integer stays integer, negative/float promotes" {
    try std.testing.expectEqual(@as(i64, 8), (try (Value{ .integer = 2 }).pow(.{ .integer = 3 }, std.testing.allocator)).integer);
    try std.testing.expectEqual(@as(f64, 0.5), (try (Value{ .integer = 2 }).pow(.{ .integer = -1 }, std.testing.allocator)).float);
}

test "bitwise ops: and/or/xor/shifts on integers, TypeMismatch otherwise" {
    try std.testing.expectEqual(@as(i64, 0b1000), (try (Value{ .integer = 0b1100 }).bitwiseAnd(.{ .integer = 0b1001 })).integer);
    try std.testing.expectEqual(@as(i64, 0b1101), (try (Value{ .integer = 0b1100 }).bitwiseOr(.{ .integer = 0b0001 })).integer);
    try std.testing.expectEqual(@as(i64, 0b0101), (try (Value{ .integer = 0b1100 }).bitwiseXor(.{ .integer = 0b1001 })).integer);
    try std.testing.expectEqual(@as(i64, 8), (try (Value{ .integer = 1 }).lshift(.{ .integer = 3 }, std.testing.allocator)).integer);
    try std.testing.expectEqual(@as(i64, 1), (try (Value{ .integer = 8 }).rshift(.{ .integer = 3 }, std.testing.allocator)).integer);
    try std.testing.expectError(error.TypeMismatch, (Value{ .string = "x" }).bitwiseAnd(.{ .integer = 1 }));
}

test "shifts promote to big integers, saturate, and reverse on negative counts" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const a = arena_impl.allocator();
    const one: Value = .{ .integer = 1 };

    // 1 << 70 overflows i64 and becomes 2^70.
    const big = try one.lshift(.{ .integer = 70 }, a);
    const text = try big.big_integer.managed.toString(a, 10, .lower);
    try std.testing.expectEqualStrings("1180591620717411303424", text);
    // 1 << 63 doesn't fit in i64 either (it would wrap to the minimum).
    try std.testing.expect((try one.lshift(.{ .integer = 63 }, a)) == .big_integer);
    try std.testing.expectEqual(@as(i64, -4), (try (Value{ .integer = -1 }).lshift(.{ .integer = 2 }, a)).integer);
    try std.testing.expectEqual(@as(i64, 0), (try (Value{ .integer = 0 }).lshift(.{ .integer = 1000 }, a)).integer);

    // Right shifts round toward negative infinity and saturate.
    try std.testing.expectEqual(@as(i64, -4), (try (Value{ .integer = -7 }).rshift(.{ .integer = 1 }, a)).integer);
    try std.testing.expectEqual(@as(i64, 0), (try (Value{ .integer = 5 }).rshift(.{ .integer = 64 }, a)).integer);
    try std.testing.expectEqual(@as(i64, -1), (try (Value{ .integer = -5 }).rshift(.{ .integer = 1000 }, a)).integer);

    // A negative count shifts the other way.
    try std.testing.expectEqual(@as(i64, 2), (try (Value{ .integer = 8 }).lshift(.{ .integer = -2 }, a)).integer);
    try std.testing.expectEqual(@as(i64, 32), (try (Value{ .integer = 8 }).rshift(.{ .integer = -2 }, a)).integer);

    // Big integers shift both ways; 2^70 >> 69 is 2 again.
    const back = try big.rshift(.{ .integer = 69 }, a);
    try std.testing.expectEqual(@as(i64, 2), try back.big_integer.managed.toInt(i64));
    const further = try big.lshift(.{ .integer = 1 }, a);
    try std.testing.expectEqualStrings("2361183241434822606848", try further.big_integer.managed.toString(a, 10, .lower));

    try std.testing.expectError(error.TypeMismatch, one.lshift(.{ .float = 1.0 }, a));
    try std.testing.expectError(error.TypeMismatch, (Value{ .float = 1.0 }).rshift(.{ .integer = 1 }, a));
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
