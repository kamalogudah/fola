//! Folagem dependency resolution, lockfiles, and registry integration.
const std = @import("std");
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const constraints = @import("folagem_version.zig");
const Registry = @import("folagem_registry.zig").Client;

const Dependency = struct {
    name: []const u8,
    version: []const u8,
    path: ?[]const u8 = null,
};
const Spec = struct {
    format_version: u32,
    name: []const u8,
    version: []const u8,
    summary: []const u8,
    authors: []const []const u8 = &.{},
    license: ?[]const u8 = null,
    dependencies: []const Dependency = &.{},
};

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or !std.ascii.isLower(name[0])) return false;
    for (name) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_' and c != '-') return false;
    return true;
}

fn validVersion(version: []const u8) bool {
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

fn parseSpec(a: Allocator, bytes: []const u8) !std.json.Parsed(Spec) {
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

fn readSpec(a: Allocator, io: std.Io, dir: Dir) !std.json.Parsed(Spec) {
    const bytes = try dir.readFileAlloc(io, "fola.gemspec", a, .limited(1024 * 1024));
    defer a.free(bytes);
    return parseSpec(a, bytes);
}

fn writeNew(io: std.Io, dir: Dir, path: []const u8, data: []const u8) !void {
    const file = try dir.createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

fn scaffold(a: Allocator, io: std.Io, parent: Dir, name: []const u8) !void {
    if (!validName(name)) return error.InvalidPackageName;
    // Refuse existing destinations, including symlinks, before writing anything.
    try parent.createDir(io, name, .default_dir);
    errdefer parent.deleteTree(io, name) catch {};
    var dir = try parent.openDir(io, name, .{});
    defer dir.close(io);
    try dir.createDir(io, "lib", .default_dir);
    try dir.createDir(io, "test", .default_dir);
    const metadata = try std.fmt.allocPrint(a, "{{\n  \"format_version\": 1,\n  \"name\": \"{s}\",\n  \"version\": \"0.1.0\",\n  \"summary\": \"A Fola package\",\n  \"authors\": [],\n  \"dependencies\": []\n}}\n", .{name});
    defer a.free(metadata);
    try writeNew(io, dir, "fola.gemspec", metadata);
    const entry = try std.fmt.allocPrint(a, "lib/{s}.fola", .{name});
    defer a.free(entry);
    try writeNew(io, dir, entry, "# Package entry point. Define your public methods and classes here.\n");
    try writeNew(io, dir, "test/smoke.fola", "# Run with: fola run -I lib test/smoke.fola\nputs \"Package scaffold ready\"\n");
    const readme = try std.fmt.allocPrint(a, "# {s}\n\nA Fola package.\n\nInstall dependencies with `folagem install`.\n", .{name});
    defer a.free(readme);
    try writeNew(io, dir, "README.md", readme);
    try writeNew(io, dir, ".gitignore", ".folagem/\n");
}

const Package = struct {
    source: [:0]const u8,
    spec: std.json.Parsed(Spec),
};

const Requirement = struct { parent: []const u8, dep: Dependency };
const LockedPackage = struct { name: []const u8, version: []const u8, source: []const u8 };
const Lock = struct { format_version: u32 = 1, request: []const u8, packages: []const LockedPackage };

const Installer = struct {
    a: Allocator,
    io: std.Io,
    store: ?[]const u8,
    packages: std.ArrayList(Package) = .empty,
    registry: ?Registry = null,
    update: bool = false,
    locked: ?Lock = null,
    project_path: ?[]const u8 = null,

    fn deinit(self: *Installer) void {
        for (self.packages.items) |pkg| {
            self.a.free(pkg.source);
            pkg.spec.deinit();
        }
        self.packages.deinit(self.a);
    }

    fn truncate(self: *Installer, count: usize) void {
        while (self.packages.items.len > count) {
            const pkg = self.packages.pop().?;
            self.a.free(pkg.source);
            pkg.spec.deinit();
        }
    }

    fn cycle(self: *Installer, index: usize, states: *[256]u8) !void {
        if (states[index] == 1) return error.DependencyCycle;
        if (states[index] == 2) return;
        states[index] = 1;
        for (self.packages.items[index].spec.value.dependencies) |dep| {
            for (self.packages.items, 0..) |pkg, i| {
                if (std.mem.eql(u8, pkg.spec.value.name, dep.name)) try self.cycle(i, states);
            }
        }
        states[index] = 2;
    }

    fn solve(self: *Installer, requirements: []const Requirement) anyerror!void {
        // Consume already selected requirements iteratively, so dense graphs
        // use stack space proportional to packages rather than dependency edges.
        var pending = requirements;
        scan: while (pending.len != 0) {
            const requirement = pending[0];
            const dep = requirement.dep;
            for (self.packages.items) |pkg| {
                if (!std.mem.eql(u8, pkg.spec.value.name, dep.name)) continue;
                if (!try constraints.matches(dep.version, pkg.spec.value.version)) return error.DependencyConflict;
                if (dep.path) |path| {
                    const full = try std.fs.path.resolve(self.a, &.{ requirement.parent, path });
                    defer self.a.free(full);
                    const real = try Dir.cwd().realPathFileAlloc(self.io, full, self.a);
                    defer self.a.free(real);
                    if (!std.mem.eql(u8, real, pkg.source)) return error.DependencyConflict;
                }
                pending = pending[1..];
                continue :scan;
            }
            break;
        }
        if (pending.len == 0) {
            var states = [_]u8{0} ** 256;
            for (self.packages.items, 0..) |_, i| try self.cycle(i, &states);
            return;
        }
        const requirement = pending[0];
        const dep = requirement.dep;
        if (self.packages.items.len >= 256) return error.TooManyDependencies;
        if (dep.path) |path| {
            const full = try std.fs.path.resolve(self.a, &.{ requirement.parent, path });
            defer self.a.free(full);
            return self.choose(full, pending);
        }
        if (self.locked) |lock| {
            for (lock.packages) |pkg| {
                if (!std.mem.eql(u8, pkg.name, dep.name)) continue;
                if (!try constraints.matches(dep.version, pkg.version)) return error.LockfileOutOfDate;
                const path = if (self.store) |store|
                    try std.fs.path.join(self.a, &.{ store, dep.name, pkg.version })
                else if (self.registry != null) try self.download(dep.name, pkg.version) else return error.PackageStoreNotConfigured;
                defer self.a.free(path);
                return self.choose(path, pending);
            }
            return error.LockfileOutOfDate;
        }
        var versions: std.ArrayList([]const u8) = .empty;
        defer {
            for (versions.items) |version| self.a.free(version);
            versions.deinit(self.a);
        }
        if (self.store) |store| {
            const path = try std.fs.path.join(self.a, &.{ store, dep.name });
            defer self.a.free(path);
            var dir = try Dir.cwd().openDir(self.io, path, .{ .iterate = true });
            defer dir.close(self.io);
            var it = dir.iterate();
            while (try it.next(self.io)) |entry| {
                if (entry.kind == .directory and validVersion(entry.name) and try constraints.matches(dep.version, entry.name)) {
                    const version = try self.a.dupe(u8, entry.name);
                    errdefer self.a.free(version);
                    try versions.append(self.a, version);
                }
            }
        } else if (self.registry) |registry| {
            const available = try registry.versions(dep.name);
            defer available.deinit();
            for (available.value.versions) |version| {
                if (!validVersion(version)) return error.InvalidRegistryVersion;
                if (try constraints.matches(dep.version, version)) {
                    const copy = try self.a.dupe(u8, version);
                    errdefer self.a.free(copy);
                    try versions.append(self.a, copy);
                }
            }
        } else return error.PackageStoreNotConfigured;
        std.mem.sort([]const u8, versions.items, {}, struct {
            fn newer(_: void, lhs: []const u8, rhs: []const u8) bool {
                return (constraints.parse(lhs) catch unreachable).order(constraints.parse(rhs) catch unreachable) == .gt;
            }
        }.newer);
        var failure: anyerror = error.NoPackageVersions;
        for (versions.items) |version| {
            const path = if (self.store) |store|
                try std.fs.path.join(self.a, &.{ store, dep.name, version })
            else
                try self.download(dep.name, version);
            defer self.a.free(path);
            self.choose(path, pending) catch |err| {
                switch (err) {
                    error.DependencyConflict, error.DependencyCycle, error.NoPackageVersions, error.PackageIdentityMismatch, error.FileNotFound, error.PackageNotFound, error.LockfileOutOfDate => {
                        failure = err;
                        continue;
                    },
                    else => return err,
                }
            };
            return;
        }
        return failure;
    }

    fn choose(self: *Installer, path: []const u8, pending: []const Requirement) anyerror!void {
        const source = try Dir.cwd().realPathFileAlloc(self.io, path, self.a);
        var owned = false;
        defer if (!owned) self.a.free(source);
        var dir = try Dir.cwd().openDir(self.io, source, .{});
        defer dir.close(self.io);
        const spec = try readSpec(self.a, self.io, dir);
        defer if (!owned) spec.deinit();
        const dep = pending[0].dep;
        if (!std.mem.eql(u8, spec.value.name, dep.name) or !try constraints.matches(dep.version, spec.value.version)) return error.PackageIdentityMismatch;
        if (self.locked) |lock| {
            const relative = try std.fs.path.relative(self.a, self.project_path.?, null, self.project_path.?, source);
            defer self.a.free(relative);
            var allowed = false;
            for (lock.packages) |pkg| {
                if (std.mem.eql(u8, pkg.name, dep.name) and std.mem.eql(u8, pkg.version, spec.value.version) and std.mem.eql(u8, pkg.source, relative)) allowed = true;
            }
            if (!allowed) return error.LockfileOutOfDate;
        }
        const before = self.packages.items.len;
        try self.packages.append(self.a, .{ .source = source, .spec = spec });
        owned = true;
        errdefer self.truncate(before);
        var next: std.ArrayList(Requirement) = .empty;
        defer next.deinit(self.a);
        for (spec.value.dependencies) |child| try next.append(self.a, .{ .parent = source, .dep = child });
        try next.appendSlice(self.a, pending[1..]);
        try self.solve(next.items);
    }

    fn download(self: *Installer, name: []const u8, version: []const u8) ![]const u8 {
        const registry = self.registry.?;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(registry.url, &digest, .{});
        const path = try std.fmt.allocPrint(self.a, "{s}/.folagem/registry/{s}/{s}-{s}", .{ self.project_path.?, std.fmt.bytesToHex(digest, .lower), name, version });
        errdefer self.a.free(path);
        var existing = Dir.cwd().openDir(self.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                try Dir.cwd().createDirPath(self.io, std.fs.path.dirname(path).?);
                const stage = try std.fmt.allocPrint(self.a, "{s}.downloading", .{path});
                defer self.a.free(stage);
                try Dir.cwd().createDir(self.io, stage, .default_dir);
                defer Dir.cwd().deleteTree(self.io, stage) catch {};
                var dir = try Dir.cwd().openDir(self.io, stage, .{});
                defer dir.close(self.io);
                try registry.download(name, version, dir);
                const spec = try readSpec(self.a, self.io, dir);
                defer spec.deinit();
                if (!std.mem.eql(u8, spec.value.name, name) or !std.mem.eql(u8, spec.value.version, version)) return error.PackageIdentityMismatch;
                for (spec.value.dependencies) |dep| if (dep.path != null) return error.RegistryPathDependency;
                try Dir.cwd().renamePreserve(stage, .cwd(), path, self.io);
                return path;
            },
            else => return err,
        };
        existing.close(self.io);
        return path;
    }

    fn writeLock(self: *Installer, project: Dir, request: []const u8) !void {
        const packages = try self.a.alloc(LockedPackage, self.packages.items.len);
        defer self.a.free(packages);
        var initialized: usize = 0;
        defer for (packages[0..initialized]) |pkg| self.a.free(pkg.source);
        for (self.packages.items, packages) |pkg, *entry| {
            entry.* = .{ .name = pkg.spec.value.name, .version = pkg.spec.value.version, .source = try std.fs.path.relative(self.a, self.project_path.?, null, self.project_path.?, pkg.source) };
            initialized += 1;
        }
        std.mem.sort(LockedPackage, packages, {}, struct {
            fn less(_: void, lhs: LockedPackage, rhs: LockedPackage) bool {
                return std.mem.lessThan(u8, lhs.name, rhs.name);
            }
        }.less);
        const bytes = try std.json.Stringify.valueAlloc(self.a, Lock{ .request = request, .packages = packages }, .{ .whitespace = .indent_2 });
        defer self.a.free(bytes);
        const file = try project.createFile(self.io, "fola.lock.tmp", .{ .exclusive = true });
        defer project.deleteFile(self.io, "fola.lock.tmp") catch {};
        {
            defer file.close(self.io);
            try file.writeStreamingAll(self.io, bytes);
        }
        try project.rename("fola.lock.tmp", project, "fola.lock", self.io);
    }

    fn install(self: *Installer, project: Dir, selected: ?[]const u8) !void {
        const root: ?std.json.Parsed(Spec) = readSpec(self.a, self.io, project) catch |err| switch (err) {
            error.FileNotFound => if (selected != null) null else return err,
            else => return err,
        };
        defer if (root) |spec| spec.deinit();
        const parent = try project.realPathFileAlloc(self.io, ".", self.a);
        defer self.a.free(parent);
        self.project_path = parent;
        defer self.project_path = null;
        var requirements: std.ArrayList(Requirement) = .empty;
        defer requirements.deinit(self.a);
        var found = selected == null;
        for (if (root) |spec| spec.value.dependencies else &.{}) |dep| {
            if (selected == null or std.mem.eql(u8, selected.?, dep.name)) {
                found = true;
                try requirements.append(self.a, .{ .parent = parent, .dep = dep });
            }
        }
        if (!found) {
            if (!validName(selected.?)) return error.InvalidPackageName;
            try requirements.append(self.a, .{ .parent = parent, .dep = .{ .name = selected.?, .version = "*" } });
        }
        const dependencies = try self.a.alloc(Dependency, requirements.items.len);
        defer self.a.free(dependencies);
        for (requirements.items, dependencies) |req, *dep| dep.* = req.dep;
        const request_data = try std.json.Stringify.valueAlloc(self.a, .{ .dependencies = dependencies, .store = self.store, .registry = if (self.registry) |r| r.url else null }, .{});
        defer self.a.free(request_data);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(request_data, &digest, .{});
        const request_hex = std.fmt.bytesToHex(digest, .lower);
        const request = &request_hex;
        var lock: ?std.json.Parsed(Lock) = null;
        defer if (lock) |l| l.deinit();
        defer self.locked = null;
        if (!self.update) {
            const bytes = project.readFileAlloc(self.io, "fola.lock", self.a, .limited(1024 * 1024)) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (bytes) |data| {
                defer self.a.free(data);
                lock = try std.json.parseFromSlice(Lock, self.a, data, .{ .allocate = .alloc_always });
                if (lock.?.value.format_version != 1) return error.UnsupportedLockVersion;
                for (lock.?.value.packages, 0..) |pkg, i| {
                    if (!validName(pkg.name) or !validVersion(pkg.version)) return error.InvalidLockfile;
                    for (lock.?.value.packages[0..i]) |prior| if (std.mem.eql(u8, pkg.name, prior.name)) return error.InvalidLockfile;
                }
                if (std.mem.eql(u8, lock.?.value.request, request)) self.locked = lock.?.value;
            }
        }
        try self.solve(requirements.items);
        if (self.packages.items.len == 0) return self.writeLock(project, request);
        // Resolve the entire graph before touching the destination. Stage all
        // payloads before publishing; an interrupted copy is never installed.
        try project.createDirPath(self.io, ".folagem/packages");
        var destination = try project.openDir(self.io, ".folagem/packages", .{});
        defer destination.close(self.io);
        try destination.createDir(self.io, ".installing", .default_dir);
        defer destination.deleteTree(self.io, ".installing") catch {};
        var staging = try destination.openDir(self.io, ".installing", .{});
        defer staging.close(self.io);
        for (self.packages.items) |pkg| {
            const key = try std.fmt.allocPrint(self.a, "{s}-{s}", .{ pkg.spec.value.name, pkg.spec.value.version });
            defer self.a.free(key);
            try staging.createDir(self.io, key, .default_dir);
            var target = try staging.openDir(self.io, key, .{});
            defer target.close(self.io);
            var source = try Dir.cwd().openDir(self.io, pkg.source, .{});
            defer source.close(self.io);
            // Only metadata and the library are distributed in format v1.
            try source.copyFile("fola.gemspec", target, "fola.gemspec", self.io, .{});
            try target.createDir(self.io, "lib", .default_dir);
            var library = try source.openDir(self.io, "lib", .{ .iterate = true, .follow_symlinks = false });
            defer library.close(self.io);
            var out = try target.openDir(self.io, "lib", .{});
            defer out.close(self.io);
            try copyLibrary(self.io, library, out, 0);
        }
        for (self.packages.items) |pkg| {
            const key = try std.fmt.allocPrint(self.a, "{s}-{s}", .{ pkg.spec.value.name, pkg.spec.value.version });
            defer self.a.free(key);
            staging.renamePreserve(key, destination, key, self.io) catch |err| switch (err) {
                // Versions are immutable. Reinstalling is a no-op after checking
                // the existing metadata; never overwrite user files.
                error.PathAlreadyExists => {
                    var existing = try destination.openDir(self.io, key, .{ .follow_symlinks = false });
                    defer existing.close(self.io);
                    const spec = try readSpec(self.a, self.io, existing);
                    defer spec.deinit();
                    if (!std.mem.eql(u8, spec.value.name, pkg.spec.value.name) or !std.mem.eql(u8, spec.value.version, pkg.spec.value.version)) return error.PackageIdentityMismatch;
                },
                else => return err,
            };
        }
        try self.writeLock(project, request);
    }
};

fn copyLibrary(io: std.Io, source: Dir, target: Dir, depth: usize) anyerror!void {
    if (depth > 64) return error.PackageTooDeep;
    var it = source.iterate();
    while (try it.next(io)) |entry| switch (entry.kind) {
        .file => try source.copyFile(entry.name, target, entry.name, io, .{}),
        .directory => {
            try target.createDir(io, entry.name, .default_dir);
            var src = try source.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
            defer src.close(io);
            var dst = try target.openDir(io, entry.name, .{});
            defer dst.close(io);
            try copyLibrary(io, src, dst, depth + 1);
        },
        else => return error.UnsupportedPackageFile,
    };
}

const usage =
    "Usage: folagem init [name]\n" ++
    "       folagem install [name]\n" ++
    "       folagem update [name]\n" ++
    "       folagem search <query>\n" ++
    "       folagem publish\n\n" ++
    "init creates a new package directory (default: my_package).\n" ++
    "install installs all dependencies, or one named package and its graph.\n" ++
    "update refreshes locked versions; publish uploads the current package.\n" ++
    "Use dependency paths, FOLAGEM_PATH, or FOLAGEM_REGISTRY (HTTP API).\n";

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        var buffer: [2048]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, "folagem: {s}\nUse folagem --help for usage.\n", .{@errorName(err)}) catch "folagem: failed\n";
        std.Io.File.stderr().writeStreamingAll(init.io, message) catch {};
        std.process.exit(1);
    };
}

