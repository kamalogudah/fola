//! folagem-registry: the reference Folagem registry server (API v1).
//!
//! Storage is a plain directory, so it can be backed up with ordinary tools:
//!
//!   <root>/users.json                       publishers: token SHA-256 + optional Ed25519 key
//!   <root>/packages/<name>/owner.json       first publisher of a name owns it
//!   <root>/packages/<name>/<version>.json   immutable record: bundle + checksum + signature
//!   <root>/tmp/                             staging for atomic renames
//!
//! Every publish is validated (manifest, paths, checksum, signature, ownership,
//! semantic versioning, dependency resolvability) before an atomic, no-replace
//! rename makes it visible. Published versions are never modified.
const std = @import("std");
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const Status = std.http.Status;
const package = @import("folagem_package.zig");
const constraints = @import("folagem_version.zig");

const max_body = package.max_bundle_bytes;
const max_files = 10_000;
const max_search_results = 100;

pub const User = struct { name: []const u8, token_sha256: []const u8, public_key: ?[]const u8 = null };
const Users = struct { users: []const User = &.{} };
const Owner = struct { owner: []const u8 };

/// A stored version. Its fields are a superset of `package.Bundle`, so the
/// file is served verbatim from `GET /api/v1/packages/<name>/<version>`.
pub const Record = struct {
    gemspec: []const u8,
    files: []const package.File,
    sha256: []const u8,
    signature: ?[]const u8 = null,
    public_key: ?[]const u8 = null,
    publisher: []const u8,
    published_at: i64,
};

pub const Request = struct {
    method: std.http.Method,
    target: []const u8,
    authorization: ?[]const u8 = null,
    body: []const u8 = "",
};

pub const Response = struct {
    status: Status,
    body: []const u8,
    content_type: []const u8 = "application/json",
};

