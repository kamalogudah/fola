//! Pure path manipulation and thin filesystem wrappers backing the `File`
//! builtin class.
//!
//! The path helpers (`basename`, `dirname`, `extname`, `join`,
//! `expandPath`, ...) follow Ruby's POSIX semantics and never touch the
//! filesystem, so they are unit-tested directly from this file (mirrors
//! `array.zig`/`hash.zig`/`string.zig`'s split between pure operations here
//! and dispatch in `eval.zig`). The filesystem wrappers take an explicit
//! `std.Io` and resolve relative paths against the process's current
//! working directory.

const std = @import("std");
const wasi = @import("wasi.zig");

const Io = std.Io;
const Dir = std.Io.Dir;

/// `File::SEPARATOR`: the path component separator.
pub const separator = "/";
/// `File::PATH_SEPARATOR`: the separator between entries of `PATH`-style lists.
pub const path_separator = ":";

/// The `std.Io` to fall back to when the host (e.g. a test) hasn't handed
/// the evaluator one: the evaluator is single-threaded, so the global
/// single-threaded instance is sufficient.
pub fn defaultIo() Io {
    return Io.Threaded.global_single_threaded.io();
}

//------------------------------------------------------------------------------
// Path helpers
//------------------------------------------------------------------------------

/// `File.absolute_path?`: whether `path` starts at the root.
pub fn isAbsolute(path: []const u8) bool {
    return path.len > 0 and path[0] == '/';
}

/// `path` with trailing separators removed, keeping a lone root `/`.
fn trimTrailingSeparators(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') end -= 1;
    return path[0..end];
}

/// `File.basename(path, suffix = nil)`: the last path component. A `suffix`
/// of `".*"` strips any extension; any other suffix is stripped only when
/// the component ends with it and isn't equal to it.
pub fn basename(path: []const u8, suffix: ?[]const u8) []const u8 {
    if (path.len == 0) return path;
    const trimmed = trimTrailingSeparators(path);
    if (std.mem.eql(u8, trimmed, "/")) return trimmed;
    const start = if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |i| i + 1 else 0;
    const base = trimmed[start..];
    const s = suffix orelse return base;
    if (std.mem.eql(u8, s, ".*")) {
        const ext = extname(base);
        return base[0 .. base.len - ext.len];
    }
    if (base.len > s.len and std.mem.endsWith(u8, base, s)) return base[0 .. base.len - s.len];
    return base;
}

/// `File.dirname(path)`: everything before the last path component, `"."`
/// when there is none, and `"/"` for paths directly under the root.
pub fn dirname(path: []const u8) []const u8 {
    const trimmed = trimTrailingSeparators(path);
    const last = std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse return ".";
    var end = last;
    while (end > 0 and trimmed[end - 1] == '/') end -= 1;
    if (end == 0) return "/";
    return trimmed[0..end];
}

/// `File.extname(path)`: the last component's extension including its dot,
/// or `""` when it has none. A leading dot (a dotfile like `.bashrc`) does
/// not start an extension.
pub fn extname(path: []const u8) []const u8 {
    const base = basename(path, null);
    var start: usize = 0;
    while (start < base.len and base[start] == '.') start += 1;
    const dot = std.mem.lastIndexOfScalar(u8, base[start..], '.') orelse return "";
    return base[start + dot ..];
}

/// `File.join(*parts)`: joins with `/`, collapsing separators duplicated at
/// the boundary between two parts (`"a/"` + `"/b"` -> `"a/b"`).
pub fn join(allocator: std.mem.Allocator, parts: []const []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (parts, 0..) |part, i| {
        var piece = part;
        if (i > 0) {
            const ends_with_sep = out.items.len > 0 and out.items[out.items.len - 1] == '/';
            if (ends_with_sep) {
                while (piece.len > 0 and piece[0] == '/') piece = piece[1..];
            } else if (piece.len == 0 or piece[0] != '/') {
                try out.append(allocator, '/');
            }
        }
        try out.appendSlice(allocator, piece);
    }
    return out.toOwnedSlice(allocator);
}

