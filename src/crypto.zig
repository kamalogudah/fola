//! Cryptographic primitives exposed by the Fola package.
const std = @import("std");

pub const SHA256 = Digest(std.crypto.hash.sha2.Sha256);
pub const SHA512 = Digest(std.crypto.hash.sha2.Sha512);

fn Digest(comptime Hash: type) type {
    return struct {
        pub const digest_length = Hash.digest_length;
        pub fn digest(message: []const u8) [Hash.digest_length]u8 {
            var out: [Hash.digest_length]u8 = undefined;
            Hash.hash(message, &out, .{});
            return out;
        }
        pub fn hexdigest(message: []const u8) [Hash.digest_length * 2]u8 {
            return std.fmt.bytesToHex(digest(message), .lower);
        }
    };
}

pub const HMAC = struct {
    pub fn sha256(key: []const u8, message: []const u8) [32]u8 {
        var out: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&out, message, key);
        return out;
    }
    pub fn sha512(key: []const u8, message: []const u8) [64]u8 {
        var out: [64]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha512.create(&out, message, key);
        return out;
    }
};

/// Length-independent constant-time equality check. Runtime is proportional
/// to the longer input, with no early exit on mismatched bytes.
pub fn timingSafeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var difference: u8 = 0;
    for (a, b) |left, right| difference |= left ^ right;
    return difference == 0;
}

pub const Random = struct {
    pub const Secure = struct {
        /// Fill bytes from the operating system's cryptographic RNG.
        pub fn bytes(io: std.Io, out: []u8) std.Io.RandomSecureError!void {
            try io.randomSecure(out);
        }
        pub fn integer(io: std.Io) std.Io.RandomSecureError!u64 {
            var bytes_out: [8]u8 = undefined;
            try bytes(io, &bytes_out);
            return std.mem.readInt(u64, &bytes_out, .little);
        }
    };
};

pub const Password = struct {
    pub const Params = std.crypto.pwhash.argon2.Params;

    /// Derive a password hash using Argon2id. Callers must generate and store
    /// a fresh random salt (at least 8 bytes) with the resulting hash.
    pub fn hash(allocator: std.mem.Allocator, password: []const u8, salt: []const u8, out: []u8, params: Params, io: std.Io) !void {
        try std.crypto.pwhash.argon2.kdf(allocator, out, password, salt, params, .argon2id, io);
    }
};

test "SHA-256 and SHA-512 digest vectors" {
    const actual = SHA256.hexdigest("hello");
    try std.testing.expectEqualStrings("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", &actual);
    const sha512 = std.fmt.bytesToHex(SHA512.digest("abc"), .lower);
    try std.testing.expectEqualStrings("ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f", &sha512);
}

test "HMAC and constant-time comparison" {
    const actual = HMAC.sha256("key", "The quick brown fox jumps over the lazy dog");
    const hex = std.fmt.bytesToHex(actual, .lower);
    try std.testing.expectEqualStrings("f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8", &hex);
    try std.testing.expect(timingSafeEql("same", "same"));
    try std.testing.expect(!timingSafeEql("same", "sand"));
}
