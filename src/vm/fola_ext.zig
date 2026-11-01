//! Public C ABI v2. See docs/native_extensions.md for ownership and lifetimes.
pub const abi_version: u32 = 2;
pub const Tag = enum(u32) { nil, boolean, integer, float, string, symbol, array, hash, object, class, big_integer, _ };
pub const Bytes = extern struct { data: ?[*]const u8 = null, len: usize = 0 };
pub const Values = extern struct { data: ?[*]const Value = null, len: usize = 0 };
pub const Pairs = extern struct { data: ?[*]const Pair = null, len: usize = 0 };
pub const Payload = extern union { boolean: u8, integer: i64, float: f64, bytes: Bytes, array: Values, hash: Pairs, handle: usize };
pub const Value = extern struct {
    tag: Tag = .nil,
    payload: Payload = .{ .integer = 0 },
    pub fn integer(n: i64) Value {
        return .{ .tag = .integer, .payload = .{ .integer = n } };
    }
    pub fn float(n: f64) Value {
        return .{ .tag = .float, .payload = .{ .float = n } };
    }
};
pub const Pair = extern struct { key: Value, value: Value };
pub const Context = extern struct {
    data: *anyopaque,
    /// Call-scoped, 16-byte-aligned storage. NULL on allocation failure.
    alloc: *const fn (*anyopaque, usize) callconv(.c) ?[*]u8,
    /// Copies exception name and message immediately. First raise wins.
    raise: *const fn (*anyopaque, Bytes, Bytes) callconv(.c) void,
    get_ivar: *const fn (*anyopaque, Value, Bytes, *Value) callconv(.c) c_int,
    set_ivar: *const fn (*anyopaque, Value, Bytes, Value) callconv(.c) c_int,
};
pub const Call = *const fn (*const Context, Value, [*]const Value, usize, *Value) callconv(.c) c_int;
pub const Method = extern struct {
    name: ?[*:0]const u8,
    arity: u32,
    call: ?Call,
    /// 0 = singleton/module method, 1 = instance method.
    instance: u32 = 0,
};
pub const Class = extern struct { name: ?[*:0]const u8, methods: ?[*]const Method = null, method_count: usize = 0 };
pub const Extension = extern struct {
    version: u32,
    name: ?[*:0]const u8,
    methods: ?[*]const Method,
    method_count: usize,
    classes: ?[*]const Class = null,
    class_count: usize = 0,
};
pub const Init = *const fn (u32) callconv(.c) ?*const Extension;