pub const Registry = struct {
    io: std.Io,
    root: Dir,
    /// Serializes publishes so ownership, version, and semver checks cannot race.
    publish_lock: std.Io.Mutex = .init,

    /// Routes one request. All allocations come from `a`, typically a per-request arena.
    pub fn handle(self: *Registry, a: Allocator, req: Request) Response {
        return self.route(a, req) catch |err| failure(a, err);
    }

    fn route(self: *Registry, a: Allocator, req: Request) !Response {
        const query_start = std.mem.indexOfScalar(u8, req.target, '?');
        const path = req.target[0 .. query_start orelse req.target.len];
        const query = if (query_start) |i| req.target[i + 1 ..] else "";
        const read = req.method == .GET or req.method == .HEAD;
        if (std.mem.eql(u8, path, "/health")) {
            if (!read) return error.MethodNotAllowed;
            return .{ .status = .ok, .body = "{\"status\":\"ok\"}" };
        }
        if (std.mem.eql(u8, path, "/api/v1/search")) {
            if (!read) return error.MethodNotAllowed;
            return self.search(a, query);
        }
        if (std.mem.eql(u8, path, "/")) {
            if (!read) return error.MethodNotAllowed;
            return .{ .status = .ok, .body = discovery_page, .content_type = "text/html; charset=utf-8" };
        }
        if (std.mem.eql(u8, path, "/api/v1/packages")) {
            if (req.method != .POST) return error.MethodNotAllowed;
            return self.publish(a, req);
        }
        const prefix = "/api/v1/packages/";
        if (!std.mem.startsWith(u8, path, prefix)) return error.NotFound;
        var parts = std.mem.splitScalar(u8, path[prefix.len..], '/');
        const name = parts.next().?;
        const version = parts.next();
        const suffix = parts.next();
        if (!package.validName(name)) return error.NotFound;
        if (!read) return error.MethodNotAllowed;
        if (version != null and std.mem.eql(u8, version.?, "stats") and suffix == null) return self.stats(a, name);
        if (suffix != null) return error.NotFound;
        if (version) |v| {
            if (!package.validVersion(v)) return error.NotFound;
            const record_path = try std.fmt.allocPrint(a, "packages/{s}/{s}.json", .{ name, v });
            const bytes = self.root.readFileAlloc(self.io, record_path, a, .limited(max_body * 2)) catch |err| switch (err) {
                error.FileNotFound => return error.PackageNotFound,
                else => return err,
            };
            if (req.method == .GET) try self.recordDownload(a, name, v);
            return .{ .status = .ok, .body = bytes };
        }
        const versions = try self.versionsOf(a, name);
        if (versions.len == 0) return error.PackageNotFound;
        return .{ .status = .ok, .body = try std.json.Stringify.valueAlloc(a, .{ .versions = versions }, .{}) };
    }

    /// Published versions of `name`, ascending by semantic version.
    pub fn versionsOf(self: *Registry, a: Allocator, name: []const u8) ![]const []const u8 {
        const sub = try std.fmt.allocPrint(a, "packages/{s}", .{name});
        var dir = self.root.openDir(self.io, sub, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        defer dir.close(self.io);
        var list: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            const stem = entry.name[0 .. entry.name.len - ".json".len];
            if (package.validVersion(stem)) try list.append(a, try a.dupe(u8, stem));
        }
        std.mem.sort([]const u8, list.items, {}, struct {
            fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
                return (constraints.parse(lhs) catch unreachable).order(constraints.parse(rhs) catch unreachable) == .lt;
            }
        }.less);
        return list.items;
    }

    fn search(self: *Registry, a: Allocator, raw_query: []const u8) !Response {
        var needle: []const u8 = "";
        var params = std.mem.splitScalar(u8, raw_query, '&');
        while (params.next()) |param| {
            if (!std.mem.startsWith(u8, param, "q=")) continue;
            const value = try a.dupe(u8, param[2..]);
            std.mem.replaceScalar(u8, value, '+', ' ');
            needle = std.mem.trim(u8, std.Uri.percentDecodeInPlace(value), " ");
        }
        const Hit = struct { name: []const u8, version: []const u8, summary: []const u8, downloads: u64 };
        var hits: std.ArrayList(Hit) = .empty;
        var dir = self.root.openDir(self.io, "packages", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return .{ .status = .ok, .body = "{\"packages\":[]}" },
            else => return err,
        };
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory or !package.validName(entry.name)) continue;
            const name = try a.dupe(u8, entry.name);
            const versions = try self.versionsOf(a, name);
            if (versions.len == 0) continue;
            const latest = versions[versions.len - 1];
            const record = try self.readRecord(a, name, latest);
            const spec = try std.json.parseFromSliceLeaky(package.Spec, a, record.gemspec, .{});
            if (needle.len != 0 and std.ascii.indexOfIgnoreCase(name, needle) == null and
                std.ascii.indexOfIgnoreCase(spec.summary, needle) == null and !tagMatches(spec.tags, needle)) continue;
            var downloads: u64 = 0;
            for (versions) |version| downloads +|= try self.downloadCount(a, name, version);
            try hits.append(a, .{ .name = name, .version = latest, .summary = spec.summary, .downloads = downloads });
        }
        std.mem.sort(Hit, hits.items, {}, struct {
            fn less(_: void, lhs: Hit, rhs: Hit) bool {
                if (lhs.downloads != rhs.downloads) return lhs.downloads > rhs.downloads;
                return std.mem.lessThan(u8, lhs.name, rhs.name);
            }
        }.less);
        const shown = hits.items[0..@min(hits.items.len, max_search_results)];
        return .{ .status = .ok, .body = try std.json.Stringify.valueAlloc(a, .{ .packages = shown }, .{}) };
    }

    fn downloadPath(a: Allocator, name: []const u8, version: []const u8) ![]const u8 {
        return std.fmt.allocPrint(a, "downloads/{s}/{s}.txt", .{ name, version });
    }

    fn downloadCount(self: *Registry, a: Allocator, name: []const u8, version: []const u8) !u64 {
        const path = try downloadPath(a, name, version);
        const bytes = self.root.readFileAlloc(self.io, path, a, .limited(32)) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        return std.fmt.parseInt(u64, bytes, 10) catch 0;
    }

    fn recordDownload(self: *Registry, a: Allocator, name: []const u8, version: []const u8) !void {
        try self.publish_lock.lock(self.io);
        defer self.publish_lock.unlock(self.io);
        const count = (try self.downloadCount(a, name, version)) +| 1;
        const path = try downloadPath(a, name, version);
        const data = try std.fmt.allocPrint(a, "{d}", .{count});
        try self.root.createDirPath(self.io, try std.fmt.allocPrint(a, "downloads/{s}", .{name}));
        try self.root.writeFile(self.io, .{ .sub_path = path, .data = data });
    }

    fn stats(self: *Registry, a: Allocator, name: []const u8) !Response {
        const versions = try self.versionsOf(a, name);
        if (versions.len == 0) return error.PackageNotFound;
        var total: u64 = 0;
        var entries: std.ArrayList(struct { version: []const u8, downloads: u64 }) = .empty;
        for (versions) |v| {
            const count = try self.downloadCount(a, name, v);
            total +|= count;
            try entries.append(a, .{ .version = v, .downloads = count });
        }
        return .{ .status = .ok, .body = try std.json.Stringify.valueAlloc(a, .{ .name = name, .total_downloads = total, .versions = entries.items }, .{}) };
    }

    fn readRecord(self: *Registry, a: Allocator, name: []const u8, version: []const u8) !Record {
        const path = try std.fmt.allocPrint(a, "packages/{s}/{s}.json", .{ name, version });
        const bytes = try self.root.readFileAlloc(self.io, path, a, .limited(max_body * 2));
        return std.json.parseFromSliceLeaky(Record, a, bytes, .{});
    }

    fn authenticate(self: *Registry, a: Allocator, authorization: ?[]const u8) !User {
        const header = authorization orelse return error.Unauthorized;
        if (!std.mem.startsWith(u8, header, "Bearer ")) return error.Unauthorized;
        const token = std.mem.trim(u8, header["Bearer ".len..], " ");
        if (token.len == 0) return error.Unauthorized;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(token, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        const users = try loadUsers(a, self.io, self.root);
        for (users.users) |user| {
            if (user.token_sha256.len == hex.len and std.crypto.timing_safe.eql([64]u8, user.token_sha256[0..64].*, hex)) return user;
        }
        return error.Unauthorized;
    }

    fn publish(self: *Registry, a: Allocator, req: Request) !Response {
        const user = try self.authenticate(a, req.authorization);
        if (req.body.len > max_body) return error.PayloadTooLarge;
        const bundle = try std.json.parseFromSliceLeaky(package.Bundle, a, req.body, .{});
        if (bundle.public_key != null) return error.UnexpectedPublicKey;

        // Manifest validation.
        const spec = (try package.parseSpec(a, bundle.gemspec)).value;
        for (spec.dependencies) |dep| {
            if (dep.path != null) return error.RegistryPathDependency;
            if (std.mem.eql(u8, dep.name, spec.name)) return error.SelfDependency;
        }

        // Payload validation and checksum (also enforces safe, sorted, unique paths).
        if (bundle.files.len > max_files) return error.TooManyFiles;
        for (bundle.files) |file| {
            const content = try package.decodeBase64(a, file.content_base64);
            if (hasSuspiciousCode(content)) return error.SuspiciousCode;
        }
        const sum = try package.bundleChecksum(a, bundle.gemspec, bundle.files);
        const entry_point = try std.fmt.allocPrint(a, "lib/{s}.fola", .{spec.name});
        for (bundle.files) |file| {
            if (std.mem.eql(u8, file.path, entry_point)) break;
        } else return error.MissingEntryPoint;
        const claimed = bundle.sha256 orelse return error.MissingPackageChecksum;
        if (!std.mem.eql(u8, claimed, &sum)) return error.PackageChecksumMismatch;

        // Publisher signature: required exactly when the account has a key.
        if (user.public_key) |key| {
            try package.verify(key, &sum, bundle.signature orelse return error.SignatureRequired);
        } else if (bundle.signature != null) return error.UnknownSigningKey;

        try self.publish_lock.lock(self.io);
        defer self.publish_lock.unlock(self.io);

        const package_dir = try std.fmt.allocPrint(a, "packages/{s}", .{spec.name});
        const owner_path = try std.fmt.allocPrint(a, "{s}/owner.json", .{package_dir});
        const owner = self.root.readFileAlloc(self.io, owner_path, a, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (owner) |bytes| {
            const parsed = try std.json.parseFromSliceLeaky(Owner, a, bytes, .{});
            if (!std.mem.eql(u8, parsed.owner, user.name)) return error.NotPackageOwner;
        }

        const existing = try self.versionsOf(a, spec.name);
        for (existing) |v| if (std.mem.eql(u8, v, spec.version)) return error.PackageAlreadyPublished;
        try checkSemver(existing, spec.version);
        for (spec.dependencies) |dep| {
            for (try self.versionsOf(a, dep.name)) |candidate| {
                if (try constraints.matches(dep.version, candidate)) break;
            } else return error.UnresolvableDependency;
        }

        const record: Record = .{
            .gemspec = bundle.gemspec,
            .files = bundle.files,
            .sha256 = &sum,
            .signature = bundle.signature,
            .public_key = if (bundle.signature != null) user.public_key else null,
            .publisher = user.name,
            .published_at = std.Io.Clock.real.now(self.io).toSeconds(),
        };
        try self.root.createDirPath(self.io, package_dir);
        if (owner == null) {
            const data = try std.json.Stringify.valueAlloc(a, Owner{ .owner = user.name }, .{});
            try self.commit(a, data, owner_path);
        }
        const record_path = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ package_dir, spec.version });
        try self.commit(a, try std.json.Stringify.valueAlloc(a, record, .{ .emit_null_optional_fields = false }), record_path);
        return .{
            .status = .created,
            .body = try std.json.Stringify.valueAlloc(a, .{ .name = spec.name, .version = spec.version, .sha256 = &sum }, .{}),
        };
    }

    /// Writes `data` to a staging file and renames it into place without
    /// replacing an existing file.
    fn commit(self: *Registry, a: Allocator, data: []const u8, path: []const u8) !void {
        const stage = try stagingPath(a, self.io);
        try self.root.createDirPath(self.io, "tmp");
        try self.root.writeFile(self.io, .{ .sub_path = stage, .data = data });
        errdefer self.root.deleteFile(self.io, stage) catch {};
        self.root.renamePreserve(stage, self.root, path, self.io) catch |err| switch (err) {
            error.PathAlreadyExists => return error.PackageAlreadyPublished,
            else => return err,
        };
    }
};

