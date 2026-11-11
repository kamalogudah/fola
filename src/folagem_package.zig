//! Folagem package format v1 shared by the client and the registry server:
//! manifest validation, bundle paths, content checksums, and publisher signatures.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;
const constraints = @import("folagem_version.zig");

/// Maximum manifest size, in bytes.
pub const max_spec_bytes = 1024 * 1024;
/// Maximum JSON request or response size exchanged with a registry, in bytes.
pub const max_bundle_bytes = 16 * 1024 * 1024;

pub const Dependency = struct {
    name: []const u8,
    version: []const u8,
    path: ?[]const u8 = null,
};

pub const Spec = struct {
    format_version: u32,
    name: []const u8,
    version: []const u8,
    summary: []const u8,
    tags: []const []const u8 = &.{},
    authors: []const []const u8 = &.{},
    license: ?[]const u8 = null,
    dependencies: []const Dependency = &.{},
};

/// A library file inside a bundle. Content is standard base64.
pub const File = struct { path: []const u8, content_base64: []const u8 };

/// A bundle as sent to `POST /api/v1/packages` and returned by
/// `GET /api/v1/packages/<name>/<version>`.
pub const Bundle = struct {
    gemspec: []const u8,
    files: []const File,
    /// Lowercase hex SHA-256 of `checksum(gemspec, files)`.
    sha256: ?[]const u8 = null,
    /// Lowercase hex Ed25519 signature over `signatureMessage(sha256)`.
    signature: ?[]const u8 = null,
    /// Lowercase hex Ed25519 public key registered for the publisher.
    public_key: ?[]const u8 = null,
};

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or !std.ascii.isLower(name[0])) return false;
    for (name) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_' and c != '-') return false;
    return true;
}

pub fn validVersion(version: []const u8) bool {
    var parts = std.mem.splitScalar(u8, version, '.');
    var count: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0 or (part.len > 1 and part[0] == '0')) return false;
        for (part) |c| if (!std.ascii.isDigit(c)) return false;
        _ = std.fmt.parseInt(u32, part, 10) catch return false;
        count += 1;
    }
    return count == 3;
}

pub fn parseSpec(a: Allocator, bytes: []const u8) !std.json.Parsed(Spec) {
    if (bytes.len > max_spec_bytes) return error.ManifestTooLarge;
    const parsed = try std.json.parseFromSlice(Spec, a, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    const spec = parsed.value;
    if (spec.format_version != 1) return error.UnsupportedFormatVersion;
    if (!validName(spec.name)) return error.InvalidPackageName;
    if (!validVersion(spec.version)) return error.InvalidVersion;
    if (std.mem.trim(u8, spec.summary, " \t\r\n").len == 0) return error.EmptySummary;
    for (spec.dependencies, 0..) |dep, i| {
        if (!validName(dep.name)) return error.InvalidPackageName;
        _ = try constraints.matches(dep.version, "0.0.0");
        if (dep.path) |path| {
            if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidDependencyPath;
        }
        for (spec.dependencies[0..i]) |prior| {
            if (std.mem.eql(u8, prior.name, dep.name)) return error.DuplicateDependency;
        }
    }
    return parsed;
}

/// Bundle file paths are relative paths below `lib/` without empty, `.`, or
/// `..` components, NULs, or backslashes.
pub fn safePath(path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, "lib/") or std.mem.indexOfScalar(u8, path, '\\') != null or std.mem.indexOfScalar(u8, path, 0) != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    var depth: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        depth += 1;
    }
    return depth <= 66;
}

pub fn pathLess(_: void, lhs: File, rhs: File) bool {
    return std.mem.lessThan(u8, lhs.path, rhs.path);
}

/// Incremental bundle checksum. Feed the manifest once, then every file in
/// strictly ascending byte order of path. Each field is length-prefixed so
/// the digest is independent of JSON or base64 encoding.
pub const Checksum = struct {
    hash: Sha256 = .init(.{}),

    pub fn init(gemspec: []const u8) Checksum {
        var self: Checksum = .{};
        self.hash.update("folagem-bundle-v1\n");
        self.field(gemspec);
        return self;
    }

    pub fn file(self: *Checksum, path: []const u8, data: []const u8) void {
        self.field(path);
        self.field(data);
    }

    pub fn finalHex(self: *Checksum) [64]u8 {
        return std.fmt.bytesToHex(self.hash.finalResult(), .lower);
    }

    fn field(self: *Checksum, bytes: []const u8) void {
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, bytes.len, .little);
        self.hash.update(&len);
        self.hash.update(bytes);
    }
};

