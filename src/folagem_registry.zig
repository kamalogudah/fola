//! Folagem registry v1 client: bounded JSON requests, base64 library payloads,
//! SHA-256 content checksums, optional Ed25519 publisher signatures, no hooks.
const std = @import("std");
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const package = @import("folagem_package.zig");
const limit = package.max_bundle_bytes;
const File = package.File;
const Bundle = package.Bundle;
const safePath = package.safePath;
const Versions = struct { versions: []const []const u8 };
const ErrorBody = struct { @"error": []const u8 = "", message: []const u8 = "" };

pub const Client = struct {
    a: Allocator,
    io: std.Io,
    url: []const u8,
    token: ?[]const u8 = null,
    /// Signs published checksums when set (from FOLAGEM_SIGNING_KEY).
    signing_key: ?std.crypto.sign.Ed25519.KeyPair = null,
    /// Rejects downloads that carry no publisher signature.
    require_signatures: bool = false,

    pub fn request(self: Client, endpoint: []const u8, payload: ?[]const u8) ![]u8 {
        const uri = try std.Uri.parse(self.url);
        if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidRegistryUrl;
        const host = if (uri.host) |h| h.percent_encoded else return error.InvalidRegistryUrl;
        if (!std.mem.eql(u8, uri.scheme, "https") and !(std.mem.eql(u8, uri.scheme, "http") and (std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "[::1]")))) return error.InsecureRegistryUrl;
        const url = try std.fmt.allocPrint(self.a, "{s}{s}", .{ std.mem.trimEnd(u8, self.url, "/"), endpoint });
        defer self.a.free(url);
        const authorization = if (self.token) |t| try std.fmt.allocPrint(self.a, "Bearer {s}", .{t}) else null;
        defer if (authorization) |value| self.a.free(value);
        if (authorization) |value| {
            for (value) |c| if (c < 32 or c == 127) return error.InvalidRegistryToken;
        }
        var client: std.http.Client = .{ .allocator = self.a, .io = self.io };
        defer client.deinit();
        const buffer = try self.a.alloc(u8, limit);
        defer self.a.free(buffer);
        var writer = std.Io.Writer.fixed(buffer);
        const response = try client.fetch(.{
            .location = .{ .url = url },
            .payload = payload,
            .redirect_behavior = .unhandled,
            .response_writer = &writer,
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .authorization = if (authorization) |value| .{ .override = value } else .omit,
            },
        });
        const status = @intFromEnum(response.status);
        if (status < 200 or status > 299) self.reportError(writer.buffered());
        switch (status) {
            200...299 => {},
            401, 403 => return error.RegistryUnauthorized,
            404 => return error.PackageNotFound,
            409 => return error.PackageAlreadyPublished,
            400, 413, 422 => return error.PackageRejected,
            else => return error.RegistryRequestFailed,
        }
        return self.a.dupe(u8, writer.buffered());
    }

    /// Prints a registry's `{"error":..,"message":..}` diagnostic to stderr.
    fn reportError(self: Client, body: []const u8) void {
        const parsed = std.json.parseFromSlice(ErrorBody, self.a, body, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        if (parsed.value.@"error".len == 0 and parsed.value.message.len == 0) return;
        var buffer: [1024]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, "folagem: registry: {s}: {s}\n", .{ parsed.value.@"error", parsed.value.message }) catch return;
        for (line[0 .. line.len - 1]) |*c| if (c.* < 32 or c.* == 127) {
            c.* = '?';
        };
        std.Io.File.stderr().writeStreamingAll(self.io, line) catch {};
    }

    pub fn search(self: Client, query: []const u8) ![]u8 {
        var encoded: std.Io.Writer.Allocating = .init(self.a);
        defer encoded.deinit();
        for (query) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
                try encoded.writer.writeByte(c);
            } else try encoded.writer.print("%{X:0>2}", .{c});
        }
        const endpoint = try std.fmt.allocPrint(self.a, "/api/v1/search?q={s}", .{encoded.written()});
        defer self.a.free(endpoint);
        const bytes = try self.request(endpoint, null);
        errdefer self.a.free(bytes);
        const parsed = try std.json.parseFromSlice(std.json.Value, self.a, bytes, .{});
        defer parsed.deinit();
        return bytes;
    }

    pub fn versions(self: Client, name: []const u8) !std.json.Parsed(Versions) {
        const endpoint = try std.fmt.allocPrint(self.a, "/api/v1/packages/{s}", .{name});
        defer self.a.free(endpoint);
        const bytes = try self.request(endpoint, null);
        defer self.a.free(bytes);
        return std.json.parseFromSlice(Versions, self.a, bytes, .{ .allocate = .alloc_always });
    }

    pub fn download(self: Client, name: []const u8, version: []const u8, target: Dir) !void {
        const endpoint = try std.fmt.allocPrint(self.a, "/api/v1/packages/{s}/{s}", .{ name, version });
        defer self.a.free(endpoint);
        const bytes = try self.request(endpoint, null);
        defer self.a.free(bytes);
        const parsed = try std.json.parseFromSlice(Bundle, self.a, bytes, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const bundle = parsed.value;
        if (bundle.gemspec.len > package.max_spec_bytes) return error.PackageTooLarge;
        // Verify integrity and provenance before writing anything to disk.
        const actual = try package.bundleChecksum(self.a, bundle.gemspec, bundle.files);
        const expected = bundle.sha256 orelse return error.MissingPackageChecksum;
        if (!std.mem.eql(u8, expected, &actual)) return error.PackageChecksumMismatch;
        if (bundle.signature) |signature| {
            try package.verify(bundle.public_key orelse return error.SignatureVerificationFailed, &actual, signature);
        } else if (self.require_signatures) return error.UnsignedPackage;
        try target.writeFile(self.io, .{ .sub_path = "fola.gemspec", .data = bundle.gemspec });
        try target.createDir(self.io, "lib", .default_dir);
        for (bundle.files) |file| {
            const data = try package.decodeBase64(self.a, file.content_base64);
            defer self.a.free(data);
            if (std.fs.path.dirname(file.path)) |parent| try target.createDirPath(self.io, parent);
            const out = try target.createFile(self.io, file.path, .{ .exclusive = true });
            defer out.close(self.io);
            try out.writeStreamingAll(self.io, data);
        }
    }

    pub fn publish(self: Client, project: Dir, gemspec: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.a);
        defer arena.deinit();
        const a = arena.allocator();
        var files: std.ArrayList(File) = .empty;
        var library = try project.openDir(self.io, "lib", .{ .iterate = true, .follow_symlinks = false });
        defer library.close(self.io);
        var total: usize = gemspec.len;
        try collect(a, self.io, library, "lib", &files, &total, 0);
        std.mem.sort(File, files.items, {}, package.pathLess);
        const sum = try package.bundleChecksum(a, gemspec, files.items);
        const signature = if (self.signing_key) |key| try package.sign(key, &sum) else null;
        const bundle: Bundle = .{ .gemspec = gemspec, .files = files.items, .sha256 = &sum, .signature = if (signature) |*sig| sig else null };
        const body = try std.json.Stringify.valueAlloc(a, bundle, .{ .emit_null_optional_fields = false });
        if (body.len > limit) return error.PackageTooLarge;
        const response = try self.request("/api/v1/packages", body);
        self.a.free(response);
    }
};

fn collect(a: Allocator, io: std.Io, dir: Dir, prefix: []const u8, files: *std.ArrayList(File), total: *usize, depth: usize) anyerror!void {
    if (depth > 64) return error.PackageTooDeep;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ prefix, entry.name });
        if (!safePath(path)) return error.InvalidPackagePath;
        switch (entry.kind) {
            .file => {
                const data = try dir.readFileAlloc(io, entry.name, a, .limited(limit - total.*));
                const encoder = std.base64.standard.Encoder;
                total.* += encoder.calcSize(data.len);
                if (total.* > limit) return error.PackageTooLarge;
                const encoded = try a.alloc(u8, encoder.calcSize(data.len));
                _ = encoder.encode(encoded, data);
                try files.append(a, .{ .path = path, .content_base64 = encoded });
            },
            .directory => {
                var child = try dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
                defer child.close(io);
                try collect(a, io, child, path, files, total, depth + 1);
            },
            else => return error.UnsupportedPackageFile,
        }
    }
}