fn stagingPath(a: Allocator, io: std.Io) ![]const u8 {
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    return std.fmt.allocPrint(a, "tmp/{s}.json", .{&std.fmt.bytesToHex(nonce, .lower)});
}

const discovery_page = "<!doctype html><meta charset=utf-8><title>Folagem packages</title>" ++
    "<h1>Folagem packages</h1><form><input id=q placeholder='Search packages'><button>Search</button></form>" ++
    "<ol id=results></ol><script>const f=document.querySelector('form'),q=document.querySelector('#q'),r=document.querySelector('#results');" ++
    "f.onsubmit=async e=>{e.preventDefault();const d=await(await fetch('/api/v1/search?q='+encodeURIComponent(q.value))).json();" ++
    "r.replaceChildren(...d.packages.map(p=>{const li=document.createElement('li'),a=document.createElement('a'),s=document.createElement('span');" ++
    "a.href='/api/v1/packages/'+encodeURIComponent(p.name);a.textContent=p.name;s.textContent=` ${p.version} — ${p.summary} (${p.downloads} downloads)`;" ++
    "li.append(a,s);return li}))}</script>";

fn tagMatches(tags: []const []const u8, needle: []const u8) bool {
    for (tags) |tag| if (std.ascii.eqlIgnoreCase(tag, needle)) return true;
    return false;
}

