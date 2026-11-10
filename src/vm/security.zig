//! Security isolation for the interpreter: sandbox mode, the filesystem jail,
//! network allow lists, and the policy behind `$SAFE` levels.
//!
//! The policy is enforced underneath the evaluator, on the `std.Io` every
//! `File`, `Dir`, `FileUtils`, socket, HTTP and process builtin runs against
//! (see `eval.zig`'s `fileIo`). While a policy is active, `State.io()` hands
//! out a wrapper whose vtable forwards to the host `Io` but first checks each
//! path, address and spawn against the policy. Checking here rather than in
//! each Ruby method means a builtin added later is confined without having
//! to remember to ask, and that paths are judged after `..` and symbolic
//! links are resolved, so `File.read("../../etc/passwd")` and a symlink out
//! of the root are both caught.
//!
//! A refused operation fails with the `AccessDenied`/`PermissionDenied`
//! error the host would have returned, and records why in a thread-local
//! `Denial`, which the evaluator's error helpers turn into a `SecurityError`
//! (`takeDenial`). Lookups that only ask a question (`File.exist?`) see the
//! error and answer `false`, as if the path weren't there.
//!
//! What runs outside `std.Io` — SQLite's own file access, FFI calls, native
//! extensions — can't be confined this way, so the evaluator refuses those
//! outright in sandbox mode.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = std.Io.net;

/// Highest accepted `$SAFE` level.
pub const max_safe_level = 4;

/// What the sandbox lets through to the network.
pub const Network = union(enum) {
    /// No restriction (the default outside sandbox mode).
    unrestricted,
    /// Only these hosts; an empty list refuses all network access.
    rules: []const Rule,
};

/// One allow-list entry: a host name (`example.com`), a wildcard
/// (`*.example.com`, or `*` for any host), or an IP literal, each with an
/// optional port (`localhost:8080`, `[::1]:443`).
pub const Rule = struct {
    host: []const u8,
    port: ?u16 = null,

    /// Parse `text` (`host`, `host:port`, `[v6]` or `[v6]:port`). The host
    /// slice points into `text`.
    pub fn parse(text: []const u8) error{InvalidRule}!Rule {
        if (text.len == 0) return error.InvalidRule;
        if (text[0] == '[') {
            const close = std.mem.indexOfScalar(u8, text, ']') orelse return error.InvalidRule;
            const host = text[1..close];
            if (host.len == 0) return error.InvalidRule;
            const rest = text[close + 1 ..];
            if (rest.len == 0) return .{ .host = host };
            if (rest[0] != ':') return error.InvalidRule;
            return .{ .host = host, .port = std.fmt.parseInt(u16, rest[1..], 10) catch return error.InvalidRule };
        }
        // A bare IPv6 literal has several colons and no port.
        if (std.mem.count(u8, text, ":") > 1) return .{ .host = text };
        if (std.mem.lastIndexOfScalar(u8, text, ':')) |colon| {
            if (colon == 0) return error.InvalidRule;
            return .{ .host = text[0..colon], .port = std.fmt.parseInt(u16, text[colon + 1 ..], 10) catch return error.InvalidRule };
        }
        return .{ .host = text };
    }

    /// Whether this rule names `host` (ignoring the port).
    pub fn matchesHost(rule: Rule, host: []const u8) bool {
        if (std.mem.eql(u8, rule.host, "*")) return true;
        if (std.mem.startsWith(u8, rule.host, "*.")) {
            const suffix = rule.host[1..]; // ".example.com"
            return host.len > suffix.len and std.ascii.endsWithIgnoreCase(host, suffix);
        }
        return std.ascii.eqlIgnoreCase(rule.host, host);
    }

    fn matchesPort(rule: Rule, port: u16) bool {
        return rule.port == null or rule.port.? == port;
    }

    /// Whether this rule names `address`'s host: as an IP literal, or as
    /// `localhost`, which the socket builtins resolve to the loopback
    /// address themselves, without a lookup.
    fn matchesAddress(rule: Rule, address: *const net.IpAddress) bool {
        if (std.ascii.eqlIgnoreCase(rule.host, "localhost")) return switch (address.*) {
            .ip4 => |a| a.bytes[0] == 127,
            .ip6 => |a| std.mem.eql(u8, &a.bytes, &(net.Ip6Address.loopback(0).bytes)),
        };
        const literal = net.IpAddress.parse(rule.host, 0) catch return false;
        return sameHost(&literal, address);
    }
};

/// Whether the network policy `rules` lets a connection to `host`:`port`
/// through (by name, before resolution).
pub fn hostAllowed(rules: []const Rule, host: []const u8, port: ?u16) bool {
    for (rules) |rule| {
        if (!rule.matchesHost(host)) continue;
        if (port) |p| if (!rule.matchesPort(p)) continue;
        return true;
    }
    return false;
}

/// The complete security policy in force. Plain data, so `Fola::Sandbox.run`
/// can save it, tighten it for a block, and put it back.
pub const Policy = struct {
    /// Sandbox mode: no filesystem changes (unless `writable`), no processes,
    /// no network (unless `network` allows it), no FFI or native extensions.
    sandbox: bool = false,
    /// In sandbox mode, allow changing files (inside `root`, when set).
    writable: bool = false,
    /// `$SAFE`. 1: tainted data can't name files, hosts, commands or code.
    /// 2: also no filesystem changes or process control. 3: also no
    /// network, and `untaint` is refused. 4: the full sandbox.
    safe_level: u8 = 0,
    /// The filesystem jail, a canonical absolute path: every path the
    /// program touches must resolve inside it.
    root: ?[]const u8 = null,
    /// Directories outside `root` whose source files may still be loaded:
    /// the load path and the main script's directory, so `require` keeps
    /// working. Only `.rb`/`.fola` files there can be opened (anything can
    /// be looked up); nothing there can be changed.
    read_only: []const []const u8 = &.{},
    network: Network = .unrestricted,
    /// Set inside `Fola::Sandbox.run`, where the sandboxed code runs within
    /// a host program: ending the process (`exit`) is refused too.
    scoped: bool = false,

    /// Whether any check applies, so the `Io` needs wrapping at all.
    pub fn active(self: Policy) bool {
        return self.sandbox or self.safe_level > 0 or self.root != null or self.network != .unrestricted;
    }

    /// Whether filesystem changes are refused everywhere.
    pub fn readOnly(self: Policy) bool {
        return (self.sandbox and !self.writable) or self.safe_level >= 2;
    }

    /// Whether starting, replacing or signalling processes is refused.
    pub fn noProcesses(self: Policy) bool {
        return self.sandbox or self.safe_level >= 2;
    }

    /// Whether code that escapes `std.Io` (FFI, native extensions) is refused.
    pub fn noNativeCode(self: Policy) bool {
        return self.sandbox or self.safe_level >= 2;
    }

    /// The network rules in force, or `null` for unrestricted access.
    pub fn networkRules(self: Policy) ?[]const Rule {
        if (self.safe_level >= 3) return &.{};
        return switch (self.network) {
            .rules => |rules| rules,
            .unrestricted => if (self.sandbox) &.{} else null,
        };
    }
};

