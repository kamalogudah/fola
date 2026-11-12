//! Thin networking wrappers backing the `TCPSocket`, `TCPServer`,
//! `UDPSocket`, and `Socket` builtin classes.
//!
//! Host resolution, address formatting, and the `Errno` mapping are pure
//! and unit-tested directly from this file; the socket calls take an
//! explicit `std.Io` (mirrors `file.zig`'s split between OS wrappers here
//! and dispatch in `eval.zig`). Sockets are identified by their raw
//! handle, so the evaluator can keep one in an object's ivars and rebuild
//! the `std.Io.net` wrapper around it on each call.

const std = @import("std");

const Io = std.Io;
const net = std.Io.net;
const is_wasi = @import("builtin").os.tag == .wasi;

/// The longest host name `hostname` returns.
pub const host_name_max = if (is_wasi) 255 else std.posix.HOST_NAME_MAX;

/// An IPv4 or IPv6 address with port.
pub const IpAddress = net.IpAddress;
/// An OS socket descriptor.
pub const Handle = net.Socket.Handle;

/// Ruby's `Socket::AF_INET`/`AF_INET6`/`SOCK_STREAM`/... values (Linux).
pub const af_inet: i64 = 2;
/// `Socket::AF_INET6`.
pub const af_inet6: i64 = 10;
/// `Socket::SOCK_STREAM`.
pub const sock_stream: i64 = 1;
/// `Socket::SOCK_DGRAM`.
pub const sock_dgram: i64 = 2;
/// `Socket::IPPROTO_TCP`.
pub const ipproto_tcp: i64 = 6;
/// `Socket::IPPROTO_UDP`.
pub const ipproto_udp: i64 = 17;

//------------------------------------------------------------------------------
// Addresses
//------------------------------------------------------------------------------

/// An address family.
pub const Family = enum {
    ip4,
    ip6,

    /// `family` as a Ruby address-family number (`Socket::AF_INET`, ...),
    /// or `null` when it's neither IPv4 nor IPv6.
    pub fn fromConstant(family: i64) ?Family {
        return switch (family) {
            af_inet => .ip4,
            af_inet6 => .ip6,
            else => null,
        };
    }

    /// The name Ruby reports as the first element of `addr`/`peeraddr`.
    pub fn rubyName(f: Family) []const u8 {
        return switch (f) {
            .ip4 => "AF_INET",
            .ip6 => "AF_INET6",
        };
    }
};

/// The family of `address`.
pub fn familyOf(address: IpAddress) Family {
    return switch (address) {
        .ip4 => .ip4,
        .ip6 => .ip6,
    };
}

/// The wildcard address of `family` (`0.0.0.0` or `::`) on `port`.
pub fn unspecified(family: Family, port: u16) IpAddress {
    return switch (family) {
        .ip4 => .{ .ip4 = .unspecified(port) },
        .ip6 => .{ .ip6 = .unspecified(port) },
    };
}

/// Why a host name couldn't be resolved to an address.
pub const ResolveError = error{UnknownHostName} || net.HostName.LookupError || net.HostName.ValidateError;

/// The address for `host` and `port`: an IP literal, `""` (the wildcard
/// address, as for `TCPServer.new("", port)`), `"localhost"` (always the
/// IPv4 loopback, so it never depends on `/etc/hosts`), or a host name
/// resolved through DNS, preferring `family` when given.
pub fn resolve(io: Io, host: []const u8, port: u16, family: ?Family) ResolveError!IpAddress {
    if (literalAddress(host, port, family)) |address| return address;
    const host_name = try net.HostName.init(host);
    var results_buffer: [16]net.HostName.LookupResult = undefined;
    var results: Io.Queue(net.HostName.LookupResult) = .init(&results_buffer);
    try host_name.lookup(io, &results, .{ .port = port, .family = if (family) |f| switch (f) {
        .ip4 => .ip4,
        .ip6 => .ip6,
    } else null });
    while (results.getOneUncancelable(io)) |result| switch (result) {
        .address => |address| return address,
        .canonical_name => {},
    } else |err| switch (err) {
        error.Closed => return error.UnknownHostName,
    }
}

