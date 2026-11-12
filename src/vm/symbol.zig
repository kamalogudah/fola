//! Symbol helpers. Symbols are immutable UTF-8 names in the runtime.

const std = @import("std");

/// Errors the interner can return.
pub const Error = error{OutOfMemory};

/// `Symbol#to_s`: a symbol and its name share a representation, so this is the
/// identity on the name bytes.
pub fn toString(symbol: []const u8) []const u8 {
    return symbol;
}

/// `String#to_sym`: the identity on the bytes; use `Interner.intern` when the
/// symbol must outlive `string`.
pub fn toSymbol(string: []const u8) []const u8 {
    return string;
}

/// Deduplicates symbol names so that equal names share one owned allocation,
/// making symbol identity a pointer comparison.
pub const Interner = struct {
    allocator: std.mem.Allocator,
    values: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// An empty interner whose names are allocated with `allocator`.
    pub fn init(allocator: std.mem.Allocator) Interner {
        return .{ .allocator = allocator };
    }

    /// Free every interned name. Slices returned by `intern` become invalid.
    pub fn deinit(self: *Interner) void {
        var it = self.values.valueIterator();
        while (it.next()) |value| self.allocator.free(value.*);
        self.values.deinit(self.allocator);
    }

    /// The canonical copy of `name`, allocating it on first use. Every call with
    /// equal bytes returns the same slice (same pointer) until `deinit`.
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