/// Decodes and checksums `files`, which must be sorted and unique. Returns
/// error.InvalidPackagePath, error.UnsortedPackageFiles, or a base64 error for
/// malformed bundles.
pub fn bundleChecksum(a: Allocator, gemspec: []const u8, files: []const File) ![64]u8 {
    var sum = Checksum.init(gemspec);
    for (files, 0..) |entry, i| {
        if (!safePath(entry.path)) return error.InvalidPackagePath;
        if (i > 0 and !std.mem.lessThan(u8, files[i - 1].path, entry.path)) return error.UnsortedPackageFiles;
        const data = try decodeBase64(a, entry.content_base64);
        defer a.free(data);
        sum.file(entry.path, data);
    }
    return sum.finalHex();
}

pub fn decodeBase64(a: Allocator, text: []const u8) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const data = try a.alloc(u8, try decoder.calcSizeForSlice(text));
    errdefer a.free(data);
    try decoder.decode(data, text);
    return data;
}

const signature_prefix = "folagem-signature-v1\n";

/// The exact bytes a publisher signs: a domain-separation prefix plus the hex checksum.
pub fn signatureMessage(sha256_hex: []const u8) [signature_prefix.len + 64]u8 {
    var out: [signature_prefix.len + 64]u8 = undefined;
    @memcpy(out[0..signature_prefix.len], signature_prefix);
    @memcpy(out[signature_prefix.len..], sha256_hex[0..64]);
    return out;
}

/// Parses a 64-character hex secret seed (as printed by `folagem keygen`).
pub fn keyPairFromSeedHex(seed_hex: []const u8) !Ed25519.KeyPair {
    const trimmed = std.mem.trim(u8, seed_hex, " \t\r\n");
    var seed: [Ed25519.KeyPair.seed_length]u8 = undefined;
    if (trimmed.len != seed.len * 2) return error.InvalidSigningKey;
    _ = std.fmt.hexToBytes(&seed, trimmed) catch return error.InvalidSigningKey;
    return Ed25519.KeyPair.generateDeterministic(seed) catch error.InvalidSigningKey;
}

pub fn sign(key_pair: Ed25519.KeyPair, sha256_hex: []const u8) ![128]u8 {
    const message = signatureMessage(sha256_hex);
    const signature = try key_pair.sign(&message, null);
    return std.fmt.bytesToHex(signature.toBytes(), .lower);
}

pub fn parsePublicKey(hex: []const u8) !Ed25519.PublicKey {
    var bytes: [Ed25519.PublicKey.encoded_length]u8 = undefined;
    if (hex.len != bytes.len * 2) return error.InvalidPublicKey;
    _ = std.fmt.hexToBytes(&bytes, hex) catch return error.InvalidPublicKey;
    return Ed25519.PublicKey.fromBytes(bytes) catch error.InvalidPublicKey;
}

/// Verifies a hex signature over a hex checksum using a hex public key.
pub fn verify(public_key_hex: []const u8, sha256_hex: []const u8, signature_hex: []const u8) !void {
    if (sha256_hex.len != 64) return error.InvalidChecksum;
    const key = try parsePublicKey(public_key_hex);
    var bytes: [Ed25519.Signature.encoded_length]u8 = undefined;
    if (signature_hex.len != bytes.len * 2) return error.SignatureVerificationFailed;
    _ = std.fmt.hexToBytes(&bytes, signature_hex) catch return error.SignatureVerificationFailed;
    const message = signatureMessage(sha256_hex);
    Ed25519.Signature.fromBytes(bytes).verifyStrict(&message, key) catch return error.SignatureVerificationFailed;
}

