//! C ABI loading and calls. Headers and ABI layout come from libffi via
//! @cImport; each Library owns its handles and stable, prepared signatures.
const std = @import("std");
const builtin = @import("builtin");
/// Whether the host can load C libraries: not on WASI, nor in a program
/// whose root declares `fola_ffi = false` (the native runtime, which
/// doesn't link libffi so that standalone executables need nothing but
/// libc).
pub const supported = builtin.os.tag != .wasi and !(@hasDecl(@import("root"), "fola_ffi") and !@import("root").fola_ffi);
pub const c = if (supported) @cImport({
    @cInclude("ffi.h");
}) else @import("ffi_none.zig");
pub const Error = error{ OutOfMemory, LibraryNotFound, MissingSymbol, InvalidSignature, InvalidName };
pub const Type = enum {
    int,
    string,
    pointer,
    int_array,
    string_array,
    void,
    pub fn abi(self: Type) *c.ffi_type {
        return switch (self) {
            .int => &c.ffi_type_sint32,
            .string, .pointer, .int_array, .string_array => &c.ffi_type_pointer,
            .void => &c.ffi_type_void,
        };
    }
    pub fn size(self: Type) usize {
        return switch (self) {
            .int => @sizeOf(c_int),
            .string, .pointer, .int_array, .string_array => @sizeOf(usize),
            .void => 0,
        };
    }
    pub fn alignment(self: Type) usize {
        return switch (self) {
            .int => @alignOf(c_int),
            .string, .pointer, .int_array, .string_array => @alignOf(usize),
            .void => 1,
        };
    }
};
pub const Slot = extern union { integer: c_int, pointer: ?*anyopaque, word: c.ffi_arg };
pub const Function = struct {
    address: *const fn () callconv(.c) void,
    cif: c.ffi_cif,
    args: []Type,
    abi_args: [][*c]c.ffi_type,
    result: Type,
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
pub const Field = struct { name: []const u8, kind: Type, offset: usize };
pub const Library = struct {
    handles: std.ArrayList(std.DynLib) = .empty,
    functions: std.StringHashMapUnmanaged(*Function) = .empty,
    fields: std.ArrayList(Field) = .empty,
    size: usize = 0,
    alignment: usize = 1,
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
