//! Directory listing, glob matching, and tree operations backing the `Dir`,
//! `FileUtils`, and `Tempfile` builtins.
//!
//! The pattern helpers (`fnmatch`, `expandBraces`) are pure and unit-tested
//! directly from this file; the filesystem wrappers take an explicit
//! `std.Io` and resolve relative paths against the process's current
//! working directory, like `file.zig`'s.

const std = @import("std");
const wasi = @import("wasi.zig");
const file = @import("file.zig");

const Io = std.Io;
const Dir = std.Io.Dir;

//------------------------------------------------------------------------------
// Glob patterns
//------------------------------------------------------------------------------

/// How `Dir.glob` and `File.fnmatch` patterns match.
pub const MatchOptions = struct {
    /// Let wildcards match a leading `.` (Ruby's `File::FNM_DOTMATCH`).
    dotmatch: bool = false,
};

/// Whether `name` (a single path component) matches the glob `pattern`:
/// `*` matches any run of characters, `?` any one character, `[abc]`/
/// `[a-z]`/`[!a]`/`[^a]` a character class, and `\` escapes the next
/// character. A leading `.` in `name` must be matched literally unless
/// `options.dotmatch` is set, so `*` skips hidden files as in a shell.
pub fn fnmatch(pattern: []const u8, name: []const u8, options: MatchOptions) bool {
    if (!options.dotmatch and name.len > 0 and name[0] == '.' and (pattern.len == 0 or pattern[0] != '.')) return false;
    return matchFrom(pattern, name);
}

fn matchFrom(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    // Backtracking point for the most recent `*`: where to resume in the
    // pattern, and the next name position that star should absorb.
    var star_p: ?usize = null;
    var star_n: usize = 0;
    while (n < name.len) {
        if (p < pattern.len) {
            switch (pattern[p]) {
                '*' => {
                    star_p = p + 1;
                    star_n = n;
                    p += 1;
                    continue;
                },
                '?' => {
                    p += 1;
                    n += 1;
                    continue;
                },
                '[' => if (matchClass(pattern[p..], name[n])) |class_len| {
                    p += class_len;
                    n += 1;
                    continue;
                },
                '\\' => if (p + 1 < pattern.len and pattern[p + 1] == name[n]) {
                    p += 2;
                    n += 1;
                    continue;
                },
                else => |c| if (c == name[n]) {
                    p += 1;
                    n += 1;
                    continue;
                },
            }
        }
        const sp = star_p orelse return false;
        star_n += 1;
        p = sp;
        n = star_n;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// Match the class starting at `pattern[0] == '['` against `c`. Returns the
/// class's length in the pattern on a match, and `null` on a mismatch or an
/// unterminated class (which then only matches a literal `[`).
fn matchClass(pattern: []const u8, c: u8) ?usize {
    var i: usize = 1;
    const negate = i < pattern.len and (pattern[i] == '!' or pattern[i] == '^');
    if (negate) i += 1;
    var matched = false;
    var first = true;
    while (i < pattern.len and (first or pattern[i] != ']')) : (first = false) {
        var lo = pattern[i];
        if (lo == '\\' and i + 1 < pattern.len) {
            i += 1;
            lo = pattern[i];
        }
        var hi = lo;
        if (i + 2 < pattern.len and pattern[i + 1] == '-' and pattern[i + 2] != ']') {
            hi = pattern[i + 2];
            i += 2;
        }
        if (lo <= c and c <= hi) matched = true;
        i += 1;
    }
    if (i >= pattern.len) return if (c == '[') 1 else null;
    return if (matched != negate) i + 1 else null;
}

fn hasMagic(segment: []const u8) bool {
    return std.mem.indexOfAny(u8, segment, "*?[\\") != null;
}

/// Remove `\` escapes from a segment with no other magic characters.
fn unescape(allocator: std.mem.Allocator, segment: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOfScalar(u8, segment, '\\') == null) return segment;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < segment.len) : (i += 1) {
        if (segment[i] == '\\' and i + 1 < segment.len) i += 1;
        try out.append(allocator, segment[i]);
    }
    return out.toOwnedSlice(allocator);
}

