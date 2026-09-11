//! Symbol helpers. Symbols are immutable UTF-8 names in the runtime.

const std = @import("std");

pub const Error = error{OutOfMemory};

pub fn toString(symbol: []const u8) []const u8 {
    return symbol;
}

pub fn toSymbol(string: []const u8) []const u8 {
    return string;
}

pub const Interner = struct {
    allocator: std.mem.Allocator,
    values: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) Interner {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Interner) void {
        var it = self.values.valueIterator();
        while (it.next()) |value| self.allocator.free(value.*);
        self.values.deinit(self.allocator);
    }

    pub fn intern(self: *Interner, name: []const u8) Error![]const u8 {
        if (self.values.get(name)) |existing| return existing;
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.values.put(self.allocator, owned, owned);
        return owned;
    }
};

test "symbols can be converted and interned" {
    try std.testing.expectEqualStrings("foo", toString("foo"));
    try std.testing.expectEqualStrings("foo", toSymbol("foo"));
    var interner = Interner.init(std.testing.allocator);
    defer interner.deinit();
    const a = try interner.intern("foo");
    const b = try interner.intern("foo");
    try std.testing.expectEqual(a.ptr, b.ptr);
}
