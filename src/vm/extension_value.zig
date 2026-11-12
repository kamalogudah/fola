//! Call-local marshalling. Runtime allocations use the evaluator's arena;
//! ABI buffers and handles use a temporary arena destroyed after result import.
const std = @import("std");
const value = @import("value");
const hash = @import("hash.zig");
/// The extension ABI being marshalled to and from.
pub const abi = @import("fola_ext.zig");
/// Marshalling failures: `TooDeep` beyond 64 levels of nesting,
/// `InvalidValue` for malformed ABI data or more than a million nodes in one
/// call, and `UnsupportedValue` for runtime values with no ABI form.
pub const Error = error{ OutOfMemory, InvalidValue, UnsupportedValue, TooDeep };
const limit = 64;
const max_items = 1_000_000;

/// The state of one native method call: the scratch arena for ABI buffers,
/// the runtime allocator for decoded results, the object handles passed out,
/// and any exception or failure the extension reported.
pub const Call = struct {
    scratch: std.mem.Allocator,
    runtime: std.mem.Allocator,
    handles: std.ArrayList(value.Value) = .empty,
    exception: ?struct { name: []const u8, message: []const u8 } = null,
    failure: ?Error = null,
    encoded_nodes: usize = 0,
    decoded_nodes: usize = 0,

    /// The `abi.Context` handed to the native method, bound to this call.
    pub fn context(self: *Call) abi.Context {
        return .{ .data = self, .alloc = alloc, .raise = raise, .get_ivar = getIvar, .set_ivar = setIvar };
    }
    fn from(data: *anyopaque) *Call {
        return @ptrCast(@alignCast(data));
    }
    fn alloc(data: *anyopaque, len: usize) callconv(.c) ?[*]u8 {
        const self = from(data);
        const buffer = self.scratch.alignedAlloc(u8, .@"16", len) catch {
            self.failure = error.OutOfMemory;
            return null;
        };
        return buffer.ptr;
    }
    fn raise(data: *anyopaque, name: abi.Bytes, message: abi.Bytes) callconv(.c) void {
        const self = from(data);
        if (self.exception != null or self.failure != null) return;
        const n = bytes(name) catch {
            self.failure = error.InvalidValue;
            return;
        };
        const m = bytes(message) catch {
            self.failure = error.InvalidValue;
            return;
        };
        const nc = self.scratch.dupe(u8, n) catch {
            self.failure = error.OutOfMemory;
            return;
        };
        const mc = self.scratch.dupe(u8, m) catch {
            self.failure = error.OutOfMemory;
            return;
        };
        self.exception = .{ .name = nc, .message = mc };
    }
    fn ivar(self: *Call, target: abi.Value, name: abi.Bytes) Error!struct { object: *value.Object, name: []const u8 } {
        const v = try self.decode(target, 0);
        if (v != .object) return error.InvalidValue;
        const key = try bytes(name);
        if (key.len < 2 or key[0] != '@' or key[1] == '@') return error.InvalidValue;
        return .{ .object = v.object, .name = key };
    }
    fn getIvar(data: *anyopaque, target: abi.Value, name: abi.Bytes, out: *abi.Value) callconv(.c) c_int {
        const self = from(data);
        const field = self.ivar(target, name) catch |err| {
            self.failure = err;
            return 1;
        };
        out.* = self.encode(field.object.ivars.get(field.name) orelse .nil, 0) catch |err| {
            self.failure = err;
            return 1;
        };
        return 0;
    }
    fn setIvar(data: *anyopaque, target: abi.Value, name: abi.Bytes, v: abi.Value) callconv(.c) c_int {
        const self = from(data);
        const field = self.ivar(target, name) catch |err| {
            self.failure = err;
            return 1;
        };
        const decoded = self.decode(v, 0) catch |err| {
            self.failure = err;
            return 1;
        };
        const key = self.runtime.dupe(u8, field.name) catch {
            self.failure = error.OutOfMemory;
            return 1;
        };
        field.object.ivars.put(self.runtime, key, decoded) catch {
            self.failure = error.OutOfMemory;
            return 1;
        };
        return 0;
    }
    /// Convert a runtime value to its ABI form, copying strings and collections
    /// into scratch memory; objects and classes become handles. `depth` is the
    /// current nesting level (pass 0).
    pub fn encode(self: *Call, v: value.Value, depth: usize) Error!abi.Value {
        if (depth > limit) return error.TooDeep;
        self.encoded_nodes += 1;
        if (self.encoded_nodes > max_items) return error.InvalidValue;
        return switch (v) {
            .nil => .{},
            .boolean => |b| .{ .tag = .boolean, .payload = .{ .boolean = @intFromBool(b) } },
            .integer => |n| abi.Value.integer(n),
            .float => |n| abi.Value.float(n),
            .string, .symbol => |s| blk: {
                if (s.len > max_items) return error.InvalidValue;
                const copy = try self.scratch.dupe(u8, s);
                break :blk .{ .tag = if (v == .string) .string else .symbol, .payload = .{ .bytes = .{ .data = copy.ptr, .len = copy.len } } };
            },
            .big_integer => |big| blk: {
                const digits = big.managed.toString(self.scratch, 10, .lower) catch return error.OutOfMemory;
                if (digits.len > max_items) return error.InvalidValue;
                break :blk .{ .tag = .big_integer, .payload = .{ .bytes = .{ .data = digits.ptr, .len = digits.len } } };
            },
            .array => |list| blk: {
                if (list.items.len > max_items) return error.InvalidValue;
                const items = try self.scratch.alloc(abi.Value, list.items.len);
                for (list.items, items) |item, *out| out.* = try self.encode(item, depth + 1);
                break :blk .{ .tag = .array, .payload = .{ .array = .{ .data = items.ptr, .len = items.len } } };
            },
            .hash => |table| blk: {
                if (table.entries.count() > max_items) return error.InvalidValue;
                const pairs = try self.scratch.alloc(abi.Pair, table.entries.count());
                var it = table.entries.iterator();
                var i: usize = 0;
                while (it.next()) |entry| : (i += 1) pairs[i] = .{
                    .key = try self.encode(hash.decodeKey(entry.key_ptr.*), depth + 1),
                    .value = try self.encode(entry.value_ptr.*, depth + 1),
                };
                break :blk .{ .tag = .hash, .payload = .{ .hash = .{ .data = pairs.ptr, .len = pairs.len } } };
            },
            .object, .class => blk: {
                try self.handles.append(self.scratch, v);
                break :blk .{ .tag = if (v == .object) .object else .class, .payload = .{ .handle = self.handles.items.len } };
            },
            else => error.UnsupportedValue,
        };
    }
    /// Convert an ABI value returned by the extension into a runtime value,
    /// copying its data with the runtime allocator. Handles must be ones this
    /// call passed out. `depth` is the current nesting level (pass 0).
    pub fn decode(self: *Call, v: abi.Value, depth: usize) Error!value.Value {
        if (depth > limit) return error.TooDeep;
        self.decoded_nodes += 1;
        if (self.decoded_nodes > max_items) return error.InvalidValue;
        return switch (v.tag) {
            .nil => .nil,
            .boolean => if (v.payload.boolean <= 1) .{ .boolean = v.payload.boolean == 1 } else error.InvalidValue,
            .integer => .{ .integer = v.payload.integer },
            .float => .{ .float = v.payload.float },
            .string, .symbol => blk: {
                const copy = try self.runtime.dupe(u8, try bytes(v.payload.bytes));
                break :blk if (v.tag == .string) .{ .string = copy } else .{ .symbol = copy };
            },
            .big_integer => blk: {
                const digits = try bytes(v.payload.bytes);
                const start: usize = if (digits.len > 0 and digits[0] == '-') 1 else 0;
                if (digits.len == start) return error.InvalidValue;
                for (digits[start..]) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidValue;
                const big = try self.runtime.create(value.BigInteger);
                big.managed = try std.math.big.int.Managed.init(self.runtime);
                big.managed.setString(10, digits) catch {
                    big.managed.deinit();
                    return error.OutOfMemory;
                };
                break :blk .{ .big_integer = big };
            },
            .array => blk: {
                const items = try slice(abi.Value, v.payload.array.data, v.payload.array.len);
                const list = try self.runtime.create(value.Array);
                list.* = .empty;
                for (items) |item| try list.append(self.runtime, try self.decode(item, depth + 1));
                break :blk .{ .array = list };
            },
            .hash => blk: {
                const pairs = try slice(abi.Pair, v.payload.hash.data, v.payload.hash.len);
                const table = hash.create(self.runtime) catch return error.OutOfMemory;
                for (pairs) |pair| {
                    const key = try self.decode(pair.key, depth + 1);
                    const item = try self.decode(pair.value, depth + 1);
                    _ = hash.set(table, self.runtime, key, item) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidValue;
                }
                break :blk .{ .hash = table };
            },
            .object, .class => blk: {
                if (v.payload.handle == 0 or v.payload.handle > self.handles.items.len) return error.InvalidValue;
                const original = self.handles.items[v.payload.handle - 1];
                if ((v.tag == .object and original != .object) or (v.tag == .class and original != .class)) return error.InvalidValue;
                break :blk original;
            },
            _ => error.InvalidValue,
        };
    }
};
fn slice(comptime T: type, ptr: ?[*]const T, len: usize) Error![]const T {
    if (len > max_items or (ptr == null and len != 0)) return error.InvalidValue;
    return if (ptr) |p| p[0..len] else &.{};
}
fn bytes(v: abi.Bytes) Error![]const u8 {
    return slice(u8, v.data, v.len);
}