/// `host` as an address without touching the network, or `null` when it
/// needs a DNS lookup.
pub fn literalAddress(host: []const u8, port: u16, family: ?Family) ?IpAddress {
    if (host.len == 0) return unspecified(family orelse .ip4, port);
    if (std.ascii.eqlIgnoreCase(host, "localhost")) {
        return if (family == .ip6) .{ .ip6 = .loopback(port) } else .{ .ip4 = .loopback(port) };
    }
    return IpAddress.parse(host, port) catch null;
}

/// The numeric host part of `address` (`"127.0.0.1"`, `"::1"`), without
/// the port or any brackets.
pub fn hostString(allocator: std.mem.Allocator, address: IpAddress) error{OutOfMemory}![]const u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    switch (address) {
        .ip4 => |ip4| out.writer.print("{d}.{d}.{d}.{d}", .{ ip4.bytes[0], ip4.bytes[1], ip4.bytes[2], ip4.bytes[3] }) catch return error.OutOfMemory,
        .ip6 => |ip6| {
            var copy = ip6;
            copy.port = 0;
            copy.format(&out.writer) catch return error.OutOfMemory;
            // `Ip6Address.format` writes `[host]:port`; keep only the host.
            const written = out.written();
            const end = std.mem.lastIndexOfScalar(u8, written, ']') orelse written.len;
            const host = try allocator.dupe(u8, written[1..end]);
            out.deinit();
            return host;
        },
    }
    return out.toOwnedSlice();
}

//------------------------------------------------------------------------------
// Errors
//------------------------------------------------------------------------------

/// The Ruby exception a networking failure surfaces as.
pub const Errno = struct { class_name: []const u8, message: []const u8 };

/// The Ruby exception class and message for a networking failure.
pub fn errnoFor(err: anyerror) Errno {
    return switch (err) {
        error.ConnectionRefused => .{ .class_name = "Errno::ECONNREFUSED", .message = "Connection refused" },
        error.ConnectionResetByPeer => .{ .class_name = "Errno::ECONNRESET", .message = "Connection reset by peer" },
        error.ConnectionAborted => .{ .class_name = "Errno::ECONNABORTED", .message = "Software caused connection abort" },
        error.AddressInUse => .{ .class_name = "Errno::EADDRINUSE", .message = "Address already in use" },
        error.AddressUnavailable => .{ .class_name = "Errno::EADDRNOTAVAIL", .message = "Cannot assign requested address" },
        error.AddressFamilyUnsupported => .{ .class_name = "Errno::EAFNOSUPPORT", .message = "Address family not supported by protocol" },
        error.HostUnreachable => .{ .class_name = "Errno::EHOSTUNREACH", .message = "No route to host" },
        error.NetworkUnreachable => .{ .class_name = "Errno::ENETUNREACH", .message = "Network is unreachable" },
        error.NetworkDown => .{ .class_name = "Errno::ENETDOWN", .message = "Network is down" },
        error.Timeout => .{ .class_name = "Errno::ETIMEDOUT", .message = "Connection timed out" },
        error.SocketUnconnected => .{ .class_name = "Errno::ENOTCONN", .message = "Transport endpoint is not connected" },
        error.AccessDenied => .{ .class_name = "Errno::EACCES", .message = "Permission denied" },
        error.MessageOversize => .{ .class_name = "Errno::EMSGSIZE", .message = "Message too long" },
        error.ProcessFdQuotaExceeded => .{ .class_name = "Errno::EMFILE", .message = "Too many open files" },
        error.UnknownHostName,
        error.NameTooLong,
        error.InvalidHostName,
        error.NoAddressReturned,
        error.NameServerFailure,
        => .{ .class_name = "SocketError", .message = "getaddrinfo: Name or service not known" },
        else => .{ .class_name = "SocketError", .message = @errorName(err) },
    };
}

//------------------------------------------------------------------------------
// Sockets
//------------------------------------------------------------------------------

/// A connected TCP stream to `address`.
pub fn connect(io: Io, address: IpAddress) IpAddress.ConnectError!net.Socket {
    const stream = try address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    return stream.socket;
}

/// A TCP listening socket bound to `address`; its `address` carries the
/// port the kernel picked when `address`'s port is `0`.
pub fn listen(io: Io, address: IpAddress, backlog: u31) IpAddress.ListenError!net.Socket {
    const server = try address.listen(io, .{ .kernel_backlog = backlog, .reuse_address = true });
    return server.socket;
}

