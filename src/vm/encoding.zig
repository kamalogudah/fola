//! Minimal Encoding implementation: the runtime's native encoding is UTF-8.

const std = @import("std");

pub const Encoding = struct {
    name: []const u8 = "UTF-8",

    pub fn utf8() Encoding { return .{}; }
    pub fn isUtf8(self: Encoding) bool { return std.ascii.eqlIgnoreCase(self.name, "UTF-8") or std.ascii.eqlIgnoreCase(self.name, "UTF8"); }
    pub fn valid(self: Encoding, bytes: []const u8) bool { return self.isUtf8() and std.unicode.utf8ValidateSlice(bytes); }
    pub fn toString(self: Encoding) []const u8 { return self.name; }
};

pub const UTF8 = Encoding{};

test "UTF-8 encoding validates Unicode and rejects invalid bytes" {
    try std.testing.expect(UTF8.valid("hello, π"));
    try std.testing.expect(!UTF8.valid(&.{ 0xff }));
    try std.testing.expectEqualStrings("UTF-8", UTF8.toString());
}