test "native extension marshalling round trips standard types and isolates buffers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var call = Call{ .scratch = a, .runtime = a };
    var cls = value.Class{ .name = "Box" };
    var obj = value.Object{ .class = &cls };
    const big = try a.create(value.BigInteger);
    big.managed = try std.math.big.int.Managed.init(a);
    try big.managed.setString(10, "-123456789012345678901234567890");
    const table = try hash.create(a);
    _ = try hash.set(table, a, .{ .symbol = "key" }, .{ .string = "a\x00b" });
    _ = try hash.set(table, a, .{ .string = "key" }, .{ .boolean = false });
    var list: value.Array = .empty;
    const originals = [_]value.Value{
        .nil,                                 .{ .boolean = false },                .{ .boolean = true },
        .{ .integer = std.math.minInt(i64) }, .{ .integer = std.math.maxInt(i64) }, .{ .float = -1.25 },
        .{ .float = std.math.inf(f64) },      .{ .string = "a\x00b" },              .{ .string = "" },
        .{ .symbol = "key" },                 .{ .big_integer = big },              .{ .hash = table },
        .{ .object = &obj },                  .{ .class = &cls },
    };
    try list.appendSlice(a, &originals);
    const encoded = try call.encode(.{ .array = &list }, 0);
    const decoded = try call.decode(encoded, 0);
    try std.testing.expect((value.Value{ .array = &list }).equals(decoded));
    try std.testing.expect(list.items.ptr != decoded.array.items.ptr);
    try std.testing.expect(originals[7].string.ptr != decoded.array.items[7].string.ptr);
    const nan = try call.decode(try call.encode(.{ .float = std.math.nan(f64) }, 0), 0);
    try std.testing.expect(std.math.isNan(nan.float));
}