/// A conservative scanner for direct process execution primitives in source.
/// It is intentionally a narrow warning gate, not a substitute for review.
fn hasSuspiciousCode(source: []const u8) bool {
    const patterns = [_][]const u8{ "std.process.Child", "process.Child.init", "@system(", "@exec(" };
    for (patterns) |pattern| if (std.mem.indexOf(u8, source, pattern) != null) return true;
    return false;
}

/// A new version must be strictly greater than every published version in its
/// compatibility line: the same major version, or the same `0.minor` before 1.0.
/// Maintenance releases for older lines remain possible.
pub fn checkSemver(existing: []const []const u8, version: []const u8) !void {
    const new = try constraints.parse(version);
    for (existing) |text| {
        const old = try constraints.parse(text);
        const same_line = old.major == new.major and (new.major != 0 or old.minor == new.minor);
        if (same_line and new.order(old) != .gt) return error.VersionNotIncreasing;
    }
}

fn loadUsers(a: Allocator, io: std.Io, root: Dir) !Users {
    const bytes = root.readFileAlloc(io, "users.json", a, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    return std.json.parseFromSliceLeaky(Users, a, bytes, .{});
}

/// Creates or updates a publisher and returns a freshly issued token. Only the
/// token's SHA-256 is stored; issuing again rotates the token.
pub fn addUser(a: Allocator, io: std.Io, root: Dir, name: []const u8, public_key: ?[]const u8) ![]const u8 {
    if (!package.validName(name)) return error.InvalidUserName;
    if (public_key) |key| _ = try package.parsePublicKey(key);
    var secret: [32]u8 = undefined;
    io.random(&secret);
    const token = try std.fmt.allocPrint(a, "fgm_{s}", .{&std.fmt.bytesToHex(secret, .lower)});
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(token, &digest, .{});
    const entry: User = .{ .name = name, .token_sha256 = try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower)), .public_key = public_key };
    const current = try loadUsers(a, io, root);
    var users: std.ArrayList(User) = .empty;
    var replaced = false;
    for (current.users) |user| {
        if (std.mem.eql(u8, user.name, name)) {
            try users.append(a, .{ .name = name, .token_sha256 = entry.token_sha256, .public_key = public_key orelse user.public_key });
            replaced = true;
        } else try users.append(a, user);
    }
    if (!replaced) try users.append(a, entry);
    const data = try std.json.Stringify.valueAlloc(a, Users{ .users = users.items }, .{ .whitespace = .indent_2 });
    try root.createDirPath(io, "tmp");
    const stage = try stagingPath(a, io);
    try root.writeFile(io, .{ .sub_path = stage, .data = data });
    try root.rename(stage, root, "users.json", io);
    return token;
}

/// Re-verifies every stored version's checksum, signature, and identity.
/// Returns the number of failures and writes one line per version to `out`.
pub fn verifyStore(a: Allocator, io: std.Io, root: Dir, out: *std.Io.Writer) !usize {
    var registry: Registry = .{ .io = io, .root = root };
    var failures: usize = 0;
    var dir = root.openDir(io, "packages", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const name = try a.dupe(u8, entry.name);
        for (try registry.versionsOf(a, name)) |version| {
            if (verifyRecord(a, &registry, name, version)) {
                try out.print("ok   {s} {s}\n", .{ name, version });
            } else |err| {
                failures += 1;
                try out.print("FAIL {s} {s}: {s}\n", .{ name, version, @errorName(err) });
            }
        }
    }
    return failures;
}

fn verifyRecord(a: Allocator, registry: *Registry, name: []const u8, version: []const u8) !void {
    const record = try registry.readRecord(a, name, version);
    const spec = (try package.parseSpec(a, record.gemspec)).value;
    if (!std.mem.eql(u8, spec.name, name) or !std.mem.eql(u8, spec.version, version)) return error.PackageIdentityMismatch;
    const sum = try package.bundleChecksum(a, record.gemspec, record.files);
    if (!std.mem.eql(u8, record.sha256, &sum)) return error.PackageChecksumMismatch;
    if (record.signature) |signature| try package.verify(record.public_key orelse return error.SignatureVerificationFailed, &sum, signature);
}