fn run(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len == 2 and (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "help"))) {
        return std.Io.File.stdout().writeStreamingAll(init.io, usage);
    }
    if (args.len < 2 or args.len > 3) return error.InvalidUsage;
    const registry: ?Registry = if (init.environ_map.get("FOLAGEM_REGISTRY")) |url| .{ .a = a, .io = init.io, .url = url, .token = init.environ_map.get("FOLAGEM_TOKEN") } else null;
    if (std.mem.eql(u8, args[1], "search")) {
        if (args.len != 3) return error.InvalidUsage;
        const client = registry orelse return error.RegistryNotConfigured;
        const response = try client.search(args[2]);
        defer a.free(response);
        try std.Io.File.stdout().writeStreamingAll(init.io, response);
        try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
    } else if (std.mem.eql(u8, args[1], "publish")) {
        if (args.len != 2) return error.InvalidUsage;
        const client = registry orelse return error.RegistryNotConfigured;
        const spec = try readSpec(a, init.io, .cwd());
        defer spec.deinit();
        for (spec.value.dependencies) |dep| if (dep.path != null) return error.RegistryPathDependency;
        const bytes = try std.json.Stringify.valueAlloc(a, spec.value, .{});
        defer a.free(bytes);
        try client.publish(.cwd(), bytes);
        try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(a, "Published {s} {s}\n", .{ spec.value.name, spec.value.version }));
    } else if (std.mem.eql(u8, args[1], "init")) {
        const name = if (args.len == 3) args[2] else "my_package";
        try scaffold(a, init.io, .cwd(), name);
        try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(a, "Created {s}/fola.gemspec\n", .{name}));
    } else if (std.mem.eql(u8, args[1], "install") or std.mem.eql(u8, args[1], "update")) {
        var installer: Installer = .{ .a = a, .io = init.io, .store = init.environ_map.get("FOLAGEM_PATH"), .registry = registry, .update = std.mem.eql(u8, args[1], "update") };
        defer installer.deinit();
        try installer.install(.cwd(), if (args.len == 3) args[2] else null);
        try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(a, "Installed {d} package(s) in .folagem/packages\n", .{installer.packages.items.len}));
    } else return error.InvalidUsage;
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
}

