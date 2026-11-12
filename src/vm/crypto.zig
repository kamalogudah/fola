//! Cryptographic primitives behind `Fola::Crypto` and `Random::Secure`, also
//! exported from the package root as `fola.crypto`. The interpreter glue
//! (argument handling, Strings, errors) lives in `eval.zig`.
const std = @import("std");

/// SHA-256 digests (`Fola::Crypto::SHA256`).
pub const SHA256 = Digest(std.crypto.hash.sha2.Sha256);
/// SHA-512 digests (`Fola::Crypto::SHA512`).
pub const SHA512 = Digest(std.crypto.hash.sha2.Sha512);

fn Digest(comptime Hash: type) type {
    return struct {
        /// The digest size in bytes (32 for SHA-256, 64 for SHA-512).
        pub const digest_length = Hash.digest_length;
        /// The raw digest of `message` (`.digest`).
        pub fn digest(message: []const u8) [Hash.digest_length]u8 {
            var out: [Hash.digest_length]u8 = undefined;
            Hash.hash(message, &out, .{});
            return out;
        }
        /// The digest of `message` as lowercase hex (`.hexdigest`).
        pub fn hexdigest(message: []const u8) [Hash.digest_length * 2]u8 {
            return std.fmt.bytesToHex(digest(message), .lower);
        }
    };
}

/// HMAC message authentication (`Fola::Crypto::HMAC`).
pub const HMAC = struct {
    /// HMAC-SHA-256 of `message` under `key`.
    pub fn sha256(key: []const u8, message: []const u8) [32]u8 {
        var out: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&out, message, key);
        return out;
    }
    /// HMAC-SHA-512 of `message` under `key`.
    pub fn sha512(key: []const u8, message: []const u8) [64]u8 {
        var out: [64]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha512.create(&out, message, key);
        return out;
    }
};

/// Constant-time equality for inputs of equal length: no early exit on the
/// first mismatched byte. Inputs of different lengths are unequal at once,
/// which reveals only that their lengths differ (see `secureCompare` to hide
/// even that).
pub fn timingSafeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var difference: u8 = 0;
    for (a, b) |left, right| difference |= left ^ right;
    return difference == 0;
}

/// Compare two secrets (tokens, MACs) without leaking where they differ or
/// how long the expected one is: both are hashed to fixed-length SHA-256
/// digests, which are compared in constant time.
pub fn secureCompare(a: []const u8, b: []const u8) bool {
    const left = SHA256.digest(a);
    const right = SHA256.digest(b);
    const same_digest = std.crypto.timing_safe.eql([32]u8, left, right);
    // Non-short-circuiting, so the result costs the same either way.
    return same_digest and (a.len == b.len);
}

/// Namespace mirroring Fola's `Random`.
pub const Random = struct {
    /// The operating system's cryptographic RNG (`Random::Secure`).
    pub const Secure = struct {
        /// The RNG failed (no entropy source available).
        pub const Error = std.Io.RandomSecureError;

        /// Fill bytes from the operating system's cryptographic RNG.
        pub fn bytes(io: std.Io, out: []u8) Error!void {
            try io.randomSecure(out);
        }
        /// A uniform random 64-bit integer.
        pub fn integer(io: std.Io) Error!u64 {
            var bytes_out: [8]u8 = undefined;
            try bytes(io, &bytes_out);
            return std.mem.readInt(u64, &bytes_out, .little);
        }
        /// A uniform integer in `[0, limit)`, with no modulo bias: draws
        /// below `2^64 mod limit` are rejected and redrawn.
        pub fn uintLessThan(io: std.Io, limit: u64) Error!u64 {
            std.debug.assert(limit > 0);
            const threshold = (0 -% limit) % limit;
            while (true) {
                const x = try integer(io);
                if (x >= threshold) return x % limit;
            }
        }
        /// A uniform Float in `[0, 1)` from 53 random bits.
        pub fn float(io: std.Io) Error!f64 {
            const bits = (try integer(io)) >> 11;
            return @as(f64, @floatFromInt(bits)) / @as(f64, 1 << 53);
        }
    };
};