/// Resolve `.` and `..` components of an absolute path lexically (without
/// consulting the filesystem) and collapse repeated separators.
pub fn normalize(allocator: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    std.debug.assert(isAbsolute(path));
    var components: std.ArrayList([]const u8) = .empty;
    defer components.deinit(allocator);
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |component| {
        if (std.mem.eql(u8, component, ".")) continue;
        if (std.mem.eql(u8, component, "..")) {
            _ = components.pop();
            continue;
        }
        try components.append(allocator, component);
    }
    if (components.items.len == 0) return allocator.dupe(u8, "/");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (components.items) |component| {
        try out.append(allocator, '/');
        try out.appendSlice(allocator, component);
    }
    return out.toOwnedSlice(allocator);
}

/// Build a path from its components, prefixed with `/` when `absolute`;
/// no components at all is `"/"` or `"."`.
fn fromComponents(allocator: std.mem.Allocator, absolute: bool, components: []const []const u8) error{OutOfMemory}![]const u8 {
    if (components.len == 0) return allocator.dupe(u8, if (absolute) "/" else ".");
    const joined = try std.mem.join(allocator, "/", components);
    if (!absolute) return joined;
    defer allocator.free(joined);
    return std.mem.concat(allocator, u8, &.{ "/", joined });
}

/// `Pathname#cleanpath`: resolve `.` and `..` lexically and collapse
/// repeated separators. Leading `..` components of a relative path are
/// kept, and `..` at the root stays at the root.
pub fn cleanPath(allocator: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    var components: std.ArrayList([]const u8) = .empty;
    defer components.deinit(allocator);
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |component| {
        if (std.mem.eql(u8, component, ".")) continue;
        if (std.mem.eql(u8, component, "..")) {
            const top = components.getLastOrNull();
            if (top != null and !std.mem.eql(u8, top.?, "..")) {
                _ = components.pop();
                continue;
            }
            if (isAbsolute(path)) continue;
        }
        try components.append(allocator, component);
    }
    return fromComponents(allocator, isAbsolute(path), components.items);
}

/// `Pathname#+`: `other` appended to `base`, where an absolute `other`
/// replaces `base`, and each leading `..` of `other` cancels a trailing
/// component of `base` (`"a/b" + "../c"` is `"a/c"`). Other `.`/`..`
/// components are left as written.
pub fn plus(allocator: std.mem.Allocator, base: []const u8, other: []const u8) error{OutOfMemory}![]const u8 {
    if (isAbsolute(other)) return allocator.dupe(u8, other);
    var base_parts: std.ArrayList([]const u8) = .empty;
    defer base_parts.deinit(allocator);
    var base_it = std.mem.tokenizeScalar(u8, base, '/');
    while (base_it.next()) |component| try base_parts.append(allocator, component);
    var other_parts: std.ArrayList([]const u8) = .empty;
    defer other_parts.deinit(allocator);
    var other_it = std.mem.tokenizeScalar(u8, other, '/');
    while (other_it.next()) |component| try other_parts.append(allocator, component);

    var skip: usize = 0;
    while (true) {
        while (skip < other_parts.items.len and std.mem.eql(u8, other_parts.items[skip], ".")) skip += 1;
        const last = base_parts.getLastOrNull() orelse break;
        if (std.mem.eql(u8, last, ".")) {
            _ = base_parts.pop();
            continue;
        }
        if (std.mem.eql(u8, last, "..") or skip == other_parts.items.len or !std.mem.eql(u8, other_parts.items[skip], "..")) break;
        _ = base_parts.pop();
        skip += 1;
    }
    // `..` can't climb above the root.
    if (base_parts.items.len == 0 and isAbsolute(base)) {
        while (skip < other_parts.items.len and std.mem.eql(u8, other_parts.items[skip], "..")) skip += 1;
    }
    try base_parts.appendSlice(allocator, other_parts.items[skip..]);
    return fromComponents(allocator, isAbsolute(base), base_parts.items);
}

/// `expandPath` failed: a `~` path with no home directory known.
pub const ExpandError = error{ OutOfMemory, NoHomeDirectory };