/// Expand `{a,b}` alternatives (nested braces included) into the list of
/// plain glob patterns they stand for, in order. A brace group without a
/// top-level comma or closing brace is kept literally.
pub fn expandBraces(allocator: std.mem.Allocator, pattern: []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try expandBracesInto(allocator, pattern, &out);
    return out.toOwnedSlice(allocator);
}

fn expandBracesInto(allocator: std.mem.Allocator, pattern: []const u8, out: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '\\') {
            i += 1;
            continue;
        }
        if (pattern[i] != '{') continue;
        // Find the matching `}` and the top-level commas inside it.
        var depth: usize = 0;
        var commas: std.ArrayList(usize) = .empty;
        defer commas.deinit(allocator);
        var j = i;
        const close = while (j < pattern.len) : (j += 1) {
            switch (pattern[j]) {
                '\\' => j += 1,
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if (depth == 0) break j;
                },
                ',' => if (depth == 1) try commas.append(allocator, j),
                else => {},
            }
        } else null;
        const end = close orelse break;
        if (commas.items.len == 0) {
            i = end;
            continue;
        }
        const prefix = pattern[0..i];
        const suffix = pattern[end + 1 ..];
        var start = i + 1;
        var k: usize = 0;
        while (k <= commas.items.len) : (k += 1) {
            const stop = if (k < commas.items.len) commas.items[k] else end;
            const alternative = try std.mem.concat(allocator, u8, &.{ prefix, pattern[start..stop], suffix });
            try expandBracesInto(allocator, alternative, out);
            start = stop + 1;
        }
        return;
    }
    try out.append(allocator, pattern);
}

/// `Dir.glob(pattern)`: every existing path matching `pattern`, which may use
/// the `fnmatch` wildcards per component, `{a,b}` alternatives, and `**/`
/// to match any number of nested directories. Results for each brace
/// alternative are sorted; a trailing `/` restricts matches to directories.
pub fn glob(io: Io, allocator: std.mem.Allocator, pattern: []const u8, options: MatchOptions) ![]const []const u8 {
    var results: std.ArrayList([]const u8) = .empty;
    for (try expandBraces(allocator, pattern)) |expanded| {
        const start = results.items.len;
        const dir_only = expanded.len > 1 and expanded[expanded.len - 1] == '/';
        var segments: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, expanded, '/');
        while (it.next()) |segment| try segments.append(allocator, segment);
        const base: []const u8 = if (file.isAbsolute(expanded)) "/" else "";
        if (segments.items.len == 0) {
            if (base.len > 0) try results.append(allocator, base);
            continue;
        }
        var walker: GlobWalker = .{ .io = io, .allocator = allocator, .options = options, .dir_only = dir_only, .results = &results };
        try walker.walk(base, segments.items);
        std.mem.sort([]const u8, results.items[start..], {}, lessThan);
    }
    return results.toOwnedSlice(allocator);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const GlobWalker = struct {
    io: Io,
    allocator: std.mem.Allocator,
    options: MatchOptions,
    dir_only: bool,
    results: *std.ArrayList([]const u8),

    /// Match `segments` against the tree under `base` (`""` for the current
    /// directory), appending each full match to `results`.
    fn walk(self: *GlobWalker, base: []const u8, segments: []const []const u8) !void {
        const segment = segments[0];
        const rest = segments[1..];
        if (std.mem.eql(u8, segment, "**") and rest.len > 0) {
            // `**/` matches zero directories...
            try self.walk(base, rest);
            // ...or recurses into every (non-hidden, non-symlink) subdirectory.
            const names = try self.listDir(base);
            for (names) |entry| {
                if (entry.kind != .directory) continue;
                if (!self.options.dotmatch and entry.name[0] == '.') continue;
                try self.walk(try joinDisplay(self.allocator, base, entry.name), segments);
            }
            return;
        }
        if (!hasMagic(segment)) {
            const path = try joinDisplay(self.allocator, base, try unescape(self.allocator, segment));
            if (rest.len == 0) return self.emit(path);
            if (file.kindOf(self.io, path, true) == .directory) try self.walk(path, rest);
            return;
        }
        // A lone `**` (not followed by `/`) is an ordinary `*`.
        const component = if (std.mem.eql(u8, segment, "**")) "*" else segment;
        for (try self.listDir(base)) |entry| {
            if (!fnmatch(component, entry.name, self.options)) continue;
            const path = try joinDisplay(self.allocator, base, entry.name);
            if (rest.len == 0) {
                try self.emit(path);
            } else if (entry.kind == .directory or (entry.kind == .sym_link and file.kindOf(self.io, path, true) == .directory)) {
                try self.walk(path, rest);
            }
        }
    }

    fn emit(self: *GlobWalker, path: []const u8) !void {
        const kind = file.kindOf(self.io, path, false) orelse return;
        if (self.dir_only) {
            const is_dir = kind == .directory or (kind == .sym_link and file.kindOf(self.io, path, true) == .directory);
            if (!is_dir) return;
            return self.results.append(self.allocator, try std.mem.concat(self.allocator, u8, &.{ path, "/" }));
        }
        try self.results.append(self.allocator, path);
    }

    /// The entries of `base`, or none when it can't be listed (a glob skips
    /// unreadable directories rather than failing).
    fn listDir(self: *GlobWalker, base: []const u8) ![]const Entry {
        return list(self.io, self.allocator, if (base.len == 0) "." else base) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => &.{},
        };
    }
};