test "package format validates metadata and exact versions" {
    const a = std.testing.allocator;
    const good = try parseSpec(a, "{\"format_version\":1,\"name\":\"hello-world\",\"version\":\"1.2.3\",\"summary\":\"Hello\"}");
    defer good.deinit();
    try std.testing.expectEqualStrings("hello-world", good.value.name);
    for ([_][]const u8{ "", "../bad", "Foo", "a/b", "a\\b" }) |name| try std.testing.expect(!validName(name));
    for ([_][]const u8{ "1", "1.2", "01.2.3", "1.2.3.4", ">=1.0.0", "1.0.0-beta" }) |version| try std.testing.expect(!validVersion(version));
    try std.testing.expectError(error.UnsupportedFormatVersion, parseSpec(a, "{\"format_version\":2,\"name\":\"a\",\"version\":\"1.0.0\",\"summary\":\"A\"}"));
    try std.testing.expectError(error.DuplicateDependency, parseSpec(a, "{\"format_version\":1,\"name\":\"a\",\"version\":\"1.0.0\",\"summary\":\"A\",\"dependencies\":[{\"name\":\"b\",\"version\":\"1.0.0\"},{\"name\":\"b\",\"version\":\"2.0.0\"}]}"));
    try std.testing.expectError(error.DuplicateField, parseSpec(a, "{\"format_version\":1,\"name\":\"a\",\"name\":\"b\",\"version\":\"1.0.0\",\"summary\":\"A\"}"));
    try std.testing.expectError(error.UnknownField, parseSpec(a, "{\"format_version\":1,\"name\":\"a\",\"version\":\"1.0.0\",\"summary\":\"A\",\"install\":\"rm -rf /\"}"));
}

test "registry payload paths stay inside lib" {
    try std.testing.expect(safePath("lib/a/data.bin"));
    for ([_][]const u8{ "../x", "/lib/x", "lib/../x", "lib//x", "lib/./x", "lib/a\\b", "lib/", "fola.gemspec" }) |path| try std.testing.expect(!safePath(path));
}

test "checksums are encoding independent, ordered, and length-prefixed" {
    const a = std.testing.allocator;
    const files = [_]File{
        .{ .path = "lib/a.fola", .content_base64 = "YQ==" },
        .{ .path = "lib/b.fola", .content_base64 = "Yg==" },
    };
    const sum = try bundleChecksum(a, "{}", &files);
    var manual = Checksum.init("{}");
    manual.file("lib/a.fola", "a");
    manual.file("lib/b.fola", "b");
    try std.testing.expectEqualStrings(&manual.finalHex(), &sum);
    // Moving bytes between adjacent fields must change the digest.
    var shifted = Checksum.init("{}");
    shifted.file("lib/a.fol", "aa");
    shifted.file("lib/b.fola", "b");
    try std.testing.expect(!std.mem.eql(u8, &shifted.finalHex(), &sum));
    const reversed = [_]File{ files[1], files[0] };
    try std.testing.expectError(error.UnsortedPackageFiles, bundleChecksum(a, "{}", &reversed));
    const duplicate = [_]File{ files[0], files[0] };
    try std.testing.expectError(error.UnsortedPackageFiles, bundleChecksum(a, "{}", &duplicate));
    const escaping = [_]File{.{ .path = "lib/../x", .content_base64 = "" }};
    try std.testing.expectError(error.InvalidPackagePath, bundleChecksum(a, "{}", &escaping));
}

test "signatures bind a publisher key to a checksum" {
    const key_pair = try keyPairFromSeedHex("0101010101010101010101010101010101010101010101010101010101010101");
    const public_hex = std.fmt.bytesToHex(key_pair.public_key.toBytes(), .lower);
    const sum = [_]u8{'a'} ** 64;
    const signature = try sign(key_pair, &sum);
    try verify(&public_hex, &sum, &signature);
    const other = [_]u8{'b'} ** 64;
    try std.testing.expectError(error.SignatureVerificationFailed, verify(&public_hex, &other, &signature));
    var tampered = signature;
    tampered[0] = if (tampered[0] == '0') '1' else '0';
    try std.testing.expectError(error.SignatureVerificationFailed, verify(&public_hex, &sum, &tampered));
    try std.testing.expectError(error.InvalidSigningKey, keyPairFromSeedHex("abc"));
    try std.testing.expectError(error.InvalidPublicKey, verify("zz", &sum, &signature));
}