test "init creates a valid scaffold and refuses to overwrite" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try scaffold(std.testing.allocator, io, tmp.dir, "hello");
    var dir = try tmp.dir.openDir(io, "hello", .{});
    defer dir.close(io);
    const spec = try readSpec(std.testing.allocator, io, dir);
    defer spec.deinit();
    try std.testing.expectEqualStrings("hello", spec.value.name);
    _ = try dir.statFile(io, "lib/hello.fola", .{});
    _ = try dir.statFile(io, "test/smoke.fola", .{});
    try std.testing.expectError(error.PathAlreadyExists, scaffold(std.testing.allocator, io, tmp.dir, "hello"));
}

fn fixtureSpec(dir: Dir, name: []const u8, dependencies: []const u8) !void {
    const a = std.testing.allocator;
    const data = try std.fmt.allocPrint(a, "{{\"format_version\":1,\"name\":\"{s}\",\"version\":\"0.1.0\",\"summary\":\"Test package\",\"dependencies\":{s}}}", .{ name, dependencies });
    defer a.free(data);
    try dir.writeFile(std.testing.io, .{ .sub_path = "fola.gemspec", .data = data });
}

test "install resolves local transitive dependencies and named installs are repeatable" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "app", "alpha", "beta", "unused" }) |name| try scaffold(a, io, tmp.dir, name);
    var app = try tmp.dir.openDir(io, "app", .{});
    defer app.close(io);
    var alpha = try tmp.dir.openDir(io, "alpha", .{});
    defer alpha.close(io);
    try fixtureSpec(app, "app", "[{\"name\":\"alpha\",\"version\":\"0.1.0\",\"path\":\"../alpha\"},{\"name\":\"unused\",\"version\":\"0.1.0\",\"path\":\"../unused\"}]");
    try fixtureSpec(alpha, "alpha", "[{\"name\":\"beta\",\"version\":\"0.1.0\",\"path\":\"../beta\"}]");
    for (0..2) |_| {
        var installer: Installer = .{ .a = a, .io = io, .store = null };
        defer installer.deinit();
        try installer.install(app, "alpha");
        try std.testing.expectEqual(@as(usize, 2), installer.packages.items.len);
        _ = try app.statFile(io, ".folagem/packages/alpha-0.1.0/lib/alpha.fola", .{});
        _ = try app.statFile(io, ".folagem/packages/beta-0.1.0/lib/beta.fola", .{});
        try std.testing.expectError(error.FileNotFound, app.statFile(io, ".folagem/packages/unused-0.1.0", .{}));
        try std.testing.expectError(error.FileNotFound, app.statFile(io, ".folagem/packages/.installing", .{}));
    }
    var installer: Installer = .{ .a = a, .io = io, .store = null };
    defer installer.deinit();
    try installer.install(app, null);
    _ = try app.statFile(io, ".folagem/packages/unused-0.1.0/lib/unused.fola", .{});
}

