//! Process-level OS calls backing the `Process` and `Signal` builtins: ids,
//! `fork`, `waitpid`, `kill`, signal names, signal dispositions, and
//! decoding a wait status. POSIX only, through libc. Spawning or `exec`ing
//! a program goes through `std.process` in `eval.zig` instead, since it
//! needs the host `std.Io`.
//!
//! WASI has no processes or signals: there, the ids read as those of a
//! lone root process and everything else fails with `error.Unsupported`.

const std = @import("std");
const builtin = @import("builtin");

const c = std.c;

/// Whether the host has POSIX processes and signals (not WASI).
pub const supported = builtin.os.tag != .wasi;

/// `Process.pid`: this process's id (1 on WASI).
pub fn pid() i64 {
    if (!supported) return 1;
    return c.getpid();
}

/// `Process.ppid`: the parent's process id (0 on WASI).
pub fn ppid() i64 {
    if (!supported) return 0;
    return c.getppid();
}

/// `Process.uid`: the real user id (0 on WASI).
pub fn uid() i64 {
    if (!supported) return 0;
    return c.getuid();
}

/// `Process.euid`: the effective user id (0 on WASI).
pub fn euid() i64 {
    if (!supported) return 0;
    return c.geteuid();
}

/// `Process.gid`: the real group id (0 on WASI).
pub fn gid() i64 {
    if (!supported) return 0;
    return c.getgid();
}

/// `Process.egid`: the effective group id (0 on WASI).
pub fn egid() i64 {
    if (!supported) return 0;
    return c.getegid();
}

/// Why a process call failed, each from its `errno`.
pub const Error = error{
    /// `EAGAIN`/`ENOMEM`: no room for another process.
    SystemResources,
    /// `ECHILD`: nothing to wait for.
    NoChildProcesses,
    /// `ESRCH`: no such process.
    NoSuchProcess,
    /// `EPERM`: not allowed to signal it.
    PermissionDenied,
    /// `EINVAL`: a bad signal or option.
    InvalidArgument,
    /// `ENOENT`: no such file or directory.
    FileNotFound,
    /// `EACCES`: not allowed into a directory.
    AccessDenied,
    /// `ENOSYS`: the host has no such call (WASI).
    Unsupported,
    Unexpected,
};

fn errorFor(e: c.E) Error {
    return switch (e) {
        .AGAIN, .NOMEM => error.SystemResources,
        .CHILD => error.NoChildProcesses,
        .SRCH => error.NoSuchProcess,
        .PERM => error.PermissionDenied,
        .INVAL => error.InvalidArgument,
        .NOENT, .NOTDIR => error.FileNotFound,
        .ACCES => error.AccessDenied,
        else => error.Unexpected,
    };
}

/// `fork(2)`: the child's pid in the parent, and 0 in the child.
pub fn fork() Error!i64 {
    if (!supported) return error.Unsupported;
    const rc = c.fork();
    if (rc < 0) return errorFor(c.errno(rc));
    return rc;
}

/// `waitpid` option: return at once if no child has changed state.
pub const wnohang: i64 = 1;

/// How a child ended, as `waitpid` reports it.
pub const Status = struct {
    pid: i64,
    /// The raw wait status.
    raw: u32,

    /// `Process::Status#exited?`: whether the child exited normally.
    pub fn exited(s: Status) bool {
        return s.raw & 0x7f == 0;
    }

    /// `Process::Status#exitstatus`: the exit code, or null unless it exited.
    pub fn exitStatus(s: Status) ?u8 {
        return if (s.exited()) @intCast(s.raw >> 8 & 0xff) else null;
    }

    /// `Process::Status#signaled?`: whether a signal terminated the child.
    pub fn signaled(s: Status) bool {
        const sig = s.raw & 0x7f;
        return sig != 0 and sig != 0x7f;
    }

    /// `Process::Status#termsig`: the terminating signal, or null.
    pub fn termSig(s: Status) ?u8 {
        return if (s.signaled()) @intCast(s.raw & 0x7f) else null;
    }

    /// `Process::Status#stopped?`: whether the child is stopped (traced or
    /// `WUNTRACED`).
    pub fn stopped(s: Status) bool {
        return s.raw & 0xff == 0x7f;
    }

    /// `Process::Status#stopsig`: the signal that stopped the child, or null.
    pub fn stopSig(s: Status) ?u8 {
        return if (s.stopped()) @intCast(s.raw >> 8 & 0xff) else null;
    }

    /// `Process::Status#success?`: whether it exited with status 0; null if it
    /// didn't exit (killed or stopped).
    pub fn success(s: Status) ?bool {
        const code = s.exitStatus() orelse return null;
        return code == 0;
    }

    /// `Process::Status#to_s`: `pid 123 exit 0`, `pid 123 SIGTERM (signal
    /// 15)`, or `pid 123 stopped SIGSTOP (signal 19)`.
    pub fn describe(s: Status, buf: []u8) []const u8 {
        if (s.exitStatus()) |code| return std.fmt.bufPrint(buf, "pid {d} exit {d}", .{ s.pid, code }) catch buf;
        if (s.termSig()) |sig| return std.fmt.bufPrint(buf, "pid {d} SIG{s} (signal {d})", .{ s.pid, signalName(sig) orelse "?", sig }) catch buf;
        if (s.stopSig()) |sig| return std.fmt.bufPrint(buf, "pid {d} stopped SIG{s} (signal {d})", .{ s.pid, signalName(sig) orelse "?", sig }) catch buf;
        return std.fmt.bufPrint(buf, "pid {d} status {d}", .{ s.pid, s.raw }) catch buf;
    }
};