/// Argon2id password hashing (`Fola::Crypto::Password`) with PHC-format
/// encoded hashes.
pub const Password = struct {
    /// Argon2 cost parameters (memory, passes, lanes).
    pub const Params = std.crypto.pwhash.argon2.Params;
    const argon2 = std.crypto.pwhash.argon2;

    /// OWASP's recommended Argon2id cost: 19 MiB, 2 passes, 1 lane.
    pub const default_params = Params.owasp_2id;
    /// Room for any PHC string `create` writes.
    pub const max_encoded_len = 128;

    /// Argon2's working memory is released as soon as a hash is done, so it
    /// comes from the page allocator rather than the caller's (often an
    /// arena that would hold on to it).
    const scratch = std.heap.page_allocator;

    /// Derive a raw password hash using Argon2id. Callers must generate and
    /// store a fresh random salt (at least 8 bytes) with the resulting hash.
    pub fn hash(allocator: std.mem.Allocator, password: []const u8, salt: []const u8, out: []u8, params: Params, io: std.Io) !void {
        try argon2.kdf(allocator, out, password, salt, params, .argon2id, io);
    }

    /// Hash `password` with Argon2id and a fresh random 32-byte salt, as a
    /// self-describing PHC string (`$argon2id$v=19$m=…,t=…,p=…$salt$hash`)
    /// written into `buf`.
    pub fn create(password: []const u8, params: Params, buf: []u8, io: std.Io) std.crypto.pwhash.Error![]const u8 {
        return argon2.strHash(password, .{ .allocator = scratch, .params = params, .mode = .argon2id }, buf, io);
    }

    /// Whether `password` matches `encoded`, a PHC string from `create`.
    /// The cost parameters come from `encoded` itself. A malformed string
    /// is an error rather than a mismatch.
    pub fn verify(encoded: []const u8, password: []const u8, io: std.Io) std.crypto.pwhash.Error!bool {
        argon2.strVerify(encoded, password, .{ .allocator = scratch }, io) catch |err| switch (err) {
            error.PasswordVerificationFailed => return false,
            else => return err,
        };
        return true;
    }
};

test "SHA-256 and SHA-512 digest vectors" {
    const actual = SHA256.hexdigest("hello");
    try std.testing.expectEqualStrings("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", &actual);
    const empty = SHA256.hexdigest("");
    try std.testing.expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", &empty);
    const sha512 = std.fmt.bytesToHex(SHA512.digest("abc"), .lower);
    try std.testing.expectEqualStrings("ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f", &sha512);
}

test "HMAC and constant-time comparison" {
    const actual = HMAC.sha256("key", "The quick brown fox jumps over the lazy dog");
    const hex = std.fmt.bytesToHex(actual, .lower);
    try std.testing.expectEqualStrings("f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8", &hex);
    const hex512 = std.fmt.bytesToHex(HMAC.sha512("key", "The quick brown fox jumps over the lazy dog"), .lower);
    try std.testing.expectEqualStrings("b42af09057bac1e2d41708e48a902e09b5ff7f12ab428a4fe86653c73dd248fb82f948a549f7b791a5b41915ee4d1ec3935357e4e2317250d0372afa2ebeeb3a", &hex512);
    try std.testing.expect(timingSafeEql("same", "same"));
    try std.testing.expect(!timingSafeEql("same", "sand"));
    try std.testing.expect(!timingSafeEql("same", "samey"));
    try std.testing.expect(secureCompare("token", "token"));
    try std.testing.expect(!secureCompare("token", "tokem"));
    try std.testing.expect(!secureCompare("token", "token!"));
    try std.testing.expect(secureCompare("", ""));
}

test "secure random draws stay in range" {
    const io = std.testing.io;
    var buf: [32]u8 = @splat(0);
    try Random.Secure.bytes(io, &buf);
    try std.testing.expect(std.mem.indexOfNone(u8, &buf, &.{0}) != null);
    for (0..200) |_| {
        try std.testing.expect(try Random.Secure.uintLessThan(io, 6) < 6);
        const f = try Random.Secure.float(io);
        try std.testing.expect(f >= 0 and f < 1);
    }
    try std.testing.expectEqual(@as(u64, 0), try Random.Secure.uintLessThan(io, 1));
}

test "Argon2id password create and verify" {
    const io = std.testing.io;
    // Low cost to keep the test quick; production uses `default_params`.
    const params: Password.Params = .{ .t = 1, .m = 64, .p = 1 };
    var buf: [Password.max_encoded_len]u8 = undefined;
    const encoded = try Password.create("hunter2", params, &buf, io);
    try std.testing.expect(std.mem.startsWith(u8, encoded, "$argon2id$v=19$m=64,t=1,p=1$"));
    try std.testing.expect(try Password.verify(encoded, "hunter2", io));
    try std.testing.expect(!try Password.verify(encoded, "hunter3", io));
    var other_buf: [Password.max_encoded_len]u8 = undefined;
    const other = try Password.create("hunter2", params, &other_buf, io);
    try std.testing.expect(!std.mem.eql(u8, encoded, other)); // fresh salt each time
    try std.testing.expectError(error.InvalidEncoding, Password.verify("not a hash", "hunter2", io));
}