/// `base/name`, where an empty `base` is the current directory.
fn joinDisplay(allocator: std.mem.Allocator, base: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    if (base.len == 0) return allocator.dupe(u8, name);
    return file.join(allocator, &.{ base, name });
}

//------------------------------------------------------------------------------
// Directory listing
//------------------------------------------------------------------------------

/// A directory entry: its name and type.
pub const Entry = struct {
    name: []const u8,
    kind: file.Kind,
};

/// The entries of the directory at `path` in the order the OS returns them,
/// excluding `.` and `..`. Entries whose kind the filesystem doesn't report
/// are `stat`ed (without following symlinks).
pub fn list(io: Io, allocator: std.mem.Allocator, path: []const u8) ![]const Entry {
    const at = wasi.resolve(path);
    var dir = try at.dir.openDir(io, at.path, .{ .iterate = true });
    defer dir.close(io);
    var out: std.ArrayList(Entry) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        var kind = entry.kind;
        if (kind == .unknown) {
            const s = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch null;
            if (s) |st| kind = st.kind;
        }
        try out.append(allocator, .{ .name = try allocator.dupe(u8, entry.name), .kind = kind });
    }
    return out.toOwnedSlice(allocator);
}

/// `Dir.children(path)`: entry names without `.` and `..`.
pub fn children(io: Io, allocator: std.mem.Allocator, path: []const u8) ![]const []const u8 {
    const entries_list = try list(io, allocator, path);
    const names = try allocator.alloc([]const u8, entries_list.len);
    for (entries_list, names) |entry, *name| name.* = entry.name;
    return names;
}

/// `Dir.entries(path)`: entry names, starting with `.` and `..`.
pub fn entries(io: Io, allocator: std.mem.Allocator, path: []const u8) ![]const []const u8 {
    const names = try children(io, allocator, path);
    return std.mem.concat(allocator, []const u8, &.{ &.{ ".", ".." }, names });
}

/// `Dir.empty?`: whether the directory `path` has no entries.
pub fn isEmpty(io: Io, path: []const u8) !bool {
    const at = wasi.resolve(path);
    var dir = try at.dir.openDir(io, at.path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.eql(u8, entry.name, ".") and !std.mem.eql(u8, entry.name, "..")) return false;
    }
    return true;
}

//------------------------------------------------------------------------------
// Directory and tree operations
//------------------------------------------------------------------------------

/// Create a single directory; `mode` defaults to `0o777` (less the umask).
pub fn makeDir(io: Io, path: []const u8, mode: ?u32) !void {
    const permissions: Io.File.Permissions = if (mode) |m| .fromMode(@intCast(m)) else .default_dir;
    const at = wasi.resolve(path);
    return at.dir.createDir(io, at.path, permissions);
}

