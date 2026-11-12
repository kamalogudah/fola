//! WASI system calls backing the `WASI` builtin module (`require 'wasi'`).
//!
//! On `wasm32-wasi` these go straight to the `wasi_snapshot_preview1`
//! imports the host runtime (wasmtime, wasmer, Node's `node:wasi`, a
//! browser shim) provides. Everywhere else they fall back to the closest
//! host equivalent, so a script using `WASI` also runs under `fola run`:
//! there are no preopened directories, and clocks and randomness come from
//! the OS.
//!
//! File I/O needs nothing here: `WASI::File` is `File`, whose `std.Io`
//! backend already maps `open`/`read`/`write`/`close` onto `path_open`,
//! `fd_read`, `fd_write` and `fd_close` when built for WASI.

const std = @import("std");
const builtin = @import("builtin");

/// Whether this build runs as a WASI module.
pub const is_wasi = builtin.os.tag == .wasi;

const wasi = std.os.wasi;

/// A WASI call failed in a way with no more specific error.
pub const Error = error{ OutOfMemory, Unexpected };

/// A directory the host granted the module (`wasmtime --dir`), as WASI
/// numbers them: file descriptors from 3 up, until one isn't a preopen.
pub const Preopen = struct { fd: i64, path: []const u8 };

/// The host's preopened directories, in descriptor order. Empty outside
/// WASI, where the whole filesystem is reachable.
pub fn preopens(allocator: std.mem.Allocator) Error![]Preopen {
    var list: std.ArrayList(Preopen) = .empty;
    errdefer {
        for (list.items) |p| allocator.free(p.path);
        list.deinit(allocator);
    }
    if (is_wasi) {
        var fd: wasi.fd_t = 3;
        while (true) : (fd += 1) {
            var stat: wasi.prestat_t = undefined;
            if (wasi.fd_prestat_get(fd, &stat) != .SUCCESS) break;
            if (stat.pr_type != .DIR) continue;
            const raw = try allocator.alloc(u8, stat.u.dir.pr_name_len);
            defer allocator.free(raw);
            if (wasi.fd_prestat_dir_name(fd, raw.ptr, raw.len) != .SUCCESS) return error.Unexpected;
            // Some hosts count a trailing NUL in the name's length.
            const path = try allocator.dupe(u8, std.mem.trimEnd(u8, raw, "\x00"));
            errdefer allocator.free(path);
            try list.append(allocator, .{ .fd = fd, .path = path });
        }
    }
    return list.toOwnedSlice(allocator);
}

/// Free a list returned by `preopens`.
pub fn freePreopens(allocator: std.mem.Allocator, list: []Preopen) void {
    for (list) |p| allocator.free(p.path);
    allocator.free(list);
}

/// A path as the filesystem calls take it: a directory handle and a path
/// relative to it.
pub const Resolved = struct { dir: std.Io.Dir, path: []const u8 };

/// Map `path` onto a preopened directory, as wasi-libc does for C programs.
/// WASI has no global filesystem, only the directories the host granted:
///
///   * an absolute path goes to the preopen that is its longest prefix (at
///     a component boundary): `/data/x` -> (`/data`, `x`);
///   * a relative path goes to the working directory's preopen (see
///     `workingPreopen`);
///   * when the working directory is a `.` preopen (`wasmtime --dir .`),
///     that directory is also the root, so an absolute path no other
///     preopen covers lands inside it, keeping `Dir.pwd` (`/`),
///     `File.expand_path` and `File.realpath` consistent with what opens.
///
/// A path no preopen covers is left for the host to refuse
/// (`ENOTCAPABLE`). Everywhere but WASI this is just the working directory.
pub fn resolve(path: []const u8) Resolved {
    const cwd = std.Io.Dir.cwd();
    if (!is_wasi) return .{ .dir = cwd, .path = path };
    const table = preopenTable();
    const working = workingPreopen(table);
    if (!std.fs.path.isAbsolutePosix(path)) {
        return .{ .dir = if (working) |e| .{ .handle = e.fd } else cwd, .path = path };
    }
    var best: ?*const PreopenEntry = null;
    var best_len: usize = 0;
    for (table.entries[0..table.len]) |*e| {
        if (!std.fs.path.isAbsolutePosix(e.name())) continue;
        const prefix = std.mem.trimEnd(u8, e.name(), "/");
        if (!std.mem.startsWith(u8, path, prefix)) continue;
        if (path.len != prefix.len and path[prefix.len] != '/') continue;
        // `/` (an empty prefix) covers every absolute path, but loses to
        // anything longer.
        if (best == null or prefix.len > best_len) {
            best = e;
            best_len = prefix.len;
        }
    }
    if (best == null) {
        if (working) |e| if (!std.fs.path.isAbsolutePosix(e.name())) {
            best = e;
            best_len = 0;
        };
    }
    const e = best orelse return .{ .dir = cwd, .path = path };
    const rest = std.mem.trimStart(u8, path[best_len..], "/");
    return .{ .dir = .{ .handle = e.fd }, .path = if (rest.len == 0) "." else rest };
}