test "install rejects missing packages, identity mismatches, cycles and conflicts before publishing" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "app", "alpha", "beta" }) |name| try scaffold(a, io, tmp.dir, name);
    var app = try tmp.dir.openDir(io, "app", .{});
    defer app.close(io);
    var alpha = try tmp.dir.openDir(io, "alpha", .{});
    defer alpha.close(io);
    const cases = .{
        .{ "[{\"name\":\"alpha\",\"version\":\"0.1.0\",\"path\":\"../missing\"}]", "[]", error.FileNotFound },
        .{ "[{\"name\":\"alpha\",\"version\":\"2.0.0\",\"path\":\"../alpha\"}]", "[]", error.PackageIdentityMismatch },
        .{ "[{\"name\":\"alpha\",\"version\":\"0.1.0\",\"path\":\"../alpha\"}]", "[{\"name\":\"alpha\",\"version\":\"0.1.0\",\"path\":\".\"}]", error.DependencyCycle },
        .{ "[{\"name\":\"alpha\",\"version\":\"0.1.0\",\"path\":\"../alpha\"},{\"name\":\"beta\",\"version\":\"2.0.0\",\"path\":\"../beta\"}]", "[{\"name\":\"beta\",\"version\":\"0.1.0\",\"path\":\"../beta\"}]", error.DependencyConflict },
        .{ "[{\"name\":\"alpha\",\"version\":\"0.1.0\"}]", "[]", error.PackageStoreNotConfigured },
    };
    inline for (cases) |case| {
        try fixtureSpec(app, "app", case[0]);
        try fixtureSpec(alpha, "alpha", case[1]);
        var installer: Installer = .{ .a = a, .io = io, .store = null };
        defer installer.deinit();
        try std.testing.expectError(case[2], installer.install(app, null));
        try std.testing.expectError(error.FileNotFound, app.statFile(io, ".folagem", .{}));
    }
    var installer: Installer = .{ .a = a, .io = io, .store = null };
    defer installer.deinit();
    try std.testing.expectError(error.PackageStoreNotConfigured, installer.install(app, "unknown"));
}