fn failure(a: Allocator, err: anyerror) Response {
    const status: Status, const message: []const u8 = switch (err) {
        error.Unauthorized => .{ .unauthorized, "a valid publisher token is required" },
        error.NotPackageOwner => .{ .forbidden, "the package name belongs to another publisher" },
        error.NotFound => .{ .not_found, "no such endpoint" },
        error.PackageNotFound => .{ .not_found, "no such package or version" },
        error.MethodNotAllowed => .{ .method_not_allowed, "method not allowed for this endpoint" },
        error.PackageAlreadyPublished => .{ .conflict, "versions are immutable; publish a new version" },
        error.PayloadTooLarge, error.StreamTooLong => .{ .payload_too_large, "bundles are limited to 16 MiB" },
        error.PackageChecksumMismatch => .{ .bad_request, "sha256 does not match the uploaded content" },
        error.MissingPackageChecksum => .{ .bad_request, "bundle must include its sha256 checksum" },
        error.SignatureVerificationFailed => .{ .bad_request, "signature does not verify with the publisher's key" },
        error.SignatureRequired => .{ .bad_request, "this publisher has a signing key; uploads must be signed" },
        error.UnknownSigningKey => .{ .bad_request, "signature given but no public key is registered for this publisher" },
        error.UnexpectedPublicKey => .{ .bad_request, "public_key is assigned by the registry, not the uploader" },
        error.SyntaxError, error.UnexpectedEndOfInput, error.UnexpectedToken, error.UnknownField, error.DuplicateField, error.MissingField, error.InvalidNumber, error.Overflow, error.InvalidEnumTag, error.LengthMismatch, error.BufferUnderrun, error.ValueTooLong, error.InvalidCharacter, error.InvalidPadding, error.NoSpaceLeft => .{ .bad_request, "malformed JSON bundle or base64 content" },
        error.VersionNotIncreasing => .{ .unprocessable_entity, "version must be greater than every published version with the same major (or 0.minor) version" },
        error.UnresolvableDependency => .{ .unprocessable_entity, "a dependency has no published version satisfying its constraint" },
        error.SelfDependency => .{ .unprocessable_entity, "a package cannot depend on itself" },
        error.RegistryPathDependency => .{ .unprocessable_entity, "path dependencies cannot be published" },
        error.MissingEntryPoint => .{ .unprocessable_entity, "bundle must contain lib/<name>.fola" },
        error.SuspiciousCode => .{ .unprocessable_entity, "package contains a blocked process execution primitive" },
        error.TooManyFiles => .{ .unprocessable_entity, "bundles are limited to 10000 files" },
        error.InvalidPackagePath => .{ .unprocessable_entity, "file paths must be unique relative paths below lib/" },
        error.UnsortedPackageFiles => .{ .unprocessable_entity, "files must be sorted by path without duplicates" },
        error.ManifestTooLarge, error.UnsupportedFormatVersion, error.InvalidPackageName, error.InvalidVersion, error.EmptySummary, error.InvalidVersionConstraint, error.InvalidDependencyPath, error.DuplicateDependency => .{ .unprocessable_entity, "invalid fola.gemspec manifest" },
        else => .{ .internal_server_error, "internal registry error" },
    };
    const name = if (status == .internal_server_error) "InternalError" else @errorName(err);
    const body = std.json.Stringify.valueAlloc(a, .{ .@"error" = name, .message = message }, .{}) catch
        "{\"error\":\"InternalError\",\"message\":\"out of memory\"}";
    return .{ .status = status, .body = body };
}

// ---------------------------------------------------------------- HTTP server

fn serve(io: std.Io, registry: *Registry, address: std.Io.net.IpAddress) !void {
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var line: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &line);
    try stdout.interface.print("folagem-registry listening on http://{f}\n", .{server.socket.address});
    try stdout.interface.flush();
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    while (true) {
        const stream = server.accept(io) catch |err| switch (err) {
            error.Canceled => return,
            else => continue,
        };
        group.concurrent(io, connection, .{ registry, stream }) catch connection(registry, stream);
    }
}

fn connection(registry: *Registry, stream: std.Io.net.Stream) void {
    const io = registry.io;
    defer stream.close(io);
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in_buffer: [16 * 1024]u8 = undefined;
    var out_buffer: [16 * 1024]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    var writer = stream.writer(io, &out_buffer);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = server.receiveHead() catch return;
    var authorization: ?[]const u8 = null;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) authorization = a.dupe(u8, header.value) catch return;
    }
    const target = a.dupe(u8, request.head.target) catch return;
    const method = request.head.method;
    var body: []const u8 = "";
    var response: ?Response = null;
    if (method.requestHasBody()) {
        if (request.head.content_length orelse 0 > max_body) {
            response = failure(a, error.PayloadTooLarge);
        } else {
            var body_buffer: [4096]u8 = undefined;
            const body_reader = request.readerExpectContinue(&body_buffer) catch return;
            body = body_reader.allocRemaining(a, .limited(max_body)) catch |err| switch (err) {
                error.StreamTooLong => blk: {
                    response = failure(a, error.PayloadTooLarge);
                    break :blk "";
                },
                else => return,
            };
        }
    }
    const result = response orelse registry.handle(a, .{ .method = method, .target = target, .authorization = authorization, .body = body });
    request.respond(result.body, .{
        .status = result.status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = result.content_type },
            .{ .name = "x-content-type-options", .value = "nosniff" },
        },
    }) catch {};
}

// ------------------------------------------------------------------------ CLI

const usage =
    "Usage: folagem-registry serve --root DIR [--listen HOST:PORT]\n" ++
    "       folagem-registry add-user --root DIR NAME [--public-key HEX]\n" ++
    "       folagem-registry verify --root DIR\n\n" ++
    "serve runs the registry HTTP API (default listen address 127.0.0.1:8080).\n" ++
    "add-user creates a publisher or rotates its token, printing the new token once.\n" ++
    "verify re-checks every stored package's checksum, signature, and identity.\n";

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        var buffer: [512]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, "folagem-registry: {s}\nUse folagem-registry --help for usage.\n", .{@errorName(err)}) catch "folagem-registry: failed\n";
        std.Io.File.stderr().writeStreamingAll(init.io, message) catch {};
        std.process.exit(1);
    };
}