/// Why the last refused operation on this thread was refused.
pub const Denial = struct {
    kind: Kind,
    detail_buffer: [512]u8 = undefined,
    detail_len: usize = 0,

    /// What kind of operation the sandbox refused.
    pub const Kind = enum {
        /// A path outside the sandbox root.
        outside_root,
        /// A filesystem change in a read-only sandbox.
        write,
        /// A connection, listener or lookup the network policy refuses.
        network,
        /// Starting or replacing a process.
        process,
    };

    /// The refused path, host or operation, for the error message.
    pub fn detail(self: *const Denial) []const u8 {
        return self.detail_buffer[0..self.detail_len];
    }

    /// The `SecurityError` message for this denial.
    pub fn message(self: *const Denial) []const u8 {
        return switch (self.kind) {
            .outside_root => "path outside sandbox root",
            .write => "filesystem change denied by sandbox",
            .network => "network access denied by sandbox",
            .process => "process execution denied by sandbox",
        };
    }
};

threadlocal var last_denial: ?Denial = null;

/// The denial behind the most recent refused operation on this thread, if
/// the most recent checked operation was refused. Clears it.
pub fn takeDenial() ?Denial {
    const denial = last_denial;
    last_denial = null;
    return denial;
}

fn recordDenial(kind: Denial.Kind, detail: []const u8) void {
    var denial: Denial = .{ .kind = kind };
    denial.detail_len = @min(detail.len, denial.detail_buffer.len);
    @memcpy(denial.detail_buffer[0..denial.detail_len], detail[0..denial.detail_len]);
    last_denial = denial;
}

fn recordAddressDenial(address: *const net.IpAddress) void {
    var buffer: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    address.format(&w) catch {};
    recordDenial(.network, w.buffered());
}

/// Lexically normalize the absolute path `path` into `out`: collapse
/// repeated slashes and resolve `.` and `..` (never above `/`).
pub fn normalize(path: []const u8, out: []u8) error{NameTooLong}![]const u8 {
    std.debug.assert(path.len > 0 and path[0] == '/');
    var len: usize = 0;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            while (len > 0 and out[len - 1] != '/') len -= 1;
            if (len > 0) len -= 1;
            continue;
        }
        if (len + 1 + part.len > out.len) return error.NameTooLong;
        out[len] = '/';
        @memcpy(out[len + 1 ..][0..part.len], part);
        len += 1 + part.len;
    }
    if (len == 0) {
        if (out.len == 0) return error.NameTooLong;
        out[0] = '/';
        len = 1;
    }
    return out[0..len];
}

/// Whether the canonical path `path` is `dir` or inside it.
pub fn isWithin(path: []const u8, dir: []const u8) bool {
    if (std.mem.eql(u8, dir, "/")) return true;
    if (!std.mem.startsWith(u8, path, dir)) return false;
    return path.len == dir.len or path[dir.len] == '/';
}

/// What an operation does with a path.
pub const Access = enum {
    /// Stat it, check it exists, resolve it: learn about it, not its data.
    lookup,
    /// Open it, or list it, for reading.
    read,
    /// Create, change or delete it.
    write,
};

/// Whether `path` names Ruby source, which `require` may load from the
/// read-only paths.
fn isSourceFile(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".rb") or std.mem.endsWith(u8, path, ".fola");
}

/// Time zone data `Time` reads on demand, readable from inside any root.
const system_read_only = [_][]const u8{ "/etc/localtime", "/usr/share/zoneinfo", "/etc/zoneinfo" };