test "install reads a local store and cleans staging after an invalid payload" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try scaffold(a, io, tmp.dir, "app");
    try tmp.dir.createDirPath(io, "store/alpha");
    var store = try tmp.dir.openDir(io, "store/alpha", .{});
    defer store.close(io);
    try scaffold(a, io, store, "alpha");
    try store.rename("alpha", store, "0.1.0", io);
    var app = try tmp.dir.openDir(io, "app", .{});
    defer app.close(io);
    try fixtureSpec(app, "app", "[{\"name\":\"alpha\",\"version\":\"0.1.0\"}]");
    const store_path = try tmp.dir.realPathFileAlloc(io, "store", a);
    defer a.free(store_path);
    {
        var installer: Installer = .{ .a = a, .io = io, .store = store_path };
        defer installer.deinit();
        try installer.install(app, null);
        _ = try app.statFile(io, ".folagem/packages/alpha-0.1.0/lib/alpha.fola", .{});
    }
    {
        // A named package can be installed outside a project manifest too.
        var installer: Installer = .{ .a = a, .io = io, .store = store_path };
        defer installer.deinit();
        try installer.install(tmp.dir, "alpha");
        _ = try tmp.dir.statFile(io, ".folagem/packages/alpha-0.1.0/lib/alpha.fola", .{});
    }
    try app.deleteTree(io, ".folagem");
    try store.deleteTree(io, "0.1.0/lib");
    var installer: Installer = .{ .a = a, .io = io, .store = store_path };
    defer installer.deinit();
    try std.testing.expectError(error.FileNotFound, installer.install(app, null));
    try std.testing.expectError(error.FileNotFound, app.statFile(io, ".folagem/packages/alpha-0.1.0", .{}));
    try std.testing.expectError(error.FileNotFound, app.statFile(io, ".folagem/packages/.installing", .{}));
}

