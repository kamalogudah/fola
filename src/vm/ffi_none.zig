//! The slice of libffi's C API that `ffi.zig` and the evaluator name, for
//! hosts without dynamic loading (WASI). Nothing can be opened there, so
//! these are never called with a real signature; preparing one fails.
pub const ffi_type = extern struct { size: usize = 0 };
pub var ffi_type_sint32: ffi_type = .{ .size = 4 };
pub var ffi_type_pointer: ffi_type = .{ .size = @sizeOf(usize) };
pub var ffi_type_void: ffi_type = .{};
pub const ffi_arg = usize;
pub const ffi_sarg = isize;
pub const ffi_abi = c_uint;
pub const ffi_status = c_uint;
pub const FFI_OK: ffi_status = 0;
pub const FFI_BAD_ABI: ffi_status = 2;
pub const FFI_DEFAULT_ABI: ffi_abi = 0;
pub const ffi_cif = extern struct { nargs: c_uint = 0 };
pub const ffi_closure = extern struct { unused: usize = 0 };

pub fn ffi_prep_cif(_: *ffi_cif, _: ffi_abi, _: c_uint, _: [*c]ffi_type, _: [*c][*c]ffi_type) ffi_status {
    return FFI_BAD_ABI;
}
pub fn ffi_call(_: *ffi_cif, _: ?*const fn () callconv(.c) void, _: ?*anyopaque, _: [*c]?*anyopaque) void {
    unreachable;
}
pub fn ffi_closure_alloc(_: usize, _: *?*anyopaque) ?*anyopaque {
    return null;
}
pub fn ffi_closure_free(_: ?*anyopaque) void {}
pub fn ffi_prep_closure_loc(_: *ffi_closure, _: *ffi_cif, _: anytype, _: ?*anyopaque, _: ?*anyopaque) ffi_status {
    return FFI_BAD_ABI;
}