/// Addresses that an allowed host name resolved to, so connecting to them
/// is allowed too. A small ring: the oldest entries are forgotten.
const Resolved = struct {
    entries: [64]Entry = undefined,
    len: usize = 0,
    next: usize = 0,
    lock: std.atomic.Value(bool) = .init(false),

    const Entry = struct { address: net.IpAddress, port: ?u16 };

    fn acquire(self: *Resolved) void {
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn release(self: *Resolved) void {
        self.lock.store(false, .release);
    }

    fn add(self: *Resolved, address: net.IpAddress, port: ?u16) void {
        self.acquire();
        defer self.release();
        self.entries[self.next] = .{ .address = address, .port = port };
        self.next = (self.next + 1) % self.entries.len;
        self.len = @min(self.len + 1, self.entries.len);
    }

    fn contains(self: *Resolved, address: *const net.IpAddress) bool {
        self.acquire();
        defer self.release();
        for (self.entries[0..self.len]) |entry| {
            if (!sameHost(&entry.address, address)) continue;
            if (entry.port) |p| if (p != address.getPort()) continue;
            return true;
        }
        return false;
    }

    fn clear(self: *Resolved) void {
        self.acquire();
        defer self.release();
        self.len = 0;
        self.next = 0;
    }
};

/// Whether `a` and `b` are the same host, whatever their ports.
fn sameHost(a: *const net.IpAddress, b: *const net.IpAddress) bool {
    return switch (a.*) {
        .ip4 => |x| b.* == .ip4 and std.mem.eql(u8, &x.bytes, &b.ip4.bytes),
        .ip6 => |x| b.* == .ip6 and std.mem.eql(u8, &x.bytes, &b.ip6.bytes),
    };
}

/// The root scope's security state: the policy in force and the `Io`
/// wrapper that enforces it. Must not move once `io()` has been called.
pub const State = struct {
    policy: Policy = .{},
    /// The host `Io` the wrapper forwards to, set by `io()`.
    inner: Io = undefined,
    resolved: Resolved = .{},

    /// The `Io` the builtins should use: `host` itself while no policy is
    /// active, otherwise the enforcing wrapper around it.
    pub fn io(self: *State, host: Io) Io {
        if (!self.policy.active()) return host;
        self.inner = host;
        return .{ .userdata = self, .vtable = &vtable };
    }

    /// Install `policy`, forgetting addresses the previous one resolved.
    pub fn set(self: *State, policy: Policy) void {
        self.policy = policy;
        self.resolved.clear();
    }

    /// Whether `host`:`port` may be contacted (checked by name before a
    /// connection is attempted, so the error can name the host).
    pub fn allowsHost(self: *const State, host: []const u8, port: ?u16) bool {
        const rules = self.policy.networkRules() orelse return true;
        return hostAllowed(rules, host, port);
    }

    /// Whether `access` to the canonical absolute path `path` stays inside
    /// the root (or is a read the read-only paths allow).
    pub fn allowsPath(self: *const State, path: []const u8, access: Access) bool {
        const root = self.policy.root orelse return true;
        if (isWithin(path, root)) return true;
        if (access == .write) return false;
        for (system_read_only) |dir| if (isWithin(path, dir)) return true;
        for (self.policy.read_only) |dir| {
            if (!isWithin(path, dir)) continue;
            if (access == .lookup or isSourceFile(path)) return true;
        }
        return false;
    }

    // --- path checks ---------------------------------------------------

    /// Resolve `sub_path` (relative to `dir`) to a canonical absolute path
    /// in `out`, following symbolic links as far as the path exists.
    fn resolvePath(self: *State, dir: Io.Dir, sub_path: []const u8, out: []u8) ![]const u8 {
        var joined_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        var joined: []const u8 = undefined;
        if (sub_path.len > 0 and sub_path[0] == '/') {
            joined = sub_path;
        } else {
            var base_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
            const base_len = if (dir.handle == Io.Dir.cwd().handle)
                try self.inner.vtable.processCurrentPath(self.inner.userdata, &base_buffer)
            else
                try self.inner.vtable.dirRealPath(self.inner.userdata, dir, &base_buffer);
            const base = base_buffer[0..base_len];
            if (base.len + 1 + sub_path.len > joined_buffer.len) return error.NameTooLong;
            @memcpy(joined_buffer[0..base.len], base);
            joined_buffer[base.len] = '/';
            @memcpy(joined_buffer[base.len + 1 ..][0..sub_path.len], sub_path);
            joined = joined_buffer[0 .. base.len + 1 + sub_path.len];
        }
        var lexical_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const lexical = try normalize(joined, &lexical_buffer);

        // Canonicalize the longest prefix that exists, then re-append the
        // components that don't exist yet (a file about to be created).
        var prefix_len = lexical.len;
        while (true) {
            const prefix = if (prefix_len == 0) "/" else lexical[0..prefix_len];
            if (self.inner.vtable.dirRealPathFile(self.inner.userdata, Io.Dir.cwd(), prefix, out)) |real_len| {
                const rest = lexical[prefix_len..];
                if (real_len + rest.len > out.len) return error.NameTooLong;
                const base_len = if (real_len == 1 and rest.len > 0) 0 else real_len; // avoid "//x"
                @memcpy(out[base_len..][0..rest.len], rest);
                return out[0 .. base_len + rest.len];
            } else |_| {
                if (prefix_len == 0) break;
                prefix_len = std.mem.lastIndexOfScalar(u8, lexical[0..prefix_len], '/') orelse 0;
            }
        }
        if (lexical.len > out.len) return error.NameTooLong;
        @memcpy(out[0..lexical.len], lexical);
        return out[0..lexical.len];
    }

    /// Check `access` to `sub_path`. Returns `true` to let the operation
    /// through; records a denial otherwise.
    fn checkPath(self: *State, dir: Io.Dir, sub_path: []const u8, access: Access) bool {
        last_denial = null;
        if (access == .write and self.policy.readOnly()) {
            recordDenial(.write, sub_path);
            return false;
        }
        if (self.policy.root == null) return true;
        if (builtin.os.tag == .wasi) return true; // confined by its preopens already
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = self.resolvePath(dir, sub_path, &buffer) catch {
            recordDenial(.outside_root, sub_path);
            return false;
        };
        if (self.allowsPath(path, access)) return true;
        recordDenial(.outside_root, path);
        return false;
    }

    fn checkHandleChange(self: *State, what: []const u8) bool {
        last_denial = null;
        if (!self.policy.readOnly()) return true;
        recordDenial(.write, what);
        return false;
    }

    fn checkProcess(self: *State, argv: []const []const u8) bool {
        last_denial = null;
        if (!self.policy.noProcesses()) return true;
        recordDenial(.process, if (argv.len > 0) argv[0] else "");
        return false;
    }

    fn checkAddress(self: *State, address: *const net.IpAddress) bool {
        last_denial = null;
        const rules = self.policy.networkRules() orelse return true;
        for (rules) |rule| {
            if (!rule.matchesPort(address.getPort())) continue;
            if (std.mem.eql(u8, rule.host, "*")) return true;
            if (rule.matchesAddress(address)) return true;
        }
        if (self.resolved.contains(address)) return true;
        recordAddressDenial(address);
        return false;
    }

    fn checkNetwork(self: *State, what: []const u8) bool {
        last_denial = null;
        if (self.policy.networkRules() == null) return true;
        recordDenial(.network, what);
        return false;
    }
};

/// `error.AccessDenied` (or the nearest error the set has) coerced to the
/// error set `E`. The evaluator reports the recorded `Denial`, not this.
fn denied(comptime E: type) E {
    if (comptime hasError(E, "AccessDenied")) return error.AccessDenied;
    if (comptime hasError(E, "PermissionDenied")) return error.PermissionDenied;
    // Name lookups and UDP binds have no permission error of their own.
    if (comptime hasError(E, "UnknownHostName")) return error.UnknownHostName;
    if (comptime hasError(E, "AddressUnavailable")) return error.AddressUnavailable;
    @compileError("no access-denied error in " ++ @typeName(E));
}

fn hasError(comptime E: type, comptime name: []const u8) bool {
    const errors = @typeInfo(E).error_set orelse return true;
    for (errors) |e| if (std.mem.eql(u8, e.name, name)) return true;
    return false;
}

fn ErrorOf(comptime field: []const u8) type {
    const R = @typeInfo(@typeInfo(@FieldType(Io.VTable, field)).pointer.child).@"fn".return_type.?;
    return switch (@typeInfo(R)) {
        .error_union => |eu| eu.error_set,
        .error_set => R,
        else => @compileError(field ++ " can't fail"),
    };
}

fn state(userdata: ?*anyopaque) *State {
    return @ptrCast(@alignCast(userdata.?));
}

/// A vtable function that passes its arguments straight to the host `Io`.
fn forward(comptime field: []const u8) @FieldType(Io.VTable, field) {
    const F = @typeInfo(@FieldType(Io.VTable, field)).pointer.child;
    const info = @typeInfo(F).@"fn";
    const R = info.return_type.?;
    const P = info.params;
    const T = struct {
        fn inner(u: ?*anyopaque) Io {
            return state(u).inner;
        }
    };
    return switch (P.len) {
        1 => struct {
            fn f(u: ?*anyopaque) R {
                const h = T.inner(u);
                return @field(h.vtable, field)(h.userdata);
            }
        }.f,
        2 => struct {
            fn f(u: ?*anyopaque, a: P[1].type.?) R {
                const h = T.inner(u);
                return @field(h.vtable, field)(h.userdata, a);
            }
        }.f,
        3 => struct {
            fn f(u: ?*anyopaque, a: P[1].type.?, b: P[2].type.?) R {
                const h = T.inner(u);
                return @field(h.vtable, field)(h.userdata, a, b);
            }
        }.f,
        4 => struct {
            fn f(u: ?*anyopaque, a: P[1].type.?, b: P[2].type.?, c: P[3].type.?) R {
                const h = T.inner(u);
                return @field(h.vtable, field)(h.userdata, a, b, c);
            }
        }.f,
        5 => struct {
            fn f(u: ?*anyopaque, a: P[1].type.?, b: P[2].type.?, c: P[3].type.?, d: P[4].type.?) R {
                const h = T.inner(u);
                return @field(h.vtable, field)(h.userdata, a, b, c, d);
            }
        }.f,
        6 => struct {
            fn f(u: ?*anyopaque, a: P[1].type.?, b: P[2].type.?, c: P[3].type.?, d: P[4].type.?, e: P[5].type.?) R {
                const h = T.inner(u);
                return @field(h.vtable, field)(h.userdata, a, b, c, d, e);
            }
        }.f,
        7 => struct {
            fn f(u: ?*anyopaque, a: P[1].type.?, b: P[2].type.?, c: P[3].type.?, d: P[4].type.?, e: P[5].type.?, g: P[6].type.?) R {
                const h = T.inner(u);
                return @field(h.vtable, field)(h.userdata, a, b, c, d, e, g);
            }
        }.f,
        else => @compileError("forward: unsupported arity for " ++ field),
    };
}

/// A vtable function that checks `access` to `sub_path` (the argument after
/// the `Dir`) first, then forwards.
fn guardPath(comptime field: []const u8, comptime access: Access) @FieldType(Io.VTable, field) {
    const F = @typeInfo(@FieldType(Io.VTable, field)).pointer.child;
    const P = @typeInfo(F).@"fn".params;
    const R = @typeInfo(F).@"fn".return_type.?;
    const E = ErrorOf(field);
    const next = forward(field);
    return switch (P.len) {
        3 => struct {
            fn f(u: ?*anyopaque, dir: Io.Dir, path: []const u8) R {
                if (!state(u).checkPath(dir, path, access)) return denied(E);
                return next(u, dir, path);
            }
        }.f,
        4 => struct {
            fn f(u: ?*anyopaque, dir: Io.Dir, path: []const u8, a: P[3].type.?) R {
                if (!state(u).checkPath(dir, path, access)) return denied(E);
                return next(u, dir, path, a);
            }
        }.f,
        5 => struct {
            fn f(u: ?*anyopaque, dir: Io.Dir, path: []const u8, a: P[3].type.?, b: P[4].type.?) R {
                if (!state(u).checkPath(dir, path, access)) return denied(E);
                return next(u, dir, path, a, b);
            }
        }.f,
        6 => struct {
            fn f(u: ?*anyopaque, dir: Io.Dir, path: []const u8, a: P[3].type.?, b: P[4].type.?, c: P[5].type.?) R {
                if (!state(u).checkPath(dir, path, access)) return denied(E);
                return next(u, dir, path, a, b, c);
            }
        }.f,
        else => @compileError("guardPath: unsupported arity for " ++ field),
    };
}

/// A vtable function changing an already-open handle: refused while the
/// filesystem is read-only.
fn guardHandle(comptime field: []const u8) @FieldType(Io.VTable, field) {
    const F = @typeInfo(@FieldType(Io.VTable, field)).pointer.child;
    const P = @typeInfo(F).@"fn".params;
    const R = @typeInfo(F).@"fn".return_type.?;
    const E = ErrorOf(field);
    const next = forward(field);
    return switch (P.len) {
        2 => struct {
            fn f(u: ?*anyopaque, a: P[1].type.?) R {
                if (!state(u).checkHandleChange(field)) return denied(E);
                return next(u, a);
            }
        }.f,
        3 => struct {
            fn f(u: ?*anyopaque, a: P[1].type.?, b: P[2].type.?) R {
                if (!state(u).checkHandleChange(field)) return denied(E);
                return next(u, a, b);
            }
        }.f,
        4 => struct {
            fn f(u: ?*anyopaque, a: P[1].type.?, b: P[2].type.?, c: P[3].type.?) R {
                if (!state(u).checkHandleChange(field)) return denied(E);
                return next(u, a, b, c);
            }
        }.f,
        else => @compileError("guardHandle: unsupported arity for " ++ field),
    };
}

fn guardAddress(comptime field: []const u8) @FieldType(Io.VTable, field) {
    const F = @typeInfo(@FieldType(Io.VTable, field)).pointer.child;
    const P = @typeInfo(F).@"fn".params;
    const R = @typeInfo(F).@"fn".return_type.?;
    const E = ErrorOf(field);
    const next = forward(field);
    return struct {
        fn f(u: ?*anyopaque, address: *const net.IpAddress, options: P[2].type.?) R {
            if (!state(u).checkAddress(address)) return denied(E);
            return next(u, address, options);
        }
    }.f;
}

fn dirOpenFile(u: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
    if (!state(u).checkPath(dir, path, if (options.mode == .read_only) .read else .write)) return error.AccessDenied;
    return forward("dirOpenFile")(u, dir, path, options);
}

fn dirOpenDir(u: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
    // Opening a directory lists it: a read, but a harmless one for `require`.
    if (!state(u).checkPath(dir, path, .lookup)) return error.AccessDenied;
    return forward("dirOpenDir")(u, dir, path, options);
}

fn dirRename(u: ?*anyopaque, old_dir: Io.Dir, old_path: []const u8, new_dir: Io.Dir, new_path: []const u8) Io.Dir.RenameError!void {
    const s = state(u);
    if (!s.checkPath(old_dir, old_path, .write) or !s.checkPath(new_dir, new_path, .write)) return denied(Io.Dir.RenameError);
    return forward("dirRename")(u, old_dir, old_path, new_dir, new_path);
}

fn dirRenamePreserve(u: ?*anyopaque, old_dir: Io.Dir, old_path: []const u8, new_dir: Io.Dir, new_path: []const u8) Io.Dir.RenamePreserveError!void {
    const s = state(u);
    if (!s.checkPath(old_dir, old_path, .write) or !s.checkPath(new_dir, new_path, .write)) return denied(Io.Dir.RenamePreserveError);
    return forward("dirRenamePreserve")(u, old_dir, old_path, new_dir, new_path);
}

fn dirHardLink(u: ?*anyopaque, old_dir: Io.Dir, old_path: []const u8, new_dir: Io.Dir, new_path: []const u8, options: Io.Dir.HardLinkOptions) Io.Dir.HardLinkError!void {
    const s = state(u);
    // A hard link to a file outside the root would expose it, so the
    // target must be inside too (and the link is a change to both).
    if (!s.checkPath(old_dir, old_path, .write) or !s.checkPath(new_dir, new_path, .write)) return denied(Io.Dir.HardLinkError);
    return forward("dirHardLink")(u, old_dir, old_path, new_dir, new_path, options);
}

fn dirSymLink(u: ?*anyopaque, dir: Io.Dir, target: []const u8, link_path: []const u8, flags: Io.Dir.SymLinkFlags) Io.Dir.SymLinkError!void {
    const s = state(u);
    if (!s.checkPath(dir, link_path, .write)) return denied(Io.Dir.SymLinkError);
    // Following the link later is checked anyway, but refusing a link that
    // points out of the root keeps the jail's contents honest.
    if (s.policy.root != null) {
        const link_dir_end = std.mem.lastIndexOfScalar(u8, link_path, '/');
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const resolved_target = if (target.len > 0 and target[0] == '/') target else blk: {
            const base = if (link_dir_end) |end| link_path[0 .. end + 1] else "";
            if (base.len + target.len > buffer.len) return denied(Io.Dir.SymLinkError);
            @memcpy(buffer[0..base.len], base);
            @memcpy(buffer[base.len..][0..target.len], target);
            break :blk buffer[0 .. base.len + target.len];
        };
        if (!s.checkPath(dir, resolved_target, .read)) return denied(Io.Dir.SymLinkError);
        last_denial = null;
    }
    return forward("dirSymLink")(u, dir, target, link_path, flags);
}

fn fileHardLink(u: ?*anyopaque, file: Io.File, dir: Io.Dir, path: []const u8, options: Io.File.HardLinkOptions) Io.File.HardLinkError!void {
    if (!state(u).checkPath(dir, path, .write)) return denied(Io.File.HardLinkError);
    return forward("fileHardLink")(u, file, dir, path, options);
}

fn processSetCurrentPath(u: ?*anyopaque, path: []const u8) std.process.SetCurrentPathError!void {
    if (!state(u).checkPath(Io.Dir.cwd(), path, .lookup)) return denied(std.process.SetCurrentPathError);
    return forward("processSetCurrentPath")(u, path);
}

fn processSpawn(u: ?*anyopaque, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    if (!state(u).checkProcess(options.argv)) return denied(std.process.SpawnError);
    return forward("processSpawn")(u, options);
}

fn processSpawnPath(u: ?*anyopaque, dir: Io.Dir, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    if (!state(u).checkProcess(options.argv)) return denied(std.process.SpawnError);
    return forward("processSpawnPath")(u, dir, options);
}

fn processReplace(u: ?*anyopaque, options: std.process.ReplaceOptions) std.process.ReplaceError {
    if (!state(u).checkProcess(options.argv)) return denied(std.process.ReplaceError);
    return forward("processReplace")(u, options);
}

fn processReplacePath(u: ?*anyopaque, dir: Io.Dir, options: std.process.ReplaceOptions) std.process.ReplaceError {
    if (!state(u).checkProcess(options.argv)) return denied(std.process.ReplaceError);
    return forward("processReplacePath")(u, dir, options);
}

fn netListenUnix(u: ?*anyopaque, address: *const net.UnixAddress, options: net.UnixAddress.ListenOptions) net.UnixAddress.ListenError!net.Socket.Handle {
    if (!state(u).checkNetwork(address.path)) return denied(net.UnixAddress.ListenError);
    return forward("netListenUnix")(u, address, options);
}

fn netConnectUnix(u: ?*anyopaque, address: *const net.UnixAddress) net.UnixAddress.ConnectError!net.Socket.Handle {
    if (!state(u).checkNetwork(address.path)) return denied(net.UnixAddress.ConnectError);
    return forward("netConnectUnix")(u, address);
}

/// Resolve only allowed names, and remember what they resolve to so the
/// connection that follows is let through.
fn netLookup(u: ?*anyopaque, host_name: net.HostName, resolved: *Io.Queue(net.HostName.LookupResult), options: net.HostName.LookupOptions) net.HostName.LookupError!void {
    const s = state(u);
    last_denial = null;
    const rules = s.policy.networkRules() orelse return forward("netLookup")(u, host_name, resolved, options);
    const host = s.inner;
    var matched: ?Rule = null;
    for (rules) |rule| {
        if (!rule.matchesHost(host_name.bytes)) continue;
        if (!rule.matchesPort(options.port)) continue;
        matched = rule;
        break;
    }
    const rule = matched orelse {
        resolved.close(host);
        recordDenial(.network, host_name.bytes);
        return denied(net.HostName.LookupError);
    };
    // Resolve into a private queue (big enough that the host never blocks
    // on it), note each address, then hand the results on.
    var buffer: [32]net.HostName.LookupResult = undefined;
    var private: Io.Queue(net.HostName.LookupResult) = .init(&buffer);
    const result = forward("netLookup")(u, host_name, &private, options);
    while (private.getOneUncancelable(host)) |item| {
        if (item == .address) s.resolved.add(item.address, rule.port);
        resolved.putOneUncancelable(host, item) catch break;
    } else |_| {}
    resolved.close(host);
    return result;
}

const vtable: Io.VTable = blk: {
    var v: Io.VTable = undefined;
    for (@typeInfo(Io.VTable).@"struct".fields) |field| @field(v, field.name) = forward(field.name);

    // Looking up and reading: the path must be inside the root (or allowed
    // by the read-only paths).
    v.dirOpenDir = dirOpenDir;
    v.dirStatFile = guardPath("dirStatFile", .lookup);
    v.dirAccess = guardPath("dirAccess", .lookup);
    v.dirReadLink = guardPath("dirReadLink", .lookup);
    v.dirRealPathFile = guardPath("dirRealPathFile", .lookup);
    v.dirOpenFile = dirOpenFile;
    v.processSetCurrentPath = processSetCurrentPath;

    // Changing: refused in a read-only sandbox, else confined to the root.
    v.dirCreateDir = guardPath("dirCreateDir", .write);
    v.dirCreateDirPath = guardPath("dirCreateDirPath", .write);
    v.dirCreateDirPathOpen = guardPath("dirCreateDirPathOpen", .write);
    v.dirCreateFile = guardPath("dirCreateFile", .write);
    v.dirCreateFileAtomic = guardPath("dirCreateFileAtomic", .write);
    v.dirDeleteFile = guardPath("dirDeleteFile", .write);
    v.dirDeleteDir = guardPath("dirDeleteDir", .write);
    v.dirSetFileOwner = guardPath("dirSetFileOwner", .write);
    v.dirSetFilePermissions = guardPath("dirSetFilePermissions", .write);
    v.dirSetTimestamps = guardPath("dirSetTimestamps", .write);
    v.dirRename = dirRename;
    v.dirRenamePreserve = dirRenamePreserve;
    v.dirHardLink = dirHardLink;
    v.dirSymLink = dirSymLink;
    v.fileHardLink = fileHardLink;
    // A handle opened for reading can still change its metadata.
    v.dirSetOwner = guardHandle("dirSetOwner");
    v.dirSetPermissions = guardHandle("dirSetPermissions");
    v.fileSetOwner = guardHandle("fileSetOwner");
    v.fileSetPermissions = guardHandle("fileSetPermissions");
    v.fileSetTimestamps = guardHandle("fileSetTimestamps");

    v.processSpawn = processSpawn;
    v.processSpawnPath = processSpawnPath;
    v.processReplace = processReplace;
    v.processReplacePath = processReplacePath;

    v.netLookup = netLookup;
    v.netConnectIp = guardAddress("netConnectIp");
    v.netListenIp = guardAddress("netListenIp");
    v.netBindIp = guardAddress("netBindIp");
    v.netListenUnix = netListenUnix;
    v.netConnectUnix = netConnectUnix;
    break :blk v;
};

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "normalize resolves dot segments without climbing above root" {
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("/a/c", try normalize("/a/./b/../c", &buffer));
    try testing.expectEqualStrings("/", try normalize("/../../..", &buffer));
    try testing.expectEqualStrings("/etc/passwd", try normalize("/srv/jail/../../etc//passwd", &buffer));
    try testing.expectEqualStrings("/", try normalize("/", &buffer));
}

test "isWithin compares whole path components" {
    try testing.expect(isWithin("/srv/jail", "/srv/jail"));
    try testing.expect(isWithin("/srv/jail/a/b", "/srv/jail"));
    try testing.expect(!isWithin("/srv/jailbreak", "/srv/jail"));
    try testing.expect(!isWithin("/srv", "/srv/jail"));
    try testing.expect(isWithin("/anything", "/"));
}

test "Rule.parse reads hosts, ports and IPv6 literals" {
    try testing.expectEqualDeep(Rule{ .host = "example.com" }, try Rule.parse("example.com"));
    try testing.expectEqualDeep(Rule{ .host = "localhost", .port = 8080 }, try Rule.parse("localhost:8080"));
    try testing.expectEqualDeep(Rule{ .host = "::1", .port = 443 }, try Rule.parse("[::1]:443"));
    try testing.expectEqualDeep(Rule{ .host = "::1" }, try Rule.parse("::1"));
    try testing.expectError(error.InvalidRule, Rule.parse(""));
    try testing.expectError(error.InvalidRule, Rule.parse("host:http"));
    try testing.expectError(error.InvalidRule, Rule.parse("[::1"));
}

test "hostAllowed matches names, wildcards and ports" {
    const rules = [_]Rule{ .{ .host = "api.example.com", .port = 443 }, .{ .host = "*.internal" }, .{ .host = "LocalHost" } };
    try testing.expect(hostAllowed(&rules, "api.example.com", 443));
    try testing.expect(!hostAllowed(&rules, "api.example.com", 80));
    try testing.expect(hostAllowed(&rules, "db.internal", 5432));
    try testing.expect(!hostAllowed(&rules, "internal", 5432));
    try testing.expect(hostAllowed(&rules, "localhost", null));
    try testing.expect(!hostAllowed(&rules, "example.com", null));
    try testing.expect(hostAllowed(&.{.{ .host = "*" }}, "anything", 1));
    try testing.expect(!hostAllowed(&.{}, "localhost", null));
}

test "Policy levels imply the restrictions documented for $SAFE" {
    try testing.expect(!(Policy{}).active());
    try testing.expect((Policy{ .safe_level = 1 }).active());
    try testing.expect(!(Policy{ .safe_level = 1 }).readOnly());
    try testing.expect((Policy{ .safe_level = 2 }).readOnly());
    try testing.expect((Policy{ .safe_level = 2 }).noProcesses());
    try testing.expect((Policy{ .safe_level = 2 }).networkRules() == null);
    try testing.expectEqual(@as(usize, 0), (Policy{ .safe_level = 3 }).networkRules().?.len);
    try testing.expect((Policy{ .sandbox = true }).readOnly());
    try testing.expect(!(Policy{ .sandbox = true, .writable = true }).readOnly());
    try testing.expectEqual(@as(usize, 0), (Policy{ .sandbox = true }).networkRules().?.len);
}

test "the wrapped Io refuses writes, processes and connections in a sandbox" {
    var s: State = .{};
    s.set(.{ .sandbox = true });
    const io = s.io(testing.io);
    const cwd = Io.Dir.cwd();

    try testing.expectError(error.AccessDenied, cwd.createFile(io, "fola-sandbox-should-not-exist", .{}));
    const denial = takeDenial().?;
    try testing.expectEqual(Denial.Kind.write, denial.kind);
    try testing.expectEqualStrings("fola-sandbox-should-not-exist", denial.detail());
    try testing.expectError(error.AccessDenied, cwd.deleteFile(io, "build.zig"));
    try testing.expectEqual(Denial.Kind.write, takeDenial().?.kind);

    // Reading is still allowed without a root.
    _ = try cwd.statFile(io, "build.zig", .{});
    try testing.expect(takeDenial() == null);

    const address: net.IpAddress = .{ .ip4 = .loopback(1) };
    try testing.expectError(error.AccessDenied, address.connect(io, .{ .mode = .stream }));
    try testing.expectEqual(Denial.Kind.network, takeDenial().?.kind);

    try testing.expectError(error.AccessDenied, std.process.spawn(io, .{ .argv = &.{"true"} }));
    const process_denial = takeDenial().?;
    try testing.expectEqual(Denial.Kind.process, process_denial.kind);
    try testing.expectEqualStrings("true", process_denial.detail());
}

test "the wrapped Io confines paths to the root, through .. and symlinks" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "jail/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "jail/inside.txt", .data = "in" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "out" });
    try tmp.dir.symLink(io, "../outside.txt", "jail/escape", .{});

    const root = try tmp.dir.realPathFileAlloc(io, "jail", testing.allocator);
    defer testing.allocator.free(root);
    const outside = try tmp.dir.realPathFileAlloc(io, "outside.txt", testing.allocator);
    defer testing.allocator.free(outside);

    var s: State = .{};
    s.set(.{ .sandbox = true, .writable = true, .root = root });
    const jailed = s.io(io);
    const cwd = Io.Dir.cwd();

    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const inside_path = try std.fmt.bufPrint(&path_buffer, "{s}/inside.txt", .{root});
    const contents = try cwd.readFileAlloc(jailed, inside_path, testing.allocator, .limited(64));
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("in", contents);

    try testing.expectError(error.AccessDenied, cwd.readFileAlloc(jailed, outside, testing.allocator, .limited(64)));
    try testing.expectEqual(Denial.Kind.outside_root, takeDenial().?.kind);

    var dotdot_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const dotdot = try std.fmt.bufPrint(&dotdot_buffer, "{s}/sub/../../outside.txt", .{root});
    try testing.expectError(error.AccessDenied, cwd.readFileAlloc(jailed, dotdot, testing.allocator, .limited(64)));
    try testing.expectEqualStrings(outside, takeDenial().?.detail());

    var link_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buffer, "{s}/escape", .{root});
    try testing.expectError(error.AccessDenied, cwd.readFileAlloc(jailed, link, testing.allocator, .limited(64)));
    try testing.expectEqualStrings(outside, takeDenial().?.detail());

    // Writable inside the root, not outside it.
    var new_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const new_path = try std.fmt.bufPrint(&new_buffer, "{s}/sub/new.txt", .{root});
    const created = try cwd.createFile(jailed, new_path, .{});
    created.close(jailed);
    try cwd.deleteFile(jailed, new_path);
    try testing.expectError(error.AccessDenied, cwd.deleteFile(jailed, outside));
    try tmp.dir.access(io, "outside.txt", .{});
}