/// Block until a client connects to the listening socket `handle`; the
/// result's `address` is the client's.
pub fn accept(io: Io, handle: Handle) net.Server.AcceptError!net.Socket {
    var server: net.Server = .{ .socket = .{ .handle = handle, .address = undefined }, .options = undefined };
    const stream = try server.accept(io);
    return stream.socket;
}

/// A UDP socket bound to `address`.
pub fn bindUdp(io: Io, address: IpAddress) IpAddress.BindError!net.Socket {
    return address.bind(io, .{ .mode = .dgram, .protocol = .udp });
}

/// Close a socket.
pub fn close(io: Io, handle: Handle) void {
    io.vtable.netClose(io.userdata, (&handle)[0..1]);
}

/// `BasicSocket#shutdown`/`close_read`/`close_write`: stop reading, writing
/// or both, while keeping the descriptor open.
pub fn shutdown(io: Io, handle: Handle, how: net.ShutdownHow) net.ShutdownError!void {
    io.vtable.netShutdown(io.userdata, handle, how) catch |err| switch (err) {
        // macOS (XNU) refuses `SHUT_RDWR` with ENOTCONN once the peer's FIN
        // has already closed the read side; shut the write side, which is
        // all that is left, so `shutdown` behaves as on Linux.
        error.SocketUnconnected => if (how == .both)
            io.vtable.netShutdown(io.userdata, handle, .send) catch return err
        else
            return err,
        else => return err,
    };
}

/// Read whatever is available (blocking until something is) into `buffer`;
/// `0` means the peer closed the connection.
pub fn read(io: Io, handle: Handle, buffer: []u8) net.Stream.Reader.Error!usize {
    var data: [1][]u8 = .{buffer};
    return io.vtable.netRead(io.userdata, handle, &data);
}

/// Write all of `bytes`, looping over short writes.
pub fn writeAll(io: Io, handle: Handle, bytes: []const u8) net.Stream.Writer.Error!void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = try io.vtable.netWrite(io.userdata, handle, rest, &.{""}, 1);
        rest = rest[n..];
    }
}

/// Send `data` as one datagram to `dest`.
pub fn sendTo(io: Io, handle: Handle, dest: IpAddress, data: []const u8) net.Socket.SendError!void {
    const socket: net.Socket = .{ .handle = handle, .address = undefined };
    return socket.send(io, &dest, data);
}

/// A received datagram: its bytes (a prefix of the caller's buffer) and the
/// sender's address.
pub const Datagram = struct { data: []u8, from: IpAddress };

/// Block for one datagram, truncated to `buffer.len` bytes.
pub fn receive(io: Io, handle: Handle, buffer: []u8) net.Socket.ReceiveError!Datagram {
    const socket: net.Socket = .{ .handle = handle, .address = undefined };
    const message = try socket.receive(io, buffer);
    return .{ .data = message.data, .from = message.from };
}

/// The local address a socket is bound to (`getsockname`).
pub fn localAddress(handle: Handle) error{Unexpected}!IpAddress {
    if (is_wasi) return error.Unexpected;
    var storage: std.posix.sockaddr.storage = undefined;
    var len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
    const rc = std.posix.system.getsockname(handle, @ptrCast(&storage), &len);
    if (std.posix.errno(rc) != .SUCCESS) return error.Unexpected;
    return fromSockaddr(&storage);
}

fn fromSockaddr(storage: *const std.posix.sockaddr.storage) error{Unexpected}!IpAddress {
    switch (storage.family) {
        std.posix.AF.INET => {
            const in: *const std.posix.sockaddr.in = @ptrCast(@alignCast(storage));
            return .{ .ip4 = .{ .bytes = @bitCast(in.addr), .port = std.mem.bigToNative(u16, in.port) } };
        },
        std.posix.AF.INET6 => {
            const in6: *const std.posix.sockaddr.in6 = @ptrCast(@alignCast(storage));
            return .{ .ip6 = .{ .bytes = in6.addr, .port = std.mem.bigToNative(u16, in6.port), .flow = in6.flowinfo } };
        },
        else => return error.Unexpected,
    }
}

