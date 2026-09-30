//! Process-level OS calls backing the `Process` builtin: ids, `fork`,
//! `waitpid`, `kill`, signal names, and decoding a wait status. POSIX
//! only, through libc. Spawning a program goes through `std.process.spawn`
//! in `eval.zig` instead, since it needs the host `std.Io`.

const std = @import("std");

const c = std.c;

pub fn pid() i64 {
    return c.getpid();
}

pub fn ppid() i64 {
    return c.getppid();
}

pub fn uid() i64 {
    return c.getuid();
}

pub fn euid() i64 {
    return c.geteuid();
}

pub fn gid() i64 {
    return c.getgid();
}

pub fn egid() i64 {
    return c.getegid();
}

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
    Unexpected,
};

fn errorFor(e: c.E) Error {
    return switch (e) {
        .AGAIN, .NOMEM => error.SystemResources,
        .CHILD => error.NoChildProcesses,
        .SRCH => error.NoSuchProcess,
        .PERM => error.PermissionDenied,
        .INVAL => error.InvalidArgument,
        else => error.Unexpected,
    };
}

/// `fork(2)`: the child's pid in the parent, and 0 in the child.
pub fn fork() Error!i64 {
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

    pub fn exited(s: Status) bool {
        return s.raw & 0x7f == 0;
    }

    pub fn exitStatus(s: Status) ?u8 {
        return if (s.exited()) @intCast(s.raw >> 8 & 0xff) else null;
    }

    pub fn signaled(s: Status) bool {
        const sig = s.raw & 0x7f;
        return sig != 0 and sig != 0x7f;
    }

    pub fn termSig(s: Status) ?u8 {
        return if (s.signaled()) @intCast(s.raw & 0x7f) else null;
    }

    pub fn stopped(s: Status) bool {
        return s.raw & 0xff == 0x7f;
    }

    pub fn stopSig(s: Status) ?u8 {
        return if (s.stopped()) @intCast(s.raw >> 8 & 0xff) else null;
    }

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
    const rc = c.kill(@intCast(target), @enumFromInt(sig));
    if (rc < 0) return errorFor(c.errno(rc));
}

/// The number of a signal named with or without `SIG` (`"TERM"`,
/// `"SIGKILL"`), or `"EXIT"` for 0.
pub fn signalNumber(name: []const u8) ?u8 {
    const bare = if (std.mem.startsWith(u8, name, "SIG")) name[3..] else name;
    if (std.mem.eql(u8, bare, "EXIT")) return 0;
    inline for (@typeInfo(c.SIG).@"enum".fields) |field| {
        if (std.mem.eql(u8, bare, field.name)) return @intCast(field.value);
    }
    return null;
}

/// The name of signal `sig` without its `SIG` prefix.
pub fn signalName(sig: u8) ?[]const u8 {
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