/// Expect `result` to be an error the sandbox raised, recording a `kind` denial.
fn expectDenied(kind: Denial.Kind, result: anytype) !void {
    if (result) |_| return error.TestExpectedError else |_| {}
    const denial = takeDenial() orelse return error.TestExpectedDenial;
    try testing.expectEqual(kind, denial.kind);
}

test "the wrapped Io confines renames, links, directories and processes to the root" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "jail/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "jail/a.txt", .data = "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "out" });
    const root = try tmp.dir.realPathFileAlloc(io, "jail", testing.allocator);
    defer testing.allocator.free(root);
    const outside = try tmp.dir.realPathFileAlloc(io, "outside.txt", testing.allocator);
    defer testing.allocator.free(outside);
    const parent = std.fs.path.dirname(root).?;

    var s: State = .{};
    s.set(.{ .sandbox = true, .writable = true, .root = root });
    const jailed = s.io(io);
    const cwd = Io.Dir.cwd();
    const a = testing.allocator;

    const a_path = try std.fmt.allocPrint(a, "{s}/a.txt", .{root});
    defer a.free(a_path);
    const b_path = try std.fmt.allocPrint(a, "{s}/b.txt", .{root});
    defer a.free(b_path);
    const c_path = try std.fmt.allocPrint(a, "{s}/c.txt", .{root});
    defer a.free(c_path);
    const link_path = try std.fmt.allocPrint(a, "{s}/sub/link", .{root});
    defer a.free(link_path);
    const escape_path = try std.fmt.allocPrint(a, "{s}/escape", .{root});
    defer a.free(escape_path);
    const moved_out = try std.fmt.allocPrint(a, "{s}/moved.txt", .{parent});
    defer a.free(moved_out);
    const sub_path = try std.fmt.allocPrint(a, "{s}/sub", .{root});
    defer a.free(sub_path);

    // Inside the root, renames and links work, and a relative symlink
    // target is resolved against the link's own directory.
    try cwd.rename(a_path, cwd, b_path, jailed);
    try testing.expect(takeDenial() == null);
    try cwd.hardLink(b_path, cwd, a_path, jailed, .{});
    try cwd.symLink(jailed, "../b.txt", link_path, .{});
    try testing.expect(takeDenial() == null);
    var sub = try cwd.openDir(jailed, sub_path, .{});
    sub.close(jailed);

    // Anything that would reach outside it is refused.
    try expectDenied(.outside_root, cwd.rename(b_path, cwd, moved_out, jailed));
    try expectDenied(.outside_root, cwd.hardLink(outside, cwd, c_path, jailed, .{}));
    try expectDenied(.outside_root, cwd.symLink(jailed, "../outside.txt", escape_path, .{}));
    try expectDenied(.outside_root, cwd.symLink(jailed, outside, escape_path, .{}));
    try expectDenied(.outside_root, cwd.openDir(jailed, parent, .{}));
    try expectDenied(.outside_root, std.process.setCurrentPath(jailed, parent));
    {
        const file = try cwd.openFile(jailed, a_path, .{});
        defer file.close(jailed);
        try expectDenied(.outside_root, file.hardLink(jailed, cwd, moved_out, .{}));
    }
    try tmp.dir.access(io, "outside.txt", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "moved.txt", .{}));

    // Sandbox mode refuses processes and Unix sockets as well.
    try expectDenied(.process, std.process.spawnPath(jailed, cwd, .{ .argv = &.{"true"} }));
    const socket_path = try std.fmt.allocPrint(a, "{s}/fola.sock", .{root});
    defer a.free(socket_path);
    const unix = try net.UnixAddress.init(socket_path);
    try expectDenied(.network, unix.listen(jailed, .{}));
    try expectDenied(.network, unix.connect(jailed));
}