fn run(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len == 2 and (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "help"))) {
        return std.Io.File.stdout().writeStreamingAll(io, usage);
    }
    if (args.len < 2) return error.InvalidUsage;
    var root_path: ?[]const u8 = null;
    var listen: []const u8 = "127.0.0.1:8080";
    var public_key: ?[]const u8 = null;
    var positional: std.ArrayList([]const u8) = .empty;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const takes_value = std.mem.eql(u8, arg, "--root") or std.mem.eql(u8, arg, "--listen") or std.mem.eql(u8, arg, "--public-key");
        if (takes_value) {
            i += 1;
            if (i == args.len) return error.InvalidUsage;
            if (std.mem.eql(u8, arg, "--root")) root_path = args[i] else if (std.mem.eql(u8, arg, "--listen")) listen = args[i] else public_key = args[i];
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return error.InvalidUsage;
        } else try positional.append(a, arg);
    }
    const root_name = root_path orelse return error.InvalidUsage;
    try Dir.cwd().createDirPath(io, root_name);
    var root = try Dir.cwd().openDir(io, root_name, .{});
    defer root.close(io);
    const command = args[1];
    if (std.mem.eql(u8, command, "serve")) {
        if (positional.items.len != 0 or public_key != null) return error.InvalidUsage;
        const colon = std.mem.lastIndexOfScalar(u8, listen, ':') orelse return error.InvalidListenAddress;
        const port = std.fmt.parseInt(u16, listen[colon + 1 ..], 10) catch return error.InvalidListenAddress;
        const host = std.mem.trim(u8, listen[0..colon], "[]");
        const address = std.Io.net.IpAddress.parse(host, port) catch return error.InvalidListenAddress;
        var registry: Registry = .{ .io = io, .root = root };
        try serve(io, &registry, address);
    } else if (std.mem.eql(u8, command, "add-user")) {
        if (positional.items.len != 1) return error.InvalidUsage;
        const token = try addUser(a, io, root, positional.items[0], public_key);
        try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "{s}\n", .{token}));
    } else if (std.mem.eql(u8, command, "verify")) {
        if (positional.items.len != 0 or public_key != null) return error.InvalidUsage;
        var buffer: [4096]u8 = undefined;
        var stdout = std.Io.File.stdout().writer(io, &buffer);
        const failures = try verifyStore(a, io, root, &stdout.interface);
        try stdout.interface.flush();
        if (failures != 0) return error.VerificationFailed;
    } else return error.InvalidUsage;
}

// ---------------------------------------------------------------------- tests

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    registry: Registry,

    fn init(self: *Fixture) void {
        self.tmp = testing.tmpDir(.{});
        self.arena = .init(testing.allocator);
        self.registry = .{ .io = testing.io, .root = self.tmp.dir };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn user(self: *Fixture, name: []const u8, key: ?[]const u8) ![]const u8 {
        const token = try addUser(self.arena.allocator(), testing.io, self.tmp.dir, name, key);
        return std.fmt.allocPrint(self.arena.allocator(), "Bearer {s}", .{token});
    }

    fn get(self: *Fixture, target: []const u8) Response {
        return self.registry.handle(self.arena.allocator(), .{ .method = .GET, .target = target });
    }

    /// Builds and posts a bundle; `deps` is raw JSON for the dependencies array.
    fn publish(self: *Fixture, auth: ?[]const u8, name: []const u8, version: []const u8, deps: []const u8, options: struct {
        key: ?std.crypto.sign.Ed25519.KeyPair = null,
        tamper: bool = false,
        entry: bool = true,
        suspicious: bool = false,
        tags: []const u8 = "[]",
    }) !Response {
        const a = self.arena.allocator();
        const gemspec = try std.fmt.allocPrint(a, "{{\"format_version\":1,\"name\":\"{s}\",\"version\":\"{s}\",\"summary\":\"The {s} package\",\"tags\":{s},\"dependencies\":{s}}}", .{ name, version, name, options.tags, deps });
        const path = if (options.entry) try std.fmt.allocPrint(a, "lib/{s}.fola", .{name}) else "lib/other.fola";
        const content = if (options.suspicious) "c3RkLnByb2Nlc3MuQ2hpbGQ=" else "cHV0cyAxCg==";
        const files = try a.dupe(package.File, &.{.{ .path = path, .content_base64 = content }});
        var sum = try package.bundleChecksum(a, gemspec, files);
        const signature = if (options.key) |key| try a.dupe(u8, &try package.sign(key, &sum)) else null;
        if (options.tamper) sum[0] = if (sum[0] == 'f') '0' else 'f';
        const body = try std.json.Stringify.valueAlloc(a, package.Bundle{ .gemspec = gemspec, .files = files, .sha256 = &sum, .signature = signature }, .{ .emit_null_optional_fields = false });
        return self.registry.handle(a, .{ .method = .POST, .target = "/api/v1/packages", .authorization = auth, .body = body });
    }
};

fn expectError(response: Response, status: Status, name: []const u8) !void {
    try testing.expectEqual(status, response.status);
    const needle = try std.fmt.allocPrint(testing.allocator, "\"error\":\"{s}\"", .{name});
    defer testing.allocator.free(needle);
    if (std.mem.indexOf(u8, response.body, needle) == null) {
        std.debug.print("unexpected body: {s}\n", .{response.body});
        return error.TestUnexpectedResult;
    }
}

