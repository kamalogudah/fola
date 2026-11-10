//! Public C ABI v2. See docs/native_extensions.md for ownership and lifetimes.
/// The ABI version this runtime implements. `fola_ext_init` receives it and
/// must return a descriptor carrying the same version.
pub const abi_version: u32 = 2;
/// Which `Payload` field of a `Value` is meaningful. `object` and `class` carry
/// an opaque `handle`; `big_integer` carries its decimal digits in `bytes`.
pub const Tag = enum(u32) { nil, boolean, integer, float, string, symbol, array, hash, object, class, big_integer, _ };
/// A borrowed byte string (not NUL-terminated).
pub const Bytes = extern struct { data: ?[*]const u8 = null, len: usize = 0 };
/// A borrowed array of values.
pub const Values = extern struct { data: ?[*]const Value = null, len: usize = 0 };
/// A borrowed array of key/value pairs, in Hash insertion order.
pub const Pairs = extern struct { data: ?[*]const Pair = null, len: usize = 0 };
/// The data of a `Value`, selected by its `Tag`.
pub const Payload = extern union { boolean: u8, integer: i64, float: f64, bytes: Bytes, array: Values, hash: Pairs, handle: usize };
/// A Fola value as seen across the C ABI.
pub const Value = extern struct {
    tag: Tag = .nil,
    payload: Payload = .{ .integer = 0 },
    /// An Integer value.
    pub fn integer(n: i64) Value {
        return .{ .tag = .integer, .payload = .{ .integer = n } };
    }
    /// A Float value.
    pub fn float(n: f64) Value {
        return .{ .tag = .float, .payload = .{ .float = n } };
    }
};
/// One Hash entry.
pub const Pair = extern struct { key: Value, value: Value };
/// Runtime services for the duration of one native method call; `data` is
/// opaque and must be passed back as each function's first argument.
pub const Context = extern struct {
    data: *anyopaque,
    /// Call-scoped, 16-byte-aligned storage. NULL on allocation failure.
    alloc: *const fn (*anyopaque, usize) callconv(.c) ?[*]u8,
    /// Copies exception name and message immediately. First raise wins.
    raise: *const fn (*anyopaque, Bytes, Bytes) callconv(.c) void,
    /// Read an instance variable (name including the `@`) of an object handle
    /// into the out value; an unset one reads as nil. Returns 0 on success,
    /// non-zero for a non-object or a bad name.
    get_ivar: *const fn (*anyopaque, Value, Bytes, *Value) callconv(.c) c_int,
    /// Set an instance variable of an object handle. Returns 0 on success.
    set_ivar: *const fn (*anyopaque, Value, Bytes, Value) callconv(.c) c_int,
};
/// A native method: context, receiver, arguments and count, and the out
/// parameter for the result. Return 0 on success. If the method called
/// `raise`, that exception is raised whatever it returns; otherwise a
/// non-zero return raises `RuntimeError`.
pub const Call = *const fn (*const Context, Value, [*]const Value, usize, *Value) callconv(.c) c_int;
/// One method an extension registers.
pub const Method = extern struct {
    name: ?[*:0]const u8,
    arity: u32,
    call: ?Call,
    /// 0 = singleton/module method, 1 = instance method.
    instance: u32 = 0,
};
/// A class an extension defines, with its methods. Names must be constant
/// style (start upper case, alphanumerics and `_`).
pub const Class = extern struct { name: ?[*:0]const u8, methods: ?[*]const Method = null, method_count: usize = 0 };
/// The descriptor `fola_ext_init` returns: the module name, its module
/// methods, and its classes. It must stay valid while the library is loaded.
pub const Extension = extern struct {
    version: u32,
    name: ?[*:0]const u8,
    methods: ?[*]const Method,
    method_count: usize,
    classes: ?[*]const Class = null,
    class_count: usize = 0,
};
/// The signature of `fola_ext_init`, the one symbol an extension exports.
/// Return null to refuse loading (for example on an unsupported ABI version).
pub const Init = *const fn (u32) callconv(.c) ?*const Extension;