/// Create `path` and any missing parents; an existing directory is fine.
pub fn makePath(io: Io, path: []const u8) !void {
    const at = wasi.resolve(path);
    return at.dir.createDirPath(io, at.path);
}

/// `Dir.rmdir`: remove an empty directory.
pub fn removeDir(io: Io, path: []const u8) !void {
    const at = wasi.resolve(path);
    return at.dir.deleteDir(io, at.path);
}

/// Remove `path` whether it's a file, a symlink, or a directory tree. A
/// missing `path` is not an error.
pub fn removeTree(io: Io, path: []const u8) !void {
    const at = wasi.resolve(path);
    return at.dir.deleteTree(io, at.path);
}

/// Like `removeTree`, but a missing `path` is `error.FileNotFound`
/// (`FileUtils.rm_r` without `force`).
pub fn removeTreeExisting(io: Io, path: []const u8) !void {
    if (file.kindOf(io, path, false) == null) return error.FileNotFound;
    return removeTree(io, path);
}

/// Rename `source` to `dest`, falling back to copy-then-delete when they're
/// on different filesystems (`FileUtils.mv`).
pub fn move(io: Io, allocator: std.mem.Allocator, source: []const u8, dest: []const u8) !void {
    file.rename(io, source, dest) catch |err| switch (err) {
        error.CrossDevice => {
            try copyTree(io, allocator, source, dest);
            try removeTree(io, source);
        },
        else => return err,
    };
}

/// Create a symlink at `link_path` pointing to `target`; with `force`, an
/// existing file at `link_path` is replaced (`FileUtils.ln_s`/`ln_sf`).
pub fn symlink(io: Io, target: []const u8, link_path: []const u8, force: bool) !void {
    if (force) file.delete(io, link_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    return file.symlink(io, target, link_path);
}

/// `FileUtils.cp`: copy the file `source` to `dest`, replacing it.
pub fn copyFile(io: Io, source: []const u8, dest: []const u8) !void {
    const from = wasi.resolve(source);
    const to = wasi.resolve(dest);
    return from.dir.copyFile(from.path, to.dir, to.path, io, .{});
}

/// Copy `source` to `dest`, recursing into directories (`FileUtils.cp_r`).
pub fn copyTree(io: Io, allocator: std.mem.Allocator, source: []const u8, dest: []const u8) !void {
    if (file.kindOf(io, source, true) != .directory) return copyFile(io, source, dest);
    makeDir(io, dest, null) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    for (try list(io, allocator, source)) |entry| {
        const from = try file.join(allocator, &.{ source, entry.name });
        const to = try file.join(allocator, &.{ dest, entry.name });
        try copyTree(io, allocator, from, to);
    }
}

/// Create `path` if it's missing, otherwise set its access and modification
/// times to now (`FileUtils.touch`).
pub fn touch(io: Io, path: []const u8) !void {
    const at = wasi.resolve(path);
    const handle = try at.dir.createFile(io, at.path, .{ .truncate = false });
    defer handle.close(io);
    try handle.setTimestampsNow(io);
}

/// Change the process's working directory (`Dir.chdir`).
pub fn changeDir(io: Io, path: []const u8) !void {
    const at = wasi.resolve(path);
    var dir = try at.dir.openDir(io, at.path, .{});
    defer dir.close(io);
    try std.process.setCurrentDir(io, dir);
}

/// Whether `a` and `b` have identical contents (`FileUtils.compare_file`).
pub fn sameContents(io: Io, allocator: std.mem.Allocator, a: []const u8, b: []const u8) !bool {
    const left = try file.readFile(io, allocator, a);
    defer allocator.free(left);
    const right = try file.readFile(io, allocator, b);
    defer allocator.free(right);
    return std.mem.eql(u8, left, right);
}

//------------------------------------------------------------------------------
// Temporary files
//------------------------------------------------------------------------------

/// A fresh temporary name, `<prefix><yyyymmdd>-<random><suffix>`, following
/// the shape of Ruby's `Dir::Tmpname` (minus the pid).
pub fn tempName(io: Io, allocator: std.mem.Allocator, prefix: []const u8, suffix: []const u8) error{OutOfMemory}![]const u8 {
    const now = Io.Clock.real.now(io);
    const seconds: u64 = @intCast(@max(0, file.epochSeconds(now)));
    const day = (std.time.epoch.EpochSeconds{ .secs = seconds }).getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    var random_bytes: [4]u8 = undefined;
    io.random(&random_bytes);
    var random_buf: [16]u8 = undefined;
    const random_len = std.fmt.printInt(&random_buf, std.mem.readInt(u32, &random_bytes, .little), 36, .lower, .{});
    return std.fmt.allocPrint(allocator, "{s}{d:0>4}{d:0>2}{d:0>2}-{s}{s}", .{
        prefix,
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        random_buf[0..random_len],
        suffix,
    });
}

/// Create a new, empty, owner-only (`0o600`) file named by `tempName` in
/// `dir`, retrying on the (unlikely) name collision. Returns its path and an
/// open read-write handle.
pub fn createTempFile(io: Io, allocator: std.mem.Allocator, dir: []const u8, prefix: []const u8, suffix: []const u8) !struct { path: []const u8, handle: Io.File } {
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        const path = try file.join(allocator, &.{ dir, try tempName(io, allocator, prefix, suffix) });
        const at = wasi.resolve(path);
        const handle = at.dir.createFile(io, at.path, .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) }) catch |err| switch (err) {
            error.PathAlreadyExists => if (attempts < 16) continue else return err,
            else => return err,
        };
        return .{ .path = path, .handle = handle };
    }
}

