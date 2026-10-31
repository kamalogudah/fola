//! Folagem registry v1: bounded JSON requests, base64 library payloads, no hooks.
const std = @import("std");
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const limit = 16 * 1024 * 1024;
const File = struct { path: []const u8, content_base64: []const u8 };
const Versions = struct { versions: []const []const u8 };
const Bundle = struct { gemspec: []const u8, files: []const File };

pub const Client = struct {
    a: Allocator,
    io: std.Io,
    url: []const u8,
    token: ?[]const u8 = null,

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
        switch (@intFromEnum(response.status)) {
            200...299 => {},
            401, 403 => return error.RegistryUnauthorized,
            404 => return error.PackageNotFound,
            409 => return error.PackageAlreadyPublished,
            else => return error.RegistryRequestFailed,
        }
        return self.a.dupe(u8, writer.buffered());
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
        const parsed = try std.json.parseFromSlice(Bundle, self.a, bytes, .{});
        defer parsed.deinit();
        if (parsed.value.gemspec.len > 1024 * 1024) return error.PackageTooLarge;
        try target.writeFile(self.io, .{ .sub_path = "fola.gemspec", .data = parsed.value.gemspec });
        try target.createDir(self.io, "lib", .default_dir);
        for (parsed.value.files) |file| {
            if (!safePath(file.path)) return error.InvalidPackagePath;
            const decoder = std.base64.standard.Decoder;
            const data = try self.a.alloc(u8, try decoder.calcSizeForSlice(file.content_base64));
            defer self.a.free(data);
            try decoder.decode(data, file.content_base64);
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
        const body = try std.json.Stringify.valueAlloc(a, Bundle{ .gemspec = gemspec, .files = files.items }, .{});
        if (body.len > limit) return error.PackageTooLarge;
        const response = try self.request("/api/v1/packages", body);
        self.a.free(response);
    }
};

fn safePath(path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, "lib/") or std.mem.indexOfScalar(u8, path, '\\') != null or std.mem.indexOfScalar(u8, path, 0) != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    var depth: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        depth += 1;
    }
    return depth <= 66;
}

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
    std.mem.sort(File, files.items, {}, struct {
        fn less(_: void, lhs: File, rhs: File) bool {
            return std.mem.lessThan(u8, lhs.path, rhs.path);
        }
    }.less);
}

test "registry payload paths stay inside lib" {
    try std.testing.expect(safePath("lib/a/data.bin"));
    for ([_][]const u8{ "../x", "/lib/x", "lib/../x", "lib//x", "lib/./x", "lib/a\\b", "lib/", "fola.gemspec" }) |path| try std.testing.expect(!safePath(path));
}