test "the wrapped Io refuses changes through open handles in a read-only sandbox" {
    var s: State = .{};
    s.set(.{ .sandbox = true });
    const io = s.io(testing.io);
    const cwd = Io.Dir.cwd();
    const file = try cwd.openFile(io, "build.zig", .{});
    defer file.close(io);
    try expectDenied(.write, file.setPermissions(io, .fromMode(0o644)));
    var dir = try cwd.openDir(io, "src", .{});
    defer dir.close(io);
    try expectDenied(.write, dir.setPermissions(io, .fromMode(0o755)));
}

test "the network allow list matches localhost and IP literals by address and port" {
    var s: State = .{};
    const rules = [_]Rule{ .{ .host = "localhost", .port = 9 }, .{ .host = "10.1.2.3" } };
    s.set(.{ .network = .{ .rules = &rules } });
    const io = s.io(testing.io);

    // `localhost` names both loopback addresses; the port must match.
    const v4: net.IpAddress = .{ .ip4 = .loopback(10) };
    try expectDenied(.network, v4.connect(io, .{ .mode = .stream }));
    const v6_wrong_port: net.IpAddress = .{ .ip6 = .loopback(10) };
    try expectDenied(.network, v6_wrong_port.connect(io, .{ .mode = .stream }));
    // Allowed through to the OS, which then fails or refuses it however it
    // does: the sandbox records no denial.
    const v6: net.IpAddress = .{ .ip6 = .loopback(9) };
    if (v6.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
    try testing.expect(takeDenial() == null);

    // An IP literal rule matches that address only, on any port.
    const other: net.IpAddress = try .parse("10.1.2.4", 80);
    try expectDenied(.network, other.connect(io, .{ .mode = .stream }));
    const other_v6: net.IpAddress = try .parse("::2", 80);
    try expectDenied(.network, other_v6.connect(io, .{ .mode = .stream }));
}

test "read-only paths expose source files to require, and nothing else" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "jail");
    try tmp.dir.createDirPath(io, "lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/helper.rb", .data = "1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/data.txt", .data = "2" });
    const root = try tmp.dir.realPathFileAlloc(io, "jail", testing.allocator);
    defer testing.allocator.free(root);
    const lib = try tmp.dir.realPathFileAlloc(io, "lib", testing.allocator);
    defer testing.allocator.free(lib);

    var s: State = .{};
    s.set(.{ .sandbox = true, .root = root, .read_only = &.{lib} });
    const jailed = s.io(io);
    const cwd = Io.Dir.cwd();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;

    const helper = try std.fmt.bufPrint(&buffer, "{s}/helper.rb", .{lib});
    const source = try cwd.readFileAlloc(jailed, helper, testing.allocator, .limited(8));
    testing.allocator.free(source);
    _ = try cwd.statFile(jailed, try std.fmt.bufPrint(&buffer, "{s}/data.txt", .{lib}), .{});
    try testing.expectError(error.AccessDenied, cwd.readFileAlloc(jailed, try std.fmt.bufPrint(&buffer, "{s}/data.txt", .{lib}), testing.allocator, .limited(8)));
    try testing.expectError(error.AccessDenied, cwd.createFile(jailed, try std.fmt.bufPrint(&buffer, "{s}/new.rb", .{lib}), .{}));
}