/// Create a new owner-only (`0o700`) directory named by `tempName` in `dir`
/// (`Dir.mktmpdir`), retrying on a name collision.
pub fn createTempDir(io: Io, allocator: std.mem.Allocator, dir: []const u8, prefix: []const u8, suffix: []const u8) ![]const u8 {
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        const path = try file.join(allocator, &.{ dir, try tempName(io, allocator, prefix, suffix) });
        makeDir(io, path, 0o700) catch |err| switch (err) {
            error.PathAlreadyExists => if (attempts < 16) continue else return err,
            else => return err,
        };
        return path;
    }
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "fnmatch: wildcards, classes, escapes, and hidden files" {
    try testing.expect(fnmatch("*.rb", "a.rb", .{}));
    try testing.expect(!fnmatch("*.rb", "a.py", .{}));
    try testing.expect(fnmatch("a*b*c", "aXXbYc", .{}));
    try testing.expect(!fnmatch("a*b*c", "aXXbY", .{}));
    try testing.expect(fnmatch("?.txt", "a.txt", .{}));
    try testing.expect(!fnmatch("?.txt", "ab.txt", .{}));
    try testing.expect(fnmatch("[a-c]x", "bx", .{}));
    try testing.expect(!fnmatch("[a-c]x", "dx", .{}));
    try testing.expect(fnmatch("[!a-c]x", "dx", .{}));
    try testing.expect(fnmatch("[^a]x", "bx", .{}));
    try testing.expect(fnmatch("\\*", "*", .{}));
    try testing.expect(!fnmatch("\\*", "a", .{}));
    try testing.expect(fnmatch("*", "", .{}));
    try testing.expect(fnmatch("[x", "[x", .{}));
    // Hidden files need an explicit leading dot, or `dotmatch`.
    try testing.expect(!fnmatch("*", ".hidden", .{}));
    try testing.expect(fnmatch(".*", ".hidden", .{}));
    try testing.expect(fnmatch("*", ".hidden", .{ .dotmatch = true }));
}