/// `File.expand_path(path, dir = nil)`: an absolute, normalized form of
/// `path`. A leading `~` expands to `home`; a relative path is resolved
/// against `dir` (itself expanded), or `cwd` when `dir` is `null`.
pub fn expandPath(allocator: std.mem.Allocator, path: []const u8, dir: ?[]const u8, cwd: []const u8, home: ?[]const u8) ExpandError![]const u8 {
    if (path.len > 0 and path[0] == '~' and (path.len == 1 or path[1] == '/')) {
        const h = home orelse return error.NoHomeDirectory;
        const joined = try join(allocator, &.{ h, path[1..] });
        defer allocator.free(joined);
        return expandPath(allocator, joined, null, cwd, null);
    }
    if (isAbsolute(path)) return normalize(allocator, path);
    const base = if (dir) |d| try expandPath(allocator, d, null, cwd, home) else try allocator.dupe(u8, cwd);
    defer allocator.free(base);
    const joined = try join(allocator, &.{ base, path });
    defer allocator.free(joined);
    return normalize(allocator, joined);
}

/// `File.absolute_path(path, dir = nil)`: like `expandPath`, but a leading
/// `~` is an ordinary path component rather than the home directory.
pub fn absolutePath(allocator: std.mem.Allocator, path: []const u8, dir: ?[]const u8, cwd: []const u8) error{OutOfMemory}![]const u8 {
    if (isAbsolute(path)) return normalize(allocator, path);
    const base = if (dir) |d| try absolutePath(allocator, d, null, cwd) else try allocator.dupe(u8, cwd);
    defer allocator.free(base);
    const joined = try join(allocator, &.{ base, path });
    defer allocator.free(joined);
    return normalize(allocator, joined);
}

//------------------------------------------------------------------------------
// Open modes
//------------------------------------------------------------------------------

/// A parsed Ruby open-mode string (`"r"`, `"w+"`, `"ab"`, ...).
pub const OpenMode = struct {
    read: bool,
    write: bool,
    /// Every write goes to the end of the file.
    append: bool,
    /// Create the file if it doesn't exist.
    create: bool,
    /// Truncate an existing file to zero length on open.
    truncate: bool,
};

/// Parse a Ruby open-mode string. The binary/text flags (`b`/`t`) are
/// accepted and ignored: the runtime makes no newline or encoding
/// conversions.
pub fn parseMode(mode: []const u8) error{InvalidMode}!OpenMode {
    if (mode.len == 0) return error.InvalidMode;
    var result: OpenMode = switch (mode[0]) {
        'r' => .{ .read = true, .write = false, .append = false, .create = false, .truncate = false },
        'w' => .{ .read = false, .write = true, .append = false, .create = true, .truncate = true },
        'a' => .{ .read = false, .write = true, .append = true, .create = true, .truncate = false },
        else => return error.InvalidMode,
    };
    var seen_plus = false;
    for (mode[1..]) |c| switch (c) {
        '+' => {
            if (seen_plus) return error.InvalidMode;
            seen_plus = true;
            result.read = true;
            result.write = true;
        },
        'b', 't' => {},
        else => return error.InvalidMode,
    };
    return result;
}

//------------------------------------------------------------------------------
// Errors
//------------------------------------------------------------------------------

/// The Ruby exception an I/O failure surfaces as.
pub const Errno = struct {
    class_name: []const u8,
    message: []const u8,
};

/// The Ruby `Errno::*` exception class and message for a filesystem error;
/// errors without a specific `Errno` class map to `IOError`.
pub fn errnoFor(err: anyerror) Errno {
    return switch (err) {
        error.FileNotFound => .{ .class_name = "Errno::ENOENT", .message = "No such file or directory" },
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => .{ .class_name = "Errno::EACCES", .message = "Permission denied" },
        error.PathAlreadyExists => .{ .class_name = "Errno::EEXIST", .message = "File exists" },
        error.IsDir => .{ .class_name = "Errno::EISDIR", .message = "Is a directory" },
        error.NotDir => .{ .class_name = "Errno::ENOTDIR", .message = "Not a directory" },
        error.DirNotEmpty => .{ .class_name = "Errno::ENOTEMPTY", .message = "Directory not empty" },
        error.NotLink => .{ .class_name = "Errno::EINVAL", .message = "Invalid argument" },
        error.NameTooLong => .{ .class_name = "Errno::ENAMETOOLONG", .message = "File name too long" },
        error.SymLinkLoop => .{ .class_name = "Errno::ELOOP", .message = "Too many levels of symbolic links" },
        error.NoSpaceLeft => .{ .class_name = "Errno::ENOSPC", .message = "No space left on device" },
        else => .{ .class_name = "IOError", .message = @errorName(err) },
    };
}

