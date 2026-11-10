//! The slice of libffi's C API that `ffi.zig` and the evaluator name, for
//! hosts without dynamic loading (WASI). Nothing can be opened there, so
//! these are never called with a real signature; preparing one fails.
/// Stand-in for libffi's `ffi_type`; only `size` is modelled.
pub const ffi_type = extern struct { size: usize = 0 };
/// Stand-in for libffi's `ffi_type_sint32`.
pub var ffi_type_sint32: ffi_type = .{ .size = 4 };
/// Stand-in for libffi's `ffi_type_pointer`.
pub var ffi_type_pointer: ffi_type = .{ .size = @sizeOf(usize) };
/// Stand-in for libffi's `ffi_type_void`.
pub var ffi_type_void: ffi_type = .{};
/// libffi's unsigned widened return word.
pub const ffi_arg = usize;
/// libffi's signed widened return word.
pub const ffi_sarg = isize;
/// libffi's calling-convention selector.
pub const ffi_abi = c_uint;
/// libffi's status code type.
pub const ffi_status = c_uint;
/// libffi's success status.
pub const FFI_OK: ffi_status = 0;
/// libffi's unsupported-ABI status, returned by every preparation here.
pub const FFI_BAD_ABI: ffi_status = 2;
/// libffi's platform default calling convention.
pub const FFI_DEFAULT_ABI: ffi_abi = 0;
/// Stand-in for a prepared call interface.
pub const ffi_cif = extern struct { nargs: c_uint = 0 };
/// Stand-in for a libffi closure (a C-callable trampoline).
pub const ffi_closure = extern struct { unused: usize = 0 };

/// Always fails with `FFI_BAD_ABI`: no signature can be prepared here.
pub fn ffi_prep_cif(_: *ffi_cif, _: ffi_abi, _: c_uint, _: [*c]ffi_type, _: [*c][*c]ffi_type) ffi_status {
    return FFI_BAD_ABI;
}
/// Unreachable, since no call interface can be prepared.
pub fn ffi_call(_: *ffi_cif, _: ?*const fn () callconv(.c) void, _: ?*anyopaque, _: [*c]?*anyopaque) void {
    unreachable;
}
/// Always null: closures can't be allocated here.
pub fn ffi_closure_alloc(_: usize, _: *?*anyopaque) ?*anyopaque {
    return null;
}
/// No-op counterpart of `ffi_closure_alloc`.
pub fn ffi_closure_free(_: ?*anyopaque) void {}
/// Always fails with `FFI_BAD_ABI`.
pub fn ffi_prep_closure_loc(_: *ffi_closure, _: *ffi_cif, _: anytype, _: ?*anyopaque, _: ?*anyopaque) ffi_status {
    return FFI_BAD_ABI;
}