test "the network allow list admits listed hosts and literal addresses only" {
    var s: State = .{};
    const rules = [_]Rule{.{ .host = "127.0.0.1", .port = 9 }};
    s.set(.{ .network = .{ .rules = &rules } });
    try testing.expect(s.allowsHost("127.0.0.1", 9));
    try testing.expect(!s.allowsHost("127.0.0.1", 10));
    try testing.expect(!s.allowsHost("example.com", null));

    const io = s.io(testing.io);
    const refused: net.IpAddress = .{ .ip4 = .loopback(10) };
    try testing.expectError(error.AccessDenied, refused.connect(io, .{ .mode = .stream }));
    try testing.expectEqualStrings("127.0.0.1:10", takeDenial().?.detail());

    var results_buffer: [16]net.HostName.LookupResult = undefined;
    var results: Io.Queue(net.HostName.LookupResult) = .init(&results_buffer);
    const name: net.HostName = try .init("example.com");
    try testing.expectError(error.UnknownHostName, name.lookup(io, &results, .{ .port = 80 }));
    try testing.expectEqualStrings("example.com", takeDenial().?.detail());
}

test "an allowed host name admits the addresses it resolves to" {
    var s: State = .{};
    const rules = [_]Rule{.{ .host = "localhost" }};
    s.set(.{ .sandbox = true, .network = .{ .rules = &rules } });
    const io = s.io(testing.io);

    // `localhost` names the loopback addresses without a lookup.
    const loopback: net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try loopback.listen(io, .{});
    defer server.deinit(io);
    try testing.expect(takeDenial() == null);
    const other: net.IpAddress = try .parse("10.0.0.1", 80);
    try testing.expectError(error.AccessDenied, other.connect(io, .{ .mode = .stream }));

    // A name that resolves is remembered along with its addresses.
    var results_buffer: [16]net.HostName.LookupResult = undefined;
    var results: Io.Queue(net.HostName.LookupResult) = .init(&results_buffer);
    const name: net.HostName = try .init("localhost");
    name.lookup(io, &results, .{ .port = 80 }) catch return error.SkipZigTest; // no resolver here
    var saw_address = false;
    while (results.getOneUncancelable(io)) |item| {
        if (item == .address) {
            saw_address = true;
            try testing.expect(s.checkAddress(&item.address));
        }
    } else |_| {}
    try testing.expect(saw_address);
}