//------------------------------------------------------------------------------
// Filesystem wrappers
//------------------------------------------------------------------------------

/// What `stat`/`lstat` report about a file (`File::Stat`).
pub const Stat = Io.File.Stat;
/// A file's type: regular file, directory, symlink, and so on.
pub const Kind = Io.File.Kind;

/// Whole seconds since the Unix epoch (floored), the resolution the
/// runtime reports `mtime`/`atime`/`ctime` at until a `Time` class exists.
pub fn epochSeconds(ts: Io.Timestamp) i64 {
    return @intCast(@divFloor(ts.nanoseconds, std.time.ns_per_s));
}

/// `File.stat`: information about `path`, following symlinks.
pub fn stat(io: Io, path: []const u8) !Stat {
    const at = wasi.resolve(path);
    return at.dir.statFile(io, at.path, .{});
}

/// Like `stat`, but reports on a symlink itself rather than its target.
pub fn lstat(io: Io, path: []const u8) !Stat {
    const at = wasi.resolve(path);
    return at.dir.statFile(io, at.path, .{ .follow_symlinks = false });
}

/// The kind of file at `path`, or `null` when nothing is there.
pub fn kindOf(io: Io, path: []const u8, follow_symlinks: bool) ?Kind {
    const at = wasi.resolve(path);
    const s = at.dir.statFile(io, at.path, .{ .follow_symlinks = follow_symlinks }) catch return null;
    return s.kind;
}

/// A permission `accessible` checks for.
pub const Access = enum { read, write, execute };

/// `File.readable?`/`writable?`/`executable?`: whether this process may access
/// `path` in `mode`. False for missing files and on any error.
pub fn accessible(io: Io, path: []const u8, mode: Access) bool {
    const at = wasi.resolve(path);
    at.dir.access(io, at.path, switch (mode) {
        .read => .{ .read = true },
        .write => .{ .write = true },
        .execute => .{ .execute = true },
    }) catch return false;
    return true;
}

/// Ruby's `File.ftype` name for a file kind.
pub fn ftypeName(kind: Kind) []const u8 {
    return switch (kind) {
        .file => "file",
        .directory => "directory",
        .sym_link => "link",
        .character_device => "characterSpecial",
        .block_device => "blockSpecial",
        .named_pipe => "fifo",
        .unix_domain_socket => "socket",
        else => "unknown",
    };
}

/// Ruby's `File::Stat#mode`: the permission bits plus the POSIX file-type
/// bits (`0o100644` for a regular file, `0o040755` for a directory, ...).
pub fn modeBits(s: Stat) u32 {
    const type_bits: u32 = switch (s.kind) {
        .file => 0o100000,
        .directory => 0o040000,
        .sym_link => 0o120000,
        .character_device => 0o020000,
        .block_device => 0o060000,
        .named_pipe => 0o010000,
        .unix_domain_socket => 0o140000,
        else => 0,
    };
    return type_bits | @as(u32, @intCast(s.permissions.toMode() & 0o7777));
}

/// `File.read`: the whole contents of `path`, caller-owned.
pub fn readFile(io: Io, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const at = wasi.resolve(path);
    return at.dir.readFileAlloc(io, at.path, allocator, .unlimited);
}