/// The working directory as an absolute path: the name of its preopen when
/// that's absolute (`--dir /work`), else `/` (see `resolve`).
pub fn currentPath() []const u8 {
    if (!is_wasi) return "/";
    const e = workingPreopen(preopenTable()) orelse return "/";
    return if (std.fs.path.isAbsolutePosix(e.name())) e.name() else "/";
}

/// The absolute, normalized form of `path` against `currentPath()`. WASI
/// has no `realpath`; this is lexical, so it doesn't see through symlinks.
pub fn absolutePath(allocator: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]u8 {
    return std.fs.path.resolvePosix(allocator, &.{ currentPath(), path });
}

/// The preopen relative paths resolve against: one named `.` or `./`,
/// else the first (which `std.Io.Dir.cwd()` assumes, as fd 3).
fn workingPreopen(table: *const PreopenTable) ?*const PreopenEntry {
    for (table.entries[0..table.len]) |*e| {
        if (std.mem.eql(u8, e.name(), ".") or std.mem.eql(u8, e.name(), "./")) return e;
    }
    return if (table.len > 0) &table.entries[0] else null;
}

const PreopenEntry = struct {
    fd: wasi.fd_t,
    start: u16,
    len: u16,

    fn name(e: *const PreopenEntry) []const u8 {
        return preopen_names[e.start..][0..e.len];
    }
};

const PreopenTable = struct {
    entries: [32]PreopenEntry = undefined,
    len: usize = 0,
};

var preopen_table: ?PreopenTable = null;
var preopen_names: [4096]u8 = undefined;

/// The preopens, read once (the host fixes them at instantiation) into
/// static storage, so resolving a path never allocates.
fn preopenTable() *const PreopenTable {
    if (preopen_table) |*t| return t;
    var table: PreopenTable = .{};
    var used: usize = 0;
    var fd: wasi.fd_t = 3;
    while (table.len < table.entries.len) : (fd += 1) {
        var stat: wasi.prestat_t = undefined;
        if (wasi.fd_prestat_get(fd, &stat) != .SUCCESS) break;
        if (stat.pr_type != .DIR) continue;
        const len = stat.u.dir.pr_name_len;
        if (len > preopen_names.len - used) break;
        if (wasi.fd_prestat_dir_name(fd, preopen_names[used..].ptr, len) != .SUCCESS) break;
        const trimmed = std.mem.trimEnd(u8, preopen_names[used..][0..len], "\x00");
        table.entries[table.len] = .{ .fd = fd, .start = @intCast(used), .len = @intCast(trimmed.len) };
        table.len += 1;
        used += len;
    }
    preopen_table = table;
    return &preopen_table.?;
}

/// A clock `clockTime` can read.
pub const Clock = enum { realtime, monotonic, process_cputime };

/// Nanoseconds on `clock` (`clock_time_get`).
pub fn clockTime(clock: Clock) Error!i128 {
    if (is_wasi) {
        var ns: wasi.timestamp_t = 0;
        const id: wasi.clockid_t = switch (clock) {
            .realtime => .REALTIME,
            .monotonic => .MONOTONIC,
            .process_cputime => .PROCESS_CPUTIME_ID,
        };
        if (wasi.clock_time_get(id, 1, &ns) != .SUCCESS) return error.Unexpected;
        return ns;
    }
    const id: std.posix.clockid_t = switch (clock) {
        .realtime => .REALTIME,
        .monotonic => .MONOTONIC,
        .process_cputime => .PROCESS_CPUTIME_ID,
    };
    var ts: std.posix.timespec = undefined;
    if (std.posix.errno(std.posix.system.clock_gettime(id, &ts)) != .SUCCESS) return error.Unexpected;
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// Fill `buffer` with cryptographically secure random bytes (`random_get`).
pub fn randomBytes(buffer: []u8) Error!void {
    if (is_wasi) {
        if (wasi.random_get(buffer.ptr, buffer.len) != .SUCCESS) return error.Unexpected;
        return;
    }
    // Darwin has no `getrandom`; `arc4random_buf` can't fail.
    if (comptime builtin.os.tag.isDarwin()) {
        std.c.arc4random_buf(buffer.ptr, buffer.len);
        return;
    }
    var filled: usize = 0;
    while (filled < buffer.len) {
        const rc = std.posix.system.getrandom(buffer[filled..].ptr, buffer.len - filled, 0);
        switch (std.posix.errno(rc)) {
            .SUCCESS => filled += @intCast(rc),
            .INTR => {},
            else => return error.Unexpected,
        }
    }
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

test "WASI preopens are empty off WASI" {
    const list = try preopens(std.testing.allocator);
    defer freePreopens(std.testing.allocator, list);
    if (!is_wasi) try std.testing.expectEqual(@as(usize, 0), list.len);
}

test "WASI clocks advance and the realtime clock is after 2020" {
    const a = try clockTime(.monotonic);
    const b = try clockTime(.monotonic);
    try std.testing.expect(b >= a);
    try std.testing.expect(try clockTime(.realtime) > 1_577_836_800 * std.time.ns_per_s);
}

test "WASI random bytes fill the buffer" {
    var buf: [64]u8 = @splat(0);
    try randomBytes(&buf);
    // 64 zero bytes from a CSPRNG has probability 2^-512.
    try std.testing.expect(!std.mem.allEqual(u8, &buf, 0));
}