/// `waitpid(2)` for `target` (-1 for any child); `null` when `flags` has
/// `wnohang` and no child has finished.
pub fn wait(target: i64, flags: i64) Error!?Status {
    if (!supported) return error.Unsupported;
    var raw: c_int = 0;
    while (true) {
        const rc = c.waitpid(@intCast(target), &raw, @intCast(flags));
        if (rc < 0) {
            const e = c.errno(rc);
            if (e == .INTR) continue;
            return errorFor(e);
        }
        if (rc == 0) return null;
        return .{ .pid = rc, .raw = @bitCast(raw) };
    }
}

/// `kill(2)`; signal 0 only checks that `target` exists.
pub fn kill(target: i64, sig: u8) Error!void {
    if (!supported) return error.Unsupported;
    const rc = c.kill(@intCast(target), @enumFromInt(sig));
    if (rc < 0) return errorFor(c.errno(rc));
}

/// `chdir(2)`, for `Process.exec`'s `chdir:` option.
pub fn chdir(path: []const u8) Error!void {
    if (!supported) return error.Unsupported;
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len >= buf.len) return error.InvalidArgument;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const rc = c.chdir(&buf);
    if (rc < 0) return errorFor(c.errno(rc));
}

/// What happens when a signal arrives.
pub const Disposition = enum {
    /// The system's default action.
    default,
    /// Nothing.
    ignore,
    /// Mark it pending, for `takePending` to hand to the interpreter.
    handle,
};

/// Signals that arrived under `.handle` and haven't been taken yet, one bit
/// per signal number.
var pending: std.atomic.Value(if (supported) u64 else u32) = .init(0);

fn markPending(sig: c.SIG) callconv(.c) void {
    const n: u6 = @intCast(@intFromEnum(sig) & 63);
    _ = pending.fetchOr(@as(u64, 1) << n, .seq_cst);
}

/// Set how signal `sig` is handled.
pub fn setDisposition(sig: u8, disposition: Disposition) Error!void {
    if (!supported) return error.Unsupported;
    if (sig == 0 or sig >= 64) return error.InvalidArgument;
    var action: c.Sigaction = .{
        .handler = .{ .handler = switch (disposition) {
            .default => c.SIG.DFL,
            .ignore => c.SIG.IGN,
            .handle => &markPending,
        } },
        .mask = std.mem.zeroes(c.sigset_t),
        // Restart interrupted calls; the handler only sets a bit.
        .flags = c.SA.RESTART,
    };
    _ = c.sigemptyset(&action.mask);
    const rc = c.sigaction(@enumFromInt(sig), &action, null);
    if (rc < 0) return errorFor(c.errno(rc));
    if (disposition != .handle) clearPending(sig);
}

/// Whether a trapped signal has arrived that `takePending` hasn't taken.
pub fn anyPending() bool {
    return supported and pending.load(.monotonic) != 0;
}

/// The signals that have arrived since the last call, lowest first, as a
/// bit set, clearing them.
pub fn takePending() u64 {
    if (!supported) return 0;
    if (pending.load(.monotonic) == 0) return 0;
    return pending.swap(0, .seq_cst);
}

fn clearPending(sig: u8) void {
    _ = pending.fetchAnd(~(@as(u64, 1) << @intCast(sig)), .seq_cst);
}

/// Signals Ruby won't let a script trap, since the interpreter can't
/// recover from them.
pub fn isReserved(sig: u8) bool {
    if (!supported) return false;
    inline for (.{ "SEGV", "BUS", "ILL", "FPE", "VTALRM" }) |name| {
        if (@hasField(c.SIG, name) and sig == @intFromEnum(@field(c.SIG, name))) return true;
    }
    return false;
}