test "publish stores verified bundles that clients can list, search, and download" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const alice = try f.user("alice", null);
    try testing.expectEqual(Status.created, (try f.publish(alice, "strings", "1.0.0", "[]", .{})).status);
    try testing.expectEqual(Status.created, (try f.publish(alice, "strings", "1.2.0", "[]", .{})).status);
    try testing.expectEqualStrings("{\"versions\":[\"1.0.0\",\"1.2.0\"]}", f.get("/api/v1/packages/strings").body);
    const download = f.get("/api/v1/packages/strings/1.2.0");
    try testing.expectEqual(Status.ok, download.status);
    const bundle = try std.json.parseFromSliceLeaky(package.Bundle, f.arena.allocator(), download.body, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings(&try package.bundleChecksum(f.arena.allocator(), bundle.gemspec, bundle.files), bundle.sha256.?);
    const hits = f.get("/api/v1/search?q=STRINGS%20pack");
    try testing.expect(std.mem.indexOf(u8, hits.body, "\"name\":\"strings\",\"version\":\"1.2.0\"") != null);
    try testing.expectEqualStrings("{\"packages\":[]}", f.get("/api/v1/search?q=nothing").body);
    try expectError(f.get("/api/v1/packages/missing"), .not_found, "PackageNotFound");
    try expectError(f.get("/api/v1/packages/strings/9.9.9"), .not_found, "PackageNotFound");
    try expectError(f.get("/api/v1/packages/../users.json"), .not_found, "NotFound");
    try expectError(f.get("/api/v1/packages/strings/..%2f..%2fusers"), .not_found, "NotFound");
    try testing.expectEqual(Status.ok, f.get("/health").status);
    try testing.expectEqual(Status.ok, f.get("/").status);
}

test "download counts persist and stats endpoint reports package popularity" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const alice = try f.user("alice", null);
    try testing.expectEqual(Status.created, (try f.publish(alice, "popular", "1.0.0", "[]", .{})).status);
    _ = f.get("/api/v1/packages/popular/1.0.0");
    _ = f.get("/api/v1/packages/popular/1.0.0");
    const stats_response = f.get("/api/v1/packages/popular/stats");
    try testing.expectEqual(Status.ok, stats_response.status);
    try testing.expect(std.mem.indexOf(u8, stats_response.body, "\"total_downloads\":2") != null);
    const hits = f.get("/api/v1/search?q=popular");
    try testing.expect(std.mem.indexOf(u8, hits.body, "\"downloads\":2") != null);
}

test "search matches manifest tags and publish blocks process execution primitives" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const alice = try f.user("alice", null);
    try expectError(try f.publish(alice, "unsafe", "1.0.0", "[]", .{ .suspicious = true }), .unprocessable_entity, "SuspiciousCode");
    try testing.expectEqual(Status.created, (try f.publish(alice, "imagekit", "1.0.0", "[]", .{ .tags = "[\"graphics\",\"image\"]" })).status);
    const hits = f.get("/api/v1/search?q=graphics");
    try testing.expect(std.mem.indexOf(u8, hits.body, "\"name\":\"imagekit\"") != null);
}

test "publish requires a token and package ownership" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const alice = try f.user("alice", null);
    const bob = try f.user("bob", null);
    try expectError(try f.publish(null, "strings", "1.0.0", "[]", .{}), .unauthorized, "Unauthorized");
    try expectError(try f.publish("Bearer fgm_wrong", "strings", "1.0.0", "[]", .{}), .unauthorized, "Unauthorized");
    try testing.expectEqual(Status.created, (try f.publish(alice, "strings", "1.0.0", "[]", .{})).status);
    try expectError(try f.publish(bob, "strings", "1.1.0", "[]", .{}), .forbidden, "NotPackageOwner");
    // Rotating a token invalidates the old one.
    const rotated = try f.user("alice", null);
    try expectError(try f.publish(alice, "strings", "1.1.0", "[]", .{}), .unauthorized, "Unauthorized");
    try testing.expectEqual(Status.created, (try f.publish(rotated, "strings", "1.1.0", "[]", .{})).status);
}

test "checksums and signatures are verified on upload and by verifyStore" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const key = try package.keyPairFromSeedHex("0202020202020202020202020202020202020202020202020202020202020202");
    const other = try package.keyPairFromSeedHex("0303030303030303030303030303030303030303030303030303030303030303");
    const signer = try f.user("signer", &std.fmt.bytesToHex(key.public_key.toBytes(), .lower));
    const plain = try f.user("plain", null);
    try expectError(try f.publish(plain, "plain", "1.0.0", "[]", .{ .tamper = true }), .bad_request, "PackageChecksumMismatch");
    try expectError(try f.publish(plain, "plain", "1.0.0", "[]", .{ .key = key }), .bad_request, "UnknownSigningKey");
    try expectError(try f.publish(signer, "signed", "1.0.0", "[]", .{}), .bad_request, "SignatureRequired");
    try expectError(try f.publish(signer, "signed", "1.0.0", "[]", .{ .key = other }), .bad_request, "SignatureVerificationFailed");
    try testing.expectEqual(Status.created, (try f.publish(signer, "signed", "1.0.0", "[]", .{ .key = key })).status);
    const download = f.get("/api/v1/packages/signed/1.0.0");
    const bundle = try std.json.parseFromSliceLeaky(package.Bundle, f.arena.allocator(), download.body, .{ .ignore_unknown_fields = true });
    try package.verify(bundle.public_key.?, bundle.sha256.?, bundle.signature.?);

    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    try testing.expectEqual(@as(usize, 0), try verifyStore(f.arena.allocator(), testing.io, f.tmp.dir, &sink.writer));
    // Tampering with stored content is detected.
    const path = "packages/signed/1.0.0.json";
    const stored = try f.tmp.dir.readFileAlloc(testing.io, path, f.arena.allocator(), .unlimited);
    const altered = try std.mem.replaceOwned(u8, f.arena.allocator(), stored, "cHV0cyAxCg==", "cHV0cyAyCg==");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = altered });
    sink.clearRetainingCapacity();
    try testing.expectEqual(@as(usize, 1), try verifyStore(f.arena.allocator(), testing.io, f.tmp.dir, &sink.writer));
    try testing.expect(std.mem.indexOf(u8, sink.written(), "FAIL signed 1.0.0: PackageChecksumMismatch") != null);
}

