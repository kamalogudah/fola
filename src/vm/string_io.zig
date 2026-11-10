//! A small in-memory, StringIO-like stream.

const std = @import("std");

/// Errors a `StringIO` operation can return.
pub const Error = error{OutOfMemory, InvalidPosition};

/// An in-memory read/write stream over a growable byte buffer with a single
/// cursor shared by reads and writes, like Ruby's `StringIO`.
pub const StringIO = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8) = .empty,
    position: usize = 0,

    /// A stream holding a copy of `initial`, positioned at the start.
    pub fn init(allocator: std.mem.Allocator, initial: []const u8) Error!StringIO {
        var result = StringIO{ .allocator = allocator };
        try result.buffer.appendSlice(allocator, initial);
        return result;
    }

    /// Free the buffer.
    pub fn deinit(self: *StringIO) void { self.buffer.deinit(self.allocator); }
    /// The whole buffer, regardless of position (`StringIO#string`). Invalidated
    /// by the next write.
    pub fn string(self: *const StringIO) []const u8 { return self.buffer.items; }
    /// Whether the cursor is at (or past) the end of the buffer.
    pub fn eof(self: *const StringIO) bool { return self.position >= self.buffer.items.len; }
    /// The cursor's byte offset (`StringIO#pos`).
    pub fn tell(self: *const StringIO) usize { return self.position; }
    /// Move the cursor back to the start.
    pub fn rewind(self: *StringIO) void { self.position = 0; }

    /// Move the cursor to byte `position`; `InvalidPosition` if that is past the
    /// end of the buffer.
    pub fn seek(self: *StringIO, position: usize) Error!void {
        if (position > self.buffer.items.len) return error.InvalidPosition;
        self.position = position;
    }

    /// Up to `count` bytes from the cursor (everything to the end when null),
    /// advancing past them. Returns an empty slice at end of stream. The slice
    /// borrows the buffer and is invalidated by the next write.
    pub fn read(self: *StringIO, count: ?usize) []const u8 {
        const amount = if (count) |n| @min(n, self.buffer.items.len -| self.position) else self.buffer.items.len -| self.position;
        const result = self.buffer.items[self.position .. self.position + amount];
        self.position += amount;
        return result;
    }

    /// Write `bytes` at the cursor, overwriting existing bytes and growing the
    /// buffer as needed, then advance past them. Returns `bytes.len`.
    pub fn write(self: *StringIO, bytes: []const u8) Error!usize {
        if (self.position > self.buffer.items.len) return error.InvalidPosition;
        const end = self.position + bytes.len;
        if (end > self.buffer.items.len) try self.buffer.resize(self.allocator, end);
        @memcpy(self.buffer.items[self.position..end], bytes);
        self.position = end;
        return bytes.len;
    }
};

test "StringIO reads, writes, and seeks" {
    var io = try StringIO.init(std.testing.allocator, "abc");
    defer io.deinit();
    try std.testing.expectEqualStrings("ab", io.read(2));
    _ = try io.write("X");
    io.rewind();
    try std.testing.expectEqualStrings("abX", io.read(null));
}