/// `Socket.gethostname`.
pub fn hostname(buffer: *[host_name_max]u8) error{Unexpected}![]const u8 {
    // WASI has no host name; report the conventional local one.
    if (is_wasi) {
        @memcpy(buffer[0..9], "localhost");
        return buffer[0..9];
    }
    return std.posix.gethostname(buffer) catch error.Unexpected;
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "literalAddress: IP literals, the wildcard, and localhost need no lookup" {
    const v4 = literalAddress("127.0.0.1", 80, null).?;
    try testing.expectEqual(@as(u16, 80), v4.getPort());
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &v4.ip4.bytes);
    try testing.expect(literalAddress("::1", 1, null).? == .ip6);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, &literalAddress("", 9, null).?.ip4.bytes);
    try testing.expect(literalAddress("", 9, .ip6).? == .ip6);
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &literalAddress("LOCALHOST", 1, null).?.ip4.bytes);
    try testing.expect(literalAddress("localhost", 1, .ip6).? == .ip6);
    try testing.expectEqual(@as(?IpAddress, null), literalAddress("example.com", 1, null));
}

test "resolve: literal hosts resolve without a lookup, invalid names fail" {
    const address = try resolve(testing.io, "localhost", 8080, null);
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &address.ip4.bytes);
    try testing.expectEqual(@as(u16, 8080), address.getPort());
    try testing.expectError(error.InvalidHostName, resolve(testing.io, "not a host!", 80, null));
}

test "hostString: formats the host part without the port" {
    const a = testing.allocator;
    const v4 = try hostString(a, literalAddress("10.0.0.7", 443, null).?);
    defer a.free(v4);
    try testing.expectEqualStrings("10.0.0.7", v4);
    const v6 = try hostString(a, literalAddress("::1", 443, null).?);
    defer a.free(v6);
    try testing.expectEqualStrings("::1", v6);
}

test "Family: Ruby constants and names" {
    try testing.expectEqual(Family.ip4, Family.fromConstant(af_inet).?);
    try testing.expectEqual(Family.ip6, Family.fromConstant(af_inet6).?);
    try testing.expectEqual(@as(?Family, null), Family.fromConstant(99));
    try testing.expectEqualStrings("AF_INET6", Family.ip6.rubyName());
}

test "errnoFor: maps Zig errors to Ruby exceptions" {
    try testing.expectEqualStrings("Errno::ECONNREFUSED", errnoFor(error.ConnectionRefused).class_name);
    try testing.expectEqualStrings("Errno::EADDRINUSE", errnoFor(error.AddressInUse).class_name);
    try testing.expectEqualStrings("SocketError", errnoFor(error.UnknownHostName).class_name);
}

test "TCP over loopback: listen, connect, accept, and exchange data" {
    const io = testing.io;
    const server = try listen(io, literalAddress("127.0.0.1", 0, null).?, 1);
    defer close(io, server.handle);
    const port = server.address.getPort();
    try testing.expect(port != 0);

    const client = try connect(io, literalAddress("127.0.0.1", port, null).?);
    defer close(io, client.handle);
    const conn = try accept(io, server.handle);
    defer close(io, conn.handle);
    try testing.expectEqual(client.address.getPort(), conn.address.getPort());
    try testing.expectEqual(port, (try localAddress(conn.handle)).getPort());

    try writeAll(io, client.handle, "ping");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("ping", buf[0..try read(io, conn.handle, &buf)]);
    try writeAll(io, conn.handle, "pong");
    try testing.expectEqualStrings("pong", buf[0..try read(io, client.handle, &buf)]);
    try shutdown(io, client.handle, .send);
    try testing.expectEqual(@as(usize, 0), try read(io, conn.handle, &buf));
}

test "UDP over loopback: bind, send, and receive" {
    const io = testing.io;
    const receiver = try bindUdp(io, literalAddress("127.0.0.1", 0, null).?);
    defer close(io, receiver.handle);
    const sender = try bindUdp(io, literalAddress("127.0.0.1", 0, null).?);
    defer close(io, sender.handle);

    try sendTo(io, sender.handle, receiver.address, "hello");
    var buf: [16]u8 = undefined;
    const got = try receive(io, receiver.handle, &buf);
    try testing.expectEqualStrings("hello", got.data);
    try testing.expectEqual(sender.address.getPort(), got.from.getPort());
}