test "native extension marshalling rejects malformed values cycles and unsupported types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var call = Call{ .scratch = a, .runtime = a };
    const bad = [_]abi.Value{
        .{ .tag = @enumFromInt(999) },
        .{ .tag = .boolean, .payload = .{ .boolean = 2 } },
        .{ .tag = .string, .payload = .{ .bytes = .{ .len = 1 } } },
        .{ .tag = .array, .payload = .{ .array = .{ .len = 1 } } },
        .{ .tag = .hash, .payload = .{ .hash = .{ .len = 1 } } },
        .{ .tag = .object, .payload = .{ .handle = 1 } },
        .{ .tag = .big_integer, .payload = .{ .bytes = .{} } },
        .{ .tag = .big_integer, .payload = .{ .bytes = .{ .data = "1x", .len = 2 } } },
    };
    for (bad) |v| try std.testing.expectError(error.InvalidValue, call.decode(v, 0));
    var cls = value.Class{ .name = "Box" };
    var handle = try call.encode(.{ .class = &cls }, 0);
    handle.tag = .object;
    try std.testing.expectError(error.InvalidValue, call.decode(handle, 0));
    var list: value.Array = .empty;
    try list.append(a, .{ .array = &list });
    try std.testing.expectError(error.TooDeep, call.encode(.{ .array = &list }, 0));
    var recursive: abi.Value = .{ .tag = .array };
    recursive.payload = .{ .array = .{ .data = @ptrCast(&recursive), .len = 1 } };
    try std.testing.expectError(error.TooDeep, call.decode(recursive, 0));
    var function = value.UserFunction{ .name = "f", .params = &.{}, .body = undefined };
    try std.testing.expectError(error.UnsupportedValue, call.encode(.{ .function = &function }, 0));
}

test "native extension context copies exceptions and handles allocation failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var call = Call{ .scratch = arena.allocator(), .runtime = arena.allocator() };
    const ctx = call.context();
    var message = [_]u8{ 'x', 0, 'y' };
    ctx.raise(ctx.data, .{ .data = "ArgumentError", .len = 13 }, .{ .data = &message, .len = 3 });
    message[0] = 'z';
    ctx.raise(ctx.data, .{ .data = "TypeError", .len = 9 }, .{});
    try std.testing.expectEqualStrings("ArgumentError", call.exception.?.name);
    try std.testing.expectEqualStrings("x\x00y", call.exception.?.message);
    const storage = ctx.alloc(ctx.data, 17).?;
    try std.testing.expect(@intFromPtr(storage) % 16 == 0);
    var empty: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&empty);
    var failing = Call{ .scratch = fixed.allocator(), .runtime = fixed.allocator() };
    const fail_ctx = failing.context();
    try std.testing.expect(fail_ctx.alloc(fail_ctx.data, 1) == null);
    try std.testing.expectEqual(error.OutOfMemory, failing.failure.?);
}
