//! Loading native extensions: shared libraries written against the
//! `fola_ext` C ABI (`include/fola_ext.h`, `src/vm/fola_ext.zig`) that
//! register modules and classes with Fola methods. `require` of a native
//! extension opens it with `Library.open`, which validates the descriptor the
//! library's `fola_ext_init` returns before anything is registered.
const std = @import("std");
/// The extension ABI definitions shared with extension authors.
pub const abi = @import("fola_ext.zig");
/// The platform's shared library file extension, appended when `require`
/// looks for a native extension.
pub const suffix = switch (@import("builtin").os.tag) {
    .windows => ".dll",
    .macos, .ios, .tvos, .watchos, .visionos => ".dylib",
    else => ".so",
};
/// Why an extension failed to load: the file can't be opened (or this is
/// WASI), it exports no `fola_ext_init`, init returned null, it was built for
/// another ABI version, or its descriptor has an invalid or duplicate name or
/// method entry.
pub const Error = error{ LibraryNotFound, MissingInit, InitializationFailed, AbiMismatch, InvalidDescriptor };
/// An opened, validated native extension and its descriptor.
pub const Library = struct {
    handle: std.DynLib,
    descriptor: *const abi.Extension,

    /// Open the shared library at `path`, call its `fola_ext_init` with this
    /// runtime's ABI version, and validate the returned descriptor. Opening an
    /// extension permanently blocks garbage collection, since native code may
    /// hold heap pointers the collector cannot see.
    pub fn open(path: []const u8) Error!Library {
        if (std.mem.indexOfScalar(u8, path, 0) != null) return error.LibraryNotFound;
        if (@import("builtin").os.tag == .wasi) return error.LibraryNotFound;
        var handle = std.DynLib.open(path) catch return error.LibraryNotFound;
        errdefer handle.close();
        // Native code may hold heap pointers the collector can't see.
        @import("gc_heap.zig").blockCollection();
        const init = handle.lookup(abi.Init, "fola_ext_init") orelse return error.MissingInit;
        const descriptor = init(abi.abi_version) orelse return error.InitializationFailed;
        if (descriptor.version != abi.abi_version) return error.AbiMismatch;
        try validateName(descriptor.name);
        try validateMethods(descriptor.methods, descriptor.method_count, false);
        if (descriptor.class_count > 4096 or (descriptor.class_count != 0 and descriptor.classes == null)) return error.InvalidDescriptor;
        for (0..descriptor.class_count) |i| {
            const class = descriptor.classes.?[i];
            try validateName(class.name);
            if (std.mem.eql(u8, std.mem.span(class.name.?), std.mem.span(descriptor.name.?))) return error.InvalidDescriptor;
            for (descriptor.classes.?[0..i]) |previous| {
                if (std.mem.eql(u8, std.mem.span(class.name.?), std.mem.span(previous.name.?))) return error.InvalidDescriptor;
            }
            try validateMethods(class.methods, class.method_count, true);
        }
        return .{ .handle = handle, .descriptor = descriptor };
    }

    /// Close the library handle. Pointers into its descriptor become invalid.
    pub fn close(self: *Library) void {
        if (@import("builtin").os.tag == .wasi) return;
        self.handle.close();
    }
};

fn validateName(name_ptr: ?[*:0]const u8) Error!void {
    const name = std.mem.span(name_ptr orelse return error.InvalidDescriptor);
    if (name.len == 0 or !std.ascii.isUpper(name[0])) return error.InvalidDescriptor;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return error.InvalidDescriptor;
}
fn validateMethods(methods: ?[*]const abi.Method, count: usize, instances: bool) Error!void {
    if (count > 4096 or (count != 0 and methods == null)) return error.InvalidDescriptor;
    for (0..count) |i| {
        const method = methods.?[i];
        const name = std.mem.span(method.name orelse return error.InvalidDescriptor);
        if (name.len == 0 or method.call == null or method.arity > 1024 or method.instance > 1 or (!instances and method.instance != 0)) return error.InvalidDescriptor;
        for (methods.?[0..i]) |previous| {
            if (method.instance == previous.instance and std.mem.eql(u8, name, std.mem.span(previous.name.?))) return error.InvalidDescriptor;
        }
    }
}