test "expandBraces: alternatives, nesting, and literal braces" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const cases = [_]struct { pattern: []const u8, want: []const []const u8 }{
        .{ .pattern = "*.{rb,py}", .want = &.{ "*.rb", "*.py" } },
        .{ .pattern = "{a,b{c,d}}x", .want = &.{ "ax", "bcx", "bdx" } },
        .{ .pattern = "{a}", .want = &.{"{a}"} },
        .{ .pattern = "plain", .want = &.{"plain"} },
        .{ .pattern = "{a,b", .want = &.{"{a,b"} },
        .{ .pattern = "{x,y}{1,2}", .want = &.{ "x1", "x2", "y1", "y2" } },
    };
    for (cases) |case| {
        const got = try expandBraces(arena.allocator(), case.pattern);
        try testing.expectEqual(case.want.len, got.len);
        for (case.want, got) |want, g| try testing.expectEqualStrings(want, g);
    }
}

test "glob, entries, and tree operations on a scratch directory" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    try makePath(io, try file.join(a, &.{ root, "src/deep/er" }));
    _ = try file.writeFile(io, try file.join(a, &.{ root, "a.rb" }), "a", false);
    _ = try file.writeFile(io, try file.join(a, &.{ root, "b.txt" }), "b", false);
    _ = try file.writeFile(io, try file.join(a, &.{ root, ".hidden.rb" }), "h", false);
    _ = try file.writeFile(io, try file.join(a, &.{ root, "src/deep/c.rb" }), "c", false);

    const top = try glob(io, a, try file.join(a, &.{ root, "*.rb" }), .{});
    try testing.expectEqual(@as(usize, 1), top.len);
    try testing.expectEqualStrings(try file.join(a, &.{ root, "a.rb" }), top[0]);

    const all_rb = try glob(io, a, try file.join(a, &.{ root, "**/*.rb" }), .{});
    try testing.expectEqual(@as(usize, 2), all_rb.len);
    try testing.expectEqualStrings(try file.join(a, &.{ root, "src/deep/c.rb" }), all_rb[1]);

    const hidden = try glob(io, a, try file.join(a, &.{ root, "*.rb" }), .{ .dotmatch = true });
    try testing.expectEqual(@as(usize, 2), hidden.len);

    const braces = try glob(io, a, try file.join(a, &.{ root, "{b.txt,missing,a.rb}" }), .{});
    try testing.expectEqual(@as(usize, 2), braces.len);
    try testing.expectEqualStrings(try file.join(a, &.{ root, "b.txt" }), braces[0]);

    const dirs = try glob(io, a, try std.mem.concat(a, u8, &.{ root, "/*/" }), .{});
    try testing.expectEqual(@as(usize, 1), dirs.len);
    try testing.expectEqualStrings(try file.join(a, &.{ root, "src/" }), dirs[0]);

    const names = try entries(io, a, root);
    try testing.expectEqualStrings(".", names[0]);
    try testing.expectEqualStrings("..", names[1]);
    try testing.expectEqual(@as(usize, 6), names.len);

    try copyTree(io, a, try file.join(a, &.{ root, "src" }), try file.join(a, &.{ root, "copy" }));
    try testing.expect(try sameContents(io, a, try file.join(a, &.{ root, "src/deep/c.rb" }), try file.join(a, &.{ root, "copy/deep/c.rb" })));

    const empty_dir = try file.join(a, &.{ root, "src/deep/er" });
    try testing.expect(try isEmpty(io, empty_dir));
    try removeDir(io, empty_dir);
    try testing.expect(file.kindOf(io, empty_dir, true) == null);

    try removeTree(io, try file.join(a, &.{ root, "copy" }));
    try testing.expect(file.kindOf(io, try file.join(a, &.{ root, "copy" }), true) == null);

    const touched = try file.join(a, &.{ root, "touched" });
    try touch(io, touched);
    try touch(io, touched);
    try testing.expectEqual(@as(u64, 0), (try file.stat(io, touched)).size);

    const temp = try createTempFile(io, a, root, "pre", ".sfx");
    temp.handle.close(io);
    try testing.expect(std.mem.startsWith(u8, file.basename(temp.path, null), "pre"));
    try testing.expect(std.mem.endsWith(u8, temp.path, ".sfx"));
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try file.stat(io, temp.path)).permissions.toMode() & 0o777)));
}
