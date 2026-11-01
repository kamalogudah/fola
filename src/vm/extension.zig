const std = @import("std");
pub const abi = @import("fola_ext.zig");
pub const suffix = switch (@import("builtin").os.tag) {
    .windows => ".dll",
    .macos, .ios, .tvos, .watchos, .visionos => ".dylib",
    else => ".so",
};
pub const Error = error{ LibraryNotFound, MissingInit, InitializationFailed, AbiMismatch, InvalidDescriptor };
pub const Library = struct {
    handle: std.DynLib,
    descriptor: *const abi.Extension,

    pub fn open(path: []const u8) Error!Library {
        if (std.mem.indexOfScalar(u8, path, 0) != null) return error.LibraryNotFound;
        var handle = std.DynLib.open(path) catch return error.LibraryNotFound;
        errdefer handle.close();
        const init = handle.lookup(abi.Init, "fola_ext_init") orelse return error.MissingInit;
        const descriptor = init(abi.abi_version) orelse return error.InitializationFailed;
        if (descriptor.version != abi.abi_version) return error.AbiMismatch;
        const name = std.mem.span(descriptor.name orelse return error.InvalidDescriptor);
        if (name.len == 0 or !std.ascii.isUpper(name[0])) return error.InvalidDescriptor;
        for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return error.InvalidDescriptor;
        if (descriptor.method_count > 4096) return error.InvalidDescriptor;
        if (descriptor.method_count != 0 and descriptor.methods == null) return error.InvalidDescriptor;
        for (0..descriptor.method_count) |i| {
            const method = descriptor.methods.?[i];
            const method_name = std.mem.span(method.name orelse return error.InvalidDescriptor);
            if (method_name.len == 0 or method.call == null or method.arity > 1024) return error.InvalidDescriptor;
            for (descriptor.methods.?[0..i]) |previous| {
                if (std.mem.eql(u8, method_name, std.mem.span(previous.name.?))) return error.InvalidDescriptor;
            }
        }
        return .{ .handle = handle, .descriptor = descriptor };
    }

    pub fn close(self: *Library) void {
        self.handle.close();
    }
};
