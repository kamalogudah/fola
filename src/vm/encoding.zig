//! Minimal Encoding implementation: the runtime's native encoding is UTF-8.

const std = @import("std");

/// A named character encoding, the backing for Fola's `Encoding`. Only UTF-8
/// is implemented; other names can be represented but never validate.
pub const Encoding = struct {
    name: []const u8 = "UTF-8",

    /// The UTF-8 encoding.
    pub fn utf8() Encoding { return .{}; }
    /// Whether this is UTF-8 (`"UTF-8"` or `"UTF8"`, in any case).
    pub fn isUtf8(self: Encoding) bool { return std.ascii.eqlIgnoreCase(self.name, "UTF-8") or std.ascii.eqlIgnoreCase(self.name, "UTF8"); }
    /// Whether `bytes` is well-formed in this encoding (`String#valid_encoding?`).
    /// Always false for encodings other than UTF-8.
    pub fn valid(self: Encoding, bytes: []const u8) bool { return self.isUtf8() and std.unicode.utf8ValidateSlice(bytes); }
    /// The encoding's name, as `Encoding#to_s` returns it.
    pub fn toString(self: Encoding) []const u8 { return self.name; }
};

/// `Encoding::UTF_8`, the runtime's native encoding.
pub const UTF8 = Encoding{};

test "UTF-8 encoding validates Unicode and rejects invalid bytes" {
    try std.testing.expect(UTF8.valid("hello, π"));
    try std.testing.expect(!UTF8.valid(&.{ 0xff }));
    try std.testing.expectEqualStrings("UTF-8", UTF8.toString());
}