/// Write (or, with `append`, add to the end of) `path`, creating it if
/// needed. Returns the number of bytes written.
pub fn writeFile(io: Io, path: []const u8, data: []const u8, append: bool) !usize {
    const at = wasi.resolve(path);
    const file = try at.dir.createFile(io, at.path, .{ .truncate = !append });
    defer file.close(io);
    const offset = if (append) try file.length(io) else 0;
    try file.writePositionalAll(io, data, offset);
    return data.len;
}

/// `File.rename`: move `old_path` to `new_path`, replacing any file there.
pub fn rename(io: Io, old_path: []const u8, new_path: []const u8) !void {
    const from = wasi.resolve(old_path);
    const to = wasi.resolve(new_path);
    return from.dir.rename(from.path, to.dir, to.path, io);
}

/// `File.delete`/`unlink`: remove a file (not a directory).
pub fn delete(io: Io, path: []const u8) !void {
    const at = wasi.resolve(path);
    return at.dir.deleteFile(io, at.path);
}

/// `File.truncate`: cut or extend `path` to exactly `length` bytes.
pub fn truncate(io: Io, path: []const u8, length: u64) !void {
    const at = wasi.resolve(path);
    const file = try at.dir.openFile(io, at.path, .{ .mode = .write_only });
    defer file.close(io);
    try file.setLength(io, length);
}

/// `File.chmod`: set the permission bits of `path` to `mode`.
pub fn chmod(io: Io, path: []const u8, mode: u32) !void {
    const at = wasi.resolve(path);
    return at.dir.setFilePermissions(io, at.path, .fromMode(@intCast(mode)), .{});
}

/// `null` leaves the owner (or group) unchanged, like Ruby's `nil`/`-1`.
/// Goes through an opened handle (`fchown`) because `Dir.setFileOwner`
/// doesn't compile in Zig 0.16: its declared error set is narrower than the
/// one its vtable call returns.
pub fn chown(io: Io, path: []const u8, owner: ?u32, group: ?u32) !void {
    const at = wasi.resolve(path);
    const file = try at.dir.openFile(io, at.path, .{});
    defer file.close(io);
    try file.setOwner(io, owner, group);
}

/// `File.symlink`: create `link_path` as a symbolic link to `target`.
pub fn symlink(io: Io, target: []const u8, link_path: []const u8) !void {
    const at = wasi.resolve(link_path);
    return at.dir.symLink(io, target, at.path, .{});
}

/// `File.link`: create `new_path` as a hard link to `old_path`.
pub fn link(io: Io, old_path: []const u8, new_path: []const u8) !void {
    const from = wasi.resolve(old_path);
    const to = wasi.resolve(new_path);
    return from.dir.hardLink(from.path, to.dir, to.path, io, .{});
}

/// `File.readlink`: the target a symlink points to, caller-owned.
pub fn readLink(io: Io, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const at = wasi.resolve(path);
    const n = try at.dir.readLink(io, at.path, &buffer);
    return allocator.dupe(u8, buffer[0..n]);
}

/// `File.realpath`: the absolute path of `path` with every symlink resolved;
/// fails if it doesn't exist. Caller-owned.
pub fn realPath(io: Io, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (wasi.is_wasi) {
        // No `realpath` in WASI: check the path exists, then normalize it.
        _ = try stat(io, path);
        return wasi.absolutePath(allocator, path);
    }
    const at = wasi.resolve(path);
    return at.dir.realPathFileAlloc(io, at.path, allocator);
}

/// `Dir.pwd`: the current working directory, caller-owned.
pub fn currentPath(io: Io, allocator: std.mem.Allocator) ![]u8 {
    if (wasi.is_wasi) return allocator.dupe(u8, wasi.currentPath());
    return std.process.currentPathAlloc(io, allocator);
}

/// Open `path` according to `mode`, creating/truncating as it specifies.
pub fn open(io: Io, path: []const u8, mode: OpenMode) !Io.File {
    const at = wasi.resolve(path);
    if (mode.create) {
        return at.dir.createFile(io, at.path, .{ .read = mode.read, .truncate = mode.truncate });
    }
    return at.dir.openFile(io, at.path, .{ .mode = if (mode.write) .read_write else .read_only, .allow_directory = false });
}