test {
    _ = constraints;
    _ = @import("folagem_registry.zig");
}

fn versionFixture(parent: Dir, name: []const u8, version: []const u8, dependencies: []const Dependency) !void {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const path = try std.fmt.allocPrint(a, "store/{s}/{s}/lib", .{ name, version });
    defer a.free(path);
    try parent.createDirPath(io, path);
    var dir = try parent.openDir(io, std.fs.path.dirname(path).?, .{});
    defer dir.close(io);
    const bytes = try std.json.Stringify.valueAlloc(a, Spec{ .format_version = 1, .name = name, .version = version, .summary = "Fixture", .dependencies = dependencies }, .{});
    defer a.free(bytes);
    try dir.writeFile(io, .{ .sub_path = "fola.gemspec", .data = bytes });
}

test "solver rolls back a diamond conflict and preserves locked versions until update" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try scaffold(a, io, tmp.dir, "app");
    var app = try tmp.dir.openDir(io, "app", .{});
    defer app.close(io);
    try fixtureSpec(app, "app", "[{\"name\":\"alpha\",\"version\":\">= 1\"},{\"name\":\"beta\",\"version\":\"1\"}]");
    try versionFixture(tmp.dir, "alpha", "2.0.0", &.{.{ .name = "shared", .version = ">= 2" }});
    try versionFixture(tmp.dir, "alpha", "1.0.0", &.{.{ .name = "shared", .version = "~> 1.0" }});
    try versionFixture(tmp.dir, "beta", "1.0.0", &.{.{ .name = "shared", .version = "< 2" }});
    try versionFixture(tmp.dir, "shared", "2.0.0", &.{});
    try versionFixture(tmp.dir, "shared", "1.0.0", &.{});
    const store = try tmp.dir.realPathFileAlloc(io, "store", a);
    defer a.free(store);
    {
        var installer: Installer = .{ .a = a, .io = io, .store = store };
        defer installer.deinit();
        try installer.install(app, null);
        try std.testing.expectEqual(@as(usize, 3), installer.packages.items.len);
        for (installer.packages.items) |pkg| try std.testing.expectEqualStrings("1.0.0", pkg.spec.value.version);
    }
    const before = try app.readFileAlloc(io, "fola.lock", a, .limited(1024 * 1024));
    defer a.free(before);
    try versionFixture(tmp.dir, "shared", "1.1.0", &.{});
    {
        var installer: Installer = .{ .a = a, .io = io, .store = store };
        defer installer.deinit();
        try installer.install(app, null);
        const after = try app.readFileAlloc(io, "fola.lock", a, .limited(1024 * 1024));
        defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
    {
        var installer: Installer = .{ .a = a, .io = io, .store = store, .update = true };
        defer installer.deinit();
        try installer.install(app, null);
        for (installer.packages.items) |pkg| {
            if (std.mem.eql(u8, pkg.spec.value.name, "shared")) try std.testing.expectEqualStrings("1.1.0", pkg.spec.value.version);
        }
    }
}
