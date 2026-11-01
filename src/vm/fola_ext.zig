//! fola_ext C ABI v1. Descriptors and names must remain valid until unload.
//! No Zig runtime types or allocators cross the shared-library boundary.
pub const abi_version: u32 = 1;
pub const Method = extern struct {
    name: ?[*:0]const u8,
    arity: u32,
    /// Returns zero on success; any other status raises RuntimeError.
    call: ?*const fn ([*]const i64, usize, *i64) callconv(.c) c_int,
};
pub const Extension = extern struct {
    version: u32,
    /// A top-level module constant, e.g. NativeMath.
    name: ?[*:0]const u8,
    methods: ?[*]const Method,
    method_count: usize,
};
pub const Init = *const fn (u32) callconv(.c) ?*const Extension;