/// Every signal name without `SIG`, with its number, lowest first; `EXIT`
/// (0) is not included.
pub const signals = if (!supported) [0]struct { name: []const u8, number: u8 }{} else blk: {
    const fields = @typeInfo(c.SIG).@"enum".fields;
    var list: [fields.len]struct { name: []const u8, number: u8 } = undefined;
    for (fields, 0..) |field, i| list[i] = .{ .name = field.name, .number = field.value };
    break :blk list;
};

/// The number of a signal named with or without `SIG` (`"TERM"`,
/// `"SIGKILL"`), or `"EXIT"` for 0.
pub fn signalNumber(name: []const u8) ?u8 {
    const bare = if (std.mem.startsWith(u8, name, "SIG")) name[3..] else name;
    if (std.mem.eql(u8, bare, "EXIT")) return 0;
    if (!supported) return null;
    inline for (@typeInfo(c.SIG).@"enum".fields) |field| {
        if (std.mem.eql(u8, bare, field.name)) return @intCast(field.value);
    }
    return null;
}

/// The name of signal `sig` without its `SIG` prefix.
pub fn signalName(sig: u8) ?[]const u8 {
    if (!supported) return null;
    inline for (@typeInfo(c.SIG).@"enum".fields) |field| {
        if (field.value == sig) return field.name;
    }
    return null;
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "ids: the current process" {
    try testing.expect(pid() > 0);
    try testing.expect(ppid() > 0);
    try testing.expect(pid() != ppid());
}

test "status: exits, signals, and stops decode" {
    const ok: Status = .{ .pid = 7, .raw = 0 };
    try testing.expect(ok.exited());
    try testing.expectEqual(@as(?u8, 0), ok.exitStatus());
    try testing.expectEqual(@as(?bool, true), ok.success());

    const failed: Status = .{ .pid = 7, .raw = 3 << 8 };
    try testing.expectEqual(@as(?u8, 3), failed.exitStatus());
    try testing.expectEqual(@as(?bool, false), failed.success());
    try testing.expect(!failed.signaled());

    const term = signalNumber("TERM").?;
    const killed: Status = .{ .pid = 7, .raw = term };
    try testing.expect(killed.signaled());
    try testing.expectEqual(@as(?u8, term), killed.termSig());
    try testing.expectEqual(@as(?u8, null), killed.exitStatus());
    try testing.expectEqual(@as(?bool, null), killed.success());

    const stop = signalNumber("STOP").?;
    const paused: Status = .{ .pid = 7, .raw = @as(u32, stop) << 8 | 0x7f };
    try testing.expect(paused.stopped());
    try testing.expect(!paused.signaled());
    try testing.expectEqual(@as(?u8, stop), paused.stopSig());

    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("pid 7 exit 3", failed.describe(&buf));
    var expected: [64]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "pid 7 SIGTERM (signal {d})", .{term}), killed.describe(&buf));
}

test "signals: names and numbers" {
    try testing.expectEqual(@as(?u8, 9), signalNumber("KILL"));
    try testing.expectEqual(@as(?u8, 9), signalNumber("SIGKILL"));
    try testing.expectEqual(@as(?u8, 0), signalNumber("EXIT"));
    try testing.expectEqual(@as(?u8, null), signalNumber("NOPE"));
    try testing.expectEqualStrings("INT", signalName(2).?);
}

test "kill and wait: signal 0 probes a process, and only children are waited on" {
    try kill(pid(), 0);
    try testing.expectError(error.NoSuchProcess, kill(999_999_999, 0));
    // Not `-1`: tests share a process, so any child might belong to another.
    try testing.expectError(error.NoChildProcesses, wait(pid(), wnohang));
}

test "dispositions: a handled signal is pending until taken, an ignored one never is" {
    const usr1 = signalNumber("USR1").?;
    const usr2 = signalNumber("USR2").?;
    try setDisposition(usr1, .handle);
    defer setDisposition(usr1, .default) catch {};
    try setDisposition(usr2, .ignore);
    defer setDisposition(usr2, .default) catch {};

    try kill(pid(), usr1);
    try kill(pid(), usr2);
    try testing.expectEqual(@as(u64, 1) << @intCast(usr1), takePending());
    try testing.expectEqual(@as(u64, 0), takePending());

    try testing.expectError(error.InvalidArgument, setDisposition(signalNumber("KILL").?, .handle));
    try testing.expectError(error.InvalidArgument, setDisposition(0, .handle));
}

test "chdir: a missing directory" {
    try testing.expectError(error.FileNotFound, chdir("/no/such/dir/fola"));
}

test "signals: the list, and reserved signals" {
    try testing.expect(signals.len >= 31);
    try testing.expectEqualStrings("HUP", signals[0].name);
    try testing.expectEqual(@as(u8, 1), signals[0].number);
    try testing.expect(isReserved(signalNumber("SEGV").?));
    try testing.expect(!isReserved(signalNumber("INT").?));
}