/// Rebuild an `Io.File` from the raw handle a runtime `File` object stores.
pub fn fromHandle(handle: i64) Io.File {
    return .{ .handle = @intCast(handle), .flags = .{ .nonblocking = false } };
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "basename: last component, trailing slashes, and suffixes" {
    try testing.expectEqualStrings("c.rb", basename("/a/b/c.rb", null));
    try testing.expectEqualStrings("c", basename("/a/b/c.rb", ".rb"));
    try testing.expectEqualStrings("c", basename("/a/b/c.rb", ".*"));
    try testing.expectEqualStrings("c.rb", basename("c.rb", ".py"));
    try testing.expectEqualStrings(".rb", basename(".rb", ".rb"));
    try testing.expectEqualStrings("b", basename("a/b/", null));
    try testing.expectEqualStrings("/", basename("/", null));
    try testing.expectEqualStrings("/", basename("///", null));
    try testing.expectEqualStrings("", basename("", null));
}

test "dirname: parent path, root, and bare names" {
    try testing.expectEqualStrings("/a/b", dirname("/a/b/c.rb"));
    try testing.expectEqualStrings("a", dirname("a/b/"));
    try testing.expectEqualStrings("/", dirname("/a"));
    try testing.expectEqualStrings("/", dirname("/"));
    try testing.expectEqualStrings(".", dirname("file.txt"));
    try testing.expectEqualStrings(".", dirname(""));
    try testing.expectEqualStrings("a", dirname("a//b"));
}

test "extname: last extension, dotfiles, and directories with dots" {
    try testing.expectEqualStrings(".rb", extname("a/b/c.rb"));
    try testing.expectEqualStrings(".gz", extname("archive.tar.gz"));
    try testing.expectEqualStrings("", extname(".bashrc"));
    try testing.expectEqualStrings(".sh", extname(".profile.sh"));
    try testing.expectEqualStrings("", extname("dir.d/file"));
    try testing.expectEqualStrings("", extname("noext"));
}

test "join: separators are inserted once between parts" {
    const a = testing.allocator;
    const cases = [_]struct { parts: []const []const u8, want: []const u8 }{
        .{ .parts = &.{ "a", "b", "c" }, .want = "a/b/c" },
        .{ .parts = &.{ "a/", "/b" }, .want = "a/b" },
        .{ .parts = &.{ "/usr", "bin" }, .want = "/usr/bin" },
        .{ .parts = &.{"only"}, .want = "only" },
        .{ .parts = &.{}, .want = "" },
    };
    for (cases) |case| {
        const got = try join(a, case.parts);
        defer a.free(got);
        try testing.expectEqualStrings(case.want, got);
    }
}

test "expandPath: relative, dir-relative, absolute, and home paths" {
    const a = testing.allocator;
    const cases = [_]struct { path: []const u8, dir: ?[]const u8, want: []const u8 }{
        .{ .path = "x.txt", .dir = null, .want = "/work/x.txt" },
        .{ .path = "../x", .dir = null, .want = "/x" },
        .{ .path = "x", .dir = "/tmp", .want = "/tmp/x" },
        .{ .path = "x", .dir = "sub", .want = "/work/sub/x" },
        .{ .path = "/a/./b/../c", .dir = null, .want = "/a/c" },
        .{ .path = "~/notes", .dir = null, .want = "/home/me/notes" },
        .{ .path = "~", .dir = null, .want = "/home/me" },
        .{ .path = "/..", .dir = null, .want = "/" },
    };
    for (cases) |case| {
        const got = try expandPath(a, case.path, case.dir, "/work", "/home/me");
        defer a.free(got);
        try testing.expectEqualStrings(case.want, got);
    }
    try testing.expectError(error.NoHomeDirectory, expandPath(a, "~", null, "/work", null));
}

test "absolutePath: resolves like expandPath but leaves ~ literal" {
    const a = testing.allocator;
    const tilde = try absolutePath(a, "~/x", null, "/work");
    defer a.free(tilde);
    try testing.expectEqualStrings("/work/~/x", tilde);
    const rel = try absolutePath(a, "../y", "/a/b", "/work");
    defer a.free(rel);
    try testing.expectEqualStrings("/a/y", rel);
}

test "cleanPath: lexical . and .. resolution" {
    const a = testing.allocator;
    const cases = [_]struct { path: []const u8, want: []const u8 }{
        .{ .path = "a/./b/../c", .want = "a/c" },
        .{ .path = "a//b/", .want = "a/b" },
        .{ .path = "../a/..", .want = ".." },
        .{ .path = "a/..", .want = "." },
        .{ .path = "/../x", .want = "/x" },
        .{ .path = "/", .want = "/" },
        .{ .path = "", .want = "." },
    };
    for (cases) |case| {
        const got = try cleanPath(a, case.path);
        defer a.free(got);
        try testing.expectEqualStrings(case.want, got);
    }
}

test "plus: Pathname#+ joins, replaces on absolute, and cancels .." {
    const a = testing.allocator;
    const cases = [_]struct { base: []const u8, other: []const u8, want: []const u8 }{
        .{ .base = "/usr", .other = "bin", .want = "/usr/bin" },
        .{ .base = "/usr", .other = "/etc", .want = "/etc" },
        .{ .base = "a/b", .other = "../c", .want = "a/c" },
        .{ .base = "a", .other = "..", .want = "." },
        .{ .base = "..", .other = "..", .want = "../.." },
        .{ .base = "/", .other = "../x", .want = "/x" },
        .{ .base = ".", .other = "x", .want = "x" },
        .{ .base = "a/", .other = "./b", .want = "a/b" },
        .{ .base = "a", .other = "", .want = "a" },
    };
    for (cases) |case| {
        const got = try plus(a, case.base, case.other);
        defer a.free(got);
        try testing.expectEqualStrings(case.want, got);
    }
}

test "parseMode: read, write, append, plus, and binary flags" {
    const r = try parseMode("r");
    try testing.expect(r.read and !r.write and !r.create);
    const w = try parseMode("wb");
    try testing.expect(!w.read and w.write and w.create and w.truncate);
    const a_plus = try parseMode("a+");
    try testing.expect(a_plus.read and a_plus.write and a_plus.append and !a_plus.truncate);
    const r_plus = try parseMode("r+");
    try testing.expect(r_plus.read and r_plus.write and !r_plus.create);
    try testing.expectError(error.InvalidMode, parseMode("x"));
    try testing.expectError(error.InvalidMode, parseMode("r++"));
    try testing.expectError(error.InvalidMode, parseMode(""));
}

test "errnoFor: maps Zig errors to Ruby Errno classes" {
    try testing.expectEqualStrings("Errno::ENOENT", errnoFor(error.FileNotFound).class_name);
    try testing.expectEqualStrings("Errno::EISDIR", errnoFor(error.IsDir).class_name);
    try testing.expectEqualStrings("IOError", errnoFor(error.Unexpected).class_name);
}

test "filesystem wrappers: write, append, read, stat, rename, truncate, delete" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(dir);
    const path = try join(a, &.{ dir, "t.txt" });
    defer a.free(path);
    const moved = try join(a, &.{ dir, "u.txt" });
    defer a.free(moved);

    try testing.expectEqual(@as(usize, 5), try writeFile(io, path, "hello", false));
    _ = try writeFile(io, path, " world", true);
    const contents = try readFile(io, a, path);
    defer a.free(contents);
    try testing.expectEqualStrings("hello world", contents);

    try testing.expectEqual(@as(u64, 11), (try stat(io, path)).size);
    try testing.expectEqual(Kind.file, kindOf(io, path, true).?);
    try testing.expectEqual(Kind.directory, kindOf(io, dir, true).?);

    try rename(io, path, moved);
    try testing.expect(kindOf(io, path, true) == null);
    try truncate(io, moved, 5);
    try testing.expectEqual(@as(u64, 5), (try stat(io, moved)).size);

    try chmod(io, moved, 0o600);
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try stat(io, moved)).permissions.toMode() & 0o777)));

    try delete(io, moved);
    try testing.expectError(error.FileNotFound, stat(io, moved));
}
