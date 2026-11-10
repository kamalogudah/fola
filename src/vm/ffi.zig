//! C ABI loading and calls. Headers and ABI layout come from libffi via
//! @cImport; each Library owns its handles and stable, prepared signatures.
const std = @import("std");
const builtin = @import("builtin");
/// Whether the host can load C libraries: not on WASI, nor in a program
/// whose root declares `fola_ffi = false` (the native runtime, which
/// doesn't link libffi so that standalone executables need nothing but
/// libc).
pub const supported = builtin.os.tag != .wasi and !(@hasDecl(@import("root"), "fola_ffi") and !@import("root").fola_ffi);
/// libffi's C API: the real headers when `supported`, otherwise the inert
/// stand-ins in `ffi_none.zig`, so callers compile on every host.
pub const c = if (supported) @cImport({
    @cInclude("ffi.h");
}) else @import("ffi_none.zig");
/// Why an FFI operation failed. `InvalidName` is a library or symbol name
/// containing a NUL byte; `InvalidSignature` is a type not allowed in that
/// position, a duplicate struct field, or a signature libffi rejects.
pub const Error = error{ OutOfMemory, LibraryNotFound, MissingSymbol, InvalidSignature, InvalidName };
/// The C types `FFI::Library#attach_function` and `layout` accept: `int`
/// (C `int`), `string` (a NUL-terminated `char *`), `pointer` (`void *`),
/// `int_array`/`string_array` (pointers to arrays, arguments only), and
/// `void` (return type only).
pub const Type = enum {
    int,
    string,
    pointer,
    int_array,
    string_array,
    void,
    /// The libffi type descriptor used to prepare a call with this type.
    pub fn abi(self: Type) *c.ffi_type {
        return switch (self) {
            .int => &c.ffi_type_sint32,
            .string, .pointer, .int_array, .string_array => &c.ffi_type_pointer,
            .void => &c.ffi_type_void,
        };
    }
    /// The C `sizeof` of a value of this type (0 for `void`).
    pub fn size(self: Type) usize {
        return switch (self) {
            .int => @sizeOf(c_int),
            .string, .pointer, .int_array, .string_array => @sizeOf(usize),
            .void => 0,
        };
    }
    /// The C `_Alignof` of a value of this type (1 for `void`).
    pub fn alignment(self: Type) usize {
        return switch (self) {
            .int => @alignOf(c_int),
            .string, .pointer, .int_array, .string_array => @alignOf(usize),
            .void => 1,
        };
    }
};
/// Storage for one argument or return value, wide enough for libffi's
/// widened integral returns (`ffi_arg`).
pub const Slot = extern union { integer: c_int, pointer: ?*anyopaque, word: c.ffi_arg };
/// An attached C function: its address and a libffi call interface prepared
/// once at `attach` time and reused for every call.
pub const Function = struct {
    address: *const fn () callconv(.c) void,
    cif: c.ffi_cif,
    args: []Type,
    abi_args: [][*c]c.ffi_type,
    result: Type,
    /// Call the function with one `Slot` per argument. `pointers` is caller
    /// scratch of the same length that receives the argument addresses libffi
    /// needs. An `int` result is narrowed back from libffi's widened word.
    pub fn call(self: *Function, slots: []Slot, pointers: []?*anyopaque) Slot {
        for (slots, pointers) |*slot, *ptr| ptr.* = slot;
        var result: Slot = .{ .word = 0 };
        c.ffi_call(&self.cif, self.address, &result, pointers.ptr);
        // libffi widens small integral returns to ffi_arg, including on big endian hosts.
        if (self.result == .int) result.integer = @truncate(@as(c.ffi_sarg, @bitCast(result.word)));
        return result;
    }
    fn deinit(self: *Function, allocator: std.mem.Allocator) void {
        allocator.free(self.args);
        allocator.free(self.abi_args);
        allocator.destroy(self);
    }
};
/// One field of an `FFI::Struct` layout, at a byte offset from the struct start.
pub const Field = struct { name: []const u8, kind: Type, offset: usize };
/// The state behind a Fola module that `extend FFI::Library`: the shared
/// libraries it has opened (`ffi_lib`), its attached functions by Fola method
/// name, and, for `FFI::Struct` subclasses, the C struct layout.
pub const Library = struct {
    handles: std.ArrayList(std.DynLib) = .empty,
    functions: std.StringHashMapUnmanaged(*Function) = .empty,
    fields: std.ArrayList(Field) = .empty,
    size: usize = 0,
    alignment: usize = 1,
    /// Close every opened library and free the functions, fields and the
    /// `Library` itself. Takes an untyped pointer so it can be stored as the
    /// owning object's finalizer.
    pub fn destroy(raw: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *Library = @ptrCast(@alignCast(raw));
        var it = self.functions.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        self.functions.deinit(allocator);
        if (supported) for (self.handles.items) |*lib| lib.close();
        self.handles.deinit(allocator);
        for (self.fields.items) |field| allocator.free(field.name);
        self.fields.deinit(allocator);
        allocator.destroy(self);
    }
    /// Open the shared library `name` (a path or soname; `"c"` means the C
    /// library) and add it to the libraries searched by `attach`. Opening any
    /// library permanently blocks garbage collection, since C code may hold heap
    /// pointers the collector cannot see.
    pub fn open(self: *Library, allocator: std.mem.Allocator, name: []const u8) Error!void {
        if (std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidName;
        if (!supported) return error.LibraryNotFound;
        var lib = if (std.mem.eql(u8, name, "c")) blk: {
            const names: []const []const u8 = if (builtin.os.tag.isDarwin()) &.{"/usr/lib/libSystem.B.dylib"} else &.{ "libc.so.6", "libc.so" };
            for (names) |candidate| break :blk std.DynLib.open(candidate) catch continue;
            return error.LibraryNotFound;
        } else std.DynLib.open(name) catch return error.LibraryNotFound;
        errdefer lib.close();
        try self.handles.append(allocator, lib);
        // C code may now hold heap pointers (callback data, buffers) that
        // the collector can't see.
        @import("gc_heap.zig").blockCollection();
    }
    /// Look `symbol` up in the opened libraries (first match wins) and register
    /// it as method `name` with the given argument and return types. Attaching a
    /// name again replaces the previous function.
    pub fn attach(self: *Library, allocator: std.mem.Allocator, name: []const u8, symbol: []const u8, args: []const Type, result: Type) Error!void {
        if (std.mem.indexOfScalar(u8, symbol, 0) != null) return error.InvalidName;
        if (result == .int_array or result == .string_array) return error.InvalidSignature;
        for (args) |arg| if (arg == .void) return error.InvalidSignature;
        if (!supported) return error.MissingSymbol;
        const z = try allocator.dupeZ(u8, symbol);
        defer allocator.free(z);
        const address = for (self.handles.items) |*lib| {
            if (lib.lookup(*const fn () callconv(.c) void, z)) |p| break p;
        } else return error.MissingSymbol;
        const f = try allocator.create(Function);
        errdefer allocator.destroy(f);
        const types = try allocator.dupe(Type, args);
        errdefer allocator.free(types);
        const abi_args = try allocator.alloc([*c]c.ffi_type, args.len);
        errdefer allocator.free(abi_args);
        for (args, abi_args) |arg, *a| a.* = arg.abi();
        f.* = .{ .address = address, .cif = undefined, .args = types, .abi_args = abi_args, .result = result };
        if (c.ffi_prep_cif(&f.cif, c.FFI_DEFAULT_ABI, std.math.cast(c_uint, args.len) orelse return error.InvalidSignature, result.abi(), abi_args.ptr) != c.FFI_OK) return error.InvalidSignature;
        const key = try allocator.dupe(u8, name);
        errdefer allocator.free(key);
        const entry = try self.functions.getOrPut(allocator, key);
        if (entry.found_existing) {
            allocator.free(key);
            entry.value_ptr.*.deinit(allocator);
        }
        entry.value_ptr.* = f;
    }
    /// Append a struct field, placed at the next offset aligned for `kind` the
    /// way a C compiler would lay it out.
    pub fn addField(self: *Library, allocator: std.mem.Allocator, name: []const u8, kind: Type) Error!void {
        if (kind == .void or kind == .int_array or kind == .string_array) return error.InvalidSignature;
        for (self.fields.items) |field| if (std.mem.eql(u8, field.name, name)) return error.InvalidSignature;
        const key = try allocator.dupe(u8, name);
        errdefer allocator.free(key);
        const offset = std.mem.alignForward(usize, self.size, kind.alignment());
        try self.fields.append(allocator, .{ .name = key, .kind = kind, .offset = offset });
        self.size = offset + kind.size();
        self.alignment = @max(self.alignment, kind.alignment());
    }
    /// The struct's `sizeof`, including trailing padding to its alignment.
    pub fn byteSize(self: *const Library) usize {
        return std.mem.alignForward(usize, self.size, self.alignment);
    }
};

test "FFI library owns handles and prepared signatures without leaks" {
    const allocator = std.testing.allocator;
    const lib = try allocator.create(Library);
    lib.* = .{};
    defer Library.destroy(lib, allocator);
    try std.testing.expectError(error.LibraryNotFound, lib.open(allocator, "fola-nonexistent-library.so"));
    try lib.open(allocator, "c");
    try std.testing.expectError(error.MissingSymbol, lib.attach(allocator, "missing", "fola_missing_symbol", &.{}, .int));
    try std.testing.expectError(error.InvalidSignature, lib.attach(allocator, "bad", "abs", &.{.void}, .int));
    try lib.attach(allocator, "absolute", "abs", &.{.int}, .int);
    // Rebinding frees the old prepared signature and preserves the map key.
    try lib.attach(allocator, "absolute", "abs", &.{.int}, .int);
    var slots = [_]Slot{.{ .integer = -123 }};
    var pointers: [1]?*anyopaque = undefined;
    try std.testing.expectEqual(@as(c_int, 123), lib.functions.get("absolute").?.call(&slots, &pointers).integer);
}

test "FFI struct layout matches native C alignment and padding" {
    const Record = extern struct { number: c_int, text: ?*anyopaque, tail: c_int };
    const allocator = std.testing.allocator;
    const lib = try allocator.create(Library);
    lib.* = .{};
    defer Library.destroy(lib, allocator);
    try lib.addField(allocator, "number", .int);
    try lib.addField(allocator, "text", .string);
    try lib.addField(allocator, "tail", .int);
    try std.testing.expectEqual(@sizeOf(Record), lib.byteSize());
    try std.testing.expectEqual(@offsetOf(Record, "text"), lib.fields.items[1].offset);
    try std.testing.expectEqual(@offsetOf(Record, "tail"), lib.fields.items[2].offset);
}
