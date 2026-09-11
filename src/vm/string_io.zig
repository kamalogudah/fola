//! A small in-memory, StringIO-like stream.

const std = @import("std");

pub const Error = error{OutOfMemory, InvalidPosition};

pub const StringIO = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8) = .empty,
    position: usize = 0,

    pub fn init(allocator: std.mem.Allocator, initial: []const u8) Error!StringIO {
        var result = StringIO{ .allocator = allocator };
        try result.buffer.appendSlice(allocator, initial);
        return result;
    }

    pub fn deinit(self: *StringIO) void { self.buffer.deinit(self.allocator); }
    pub fn string(self: *const StringIO) []const u8 { return self.buffer.items; }
    pub fn eof(self: *const StringIO) bool { return self.position >= self.buffer.items.len; }
    pub fn tell(self: *const StringIO) usize { return self.position; }
    pub fn rewind(self: *StringIO) void { self.position = 0; }

    pub fn seek(self: *StringIO, position: usize) Error!void {
        if (position > self.buffer.items.len) return error.InvalidPosition;
        self.position = position;
    }

    pub fn read(self: *StringIO, count: ?usize) []const u8 {
        const amount = if (count) |n| @min(n, self.buffer.items.len -| self.position) else self.buffer.items.len -| self.position;
        const result = self.buffer.items[self.position .. self.position + amount];
        self.position += amount;
        return result;
    }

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