test "semantic versioning is enforced per compatibility line and versions are immutable" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const alice = try f.user("alice", null);
    for ([_][]const u8{ "0.1.0", "0.1.1", "0.2.0", "1.0.0", "2.0.0", "1.1.0", "0.1.2" }) |v| {
        try testing.expectEqual(Status.created, (try f.publish(alice, "lib", v, "[]", .{})).status);
    }
    try expectError(try f.publish(alice, "lib", "2.0.0", "[]", .{}), .conflict, "PackageAlreadyPublished");
    try expectError(try f.publish(alice, "lib", "1.0.5", "[]", .{}), .unprocessable_entity, "VersionNotIncreasing");
    try expectError(try f.publish(alice, "lib", "0.1.1", "[]", .{}), .conflict, "PackageAlreadyPublished");
    try expectError(try f.publish(alice, "lib", "0.2.0", "[]", .{}), .conflict, "PackageAlreadyPublished");
    try checkSemver(&.{ "1.2.0", "2.0.0" }, "1.2.1");
    try testing.expectError(error.VersionNotIncreasing, checkSemver(&.{"1.2.0"}, "1.1.9"));
    try testing.expectError(error.VersionNotIncreasing, checkSemver(&.{"0.3.4"}, "0.3.2"));
    try checkSemver(&.{"0.3.4"}, "0.2.9");
}

test "manifests are validated before anything is stored" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const alice = try f.user("alice", null);
    try expectError(try f.publish(alice, "Bad", "1.0.0", "[]", .{}), .unprocessable_entity, "InvalidPackageName");
    try expectError(try f.publish(alice, "pkg", "1.0", "[]", .{}), .unprocessable_entity, "InvalidVersion");
    try expectError(try f.publish(alice, "pkg", "1.0.0", "[]", .{ .entry = false }), .unprocessable_entity, "MissingEntryPoint");
    try expectError(try f.publish(alice, "pkg", "1.0.0", "[{\"name\":\"pkg\",\"version\":\"*\"}]", .{}), .unprocessable_entity, "SelfDependency");
    try expectError(try f.publish(alice, "pkg", "1.0.0", "[{\"name\":\"dep\",\"version\":\"1.0.0\",\"path\":\"../dep\"}]", .{}), .unprocessable_entity, "RegistryPathDependency");
    try expectError(try f.publish(alice, "pkg", "1.0.0", "[{\"name\":\"dep\",\"version\":\"~> 1.0\"}]", .{}), .unprocessable_entity, "UnresolvableDependency");
    try expectError(try f.publish(alice, "pkg", "1.0.0", "[{\"name\":\"dep\",\"version\":\"^1\"}]", .{}), .unprocessable_entity, "InvalidVersionConstraint");
    try testing.expectEqual(Status.created, (try f.publish(alice, "dep", "1.4.0", "[]", .{})).status);
    try testing.expectEqual(Status.created, (try f.publish(alice, "pkg", "1.0.0", "[{\"name\":\"dep\",\"version\":\"~> 1.0\"}]", .{})).status);
    const a = f.arena.allocator();
    for ([_][]const u8{
        "not json",
        "{\"gemspec\":\"{}\",\"files\":[],\"extra\":1}",
        "{\"gemspec\":\"{}\",\"files\":[],\"public_key\":\"00\"}",
    }) |body| {
        const response = f.registry.handle(a, .{ .method = .POST, .target = "/api/v1/packages", .authorization = alice, .body = body });
        try testing.expectEqual(Status.bad_request, response.status);
    }
    const unsafe = "{\"gemspec\":\"{\\\"format_version\\\":1,\\\"name\\\":\\\"x\\\",\\\"version\\\":\\\"1.0.0\\\",\\\"summary\\\":\\\"x\\\"}\",\"files\":[{\"path\":\"lib/../x\",\"content_base64\":\"\"}],\"sha256\":\"00\"}";
    try expectError(f.registry.handle(a, .{ .method = .POST, .target = "/api/v1/packages", .authorization = alice, .body = unsafe }), .unprocessable_entity, "InvalidPackagePath");
    try expectError(f.registry.handle(a, .{ .method = .DELETE, .target = "/api/v1/packages/dep", .authorization = alice }), .method_not_allowed, "MethodNotAllowed");
    // Only the two successful publishes were stored, and staging is clean.
    try testing.expectEqualStrings("{\"versions\":[\"1.0.0\"]}", f.get("/api/v1/packages/pkg").body);
    var tmp_dir = try f.tmp.dir.openDir(testing.io, "tmp", .{ .iterate = true });
    defer tmp_dir.close(testing.io);
    var it = tmp_dir.iterate();
    try testing.expect(try it.next(testing.io) == null);
}
