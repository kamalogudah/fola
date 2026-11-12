//! Standalone native executables: `folac` (or `fola build`) copies a
//! prebuilt native runtime, `fola-runtime` (see `native_main.zig`), and
//! appends the program to it as a trailer:
//!
//!   [runtime executable][payload][payload length: u64 LE][trailer_magic]
//!
//! The payload is the one WebAssembly bundles carry (`wasm.encodePayload`:
//! the script's name and source). Executable loaders ignore bytes past the
//! end of the image, so the result runs as the runtime did; at startup the
//! runtime reads the end of its own file and, finding the trailer, runs the
//! program instead of reading its arguments.
//!
//! Runtimes are prebuilt per target (`zig build runtimes`), which is what
//! makes cross-compilation cheap: building for another OS or CPU is picking
//! another runtime, with no C toolchain needed when compiling a program.
const std = @import("std");
const builtin = @import("builtin");
const wasm = @import("wasm.zig");

/// The last bytes of a bundled executable.
pub const trailer_magic = "FOLAEXE\x01";
/// What follows the payload: its length, then the magic.
pub const trailer_len = 8 + trailer_magic.len;

pub const Format = enum {
    elf,
    macho,
    pe,

    /// The executable format of `bytes`, from its magic number.
    pub fn detect(bytes: []const u8) ?Format {
        if (bytes.len < 4) return null;
        if (std.mem.eql(u8, bytes[0..4], "\x7fELF")) return .elf;
        if (std.mem.eql(u8, bytes[0..2], "MZ")) return .pe;
        const magic = std.mem.readInt(u32, bytes[0..4], .little);
        return switch (magic) {
            0xfeedfacf, 0xfeedface, 0xcffaedfe, 0xcefaedfe => .macho,
            else => null,
        };
    }
};

pub const Error = error{
    /// Not an ELF, Mach-O or PE executable.
    NotAnExecutable,
    /// Already carries a program (it is a bundle, not a bare runtime).
    AlreadyBundled,
    OutOfMemory,
};

/// Whether `bytes` (a whole file, or at least its end) ends with a trailer.
pub fn hasTrailer(bytes: []const u8) bool {
    return bytes.len >= trailer_len and std.mem.eql(u8, bytes[bytes.len - trailer_magic.len ..], trailer_magic);
}

/// What `bundle` appends to a runtime to make it run `source`.
pub fn trailer(allocator: std.mem.Allocator, name: []const u8, source: []const u8) error{OutOfMemory}![]u8 {
    const payload = try wasm.encodePayload(allocator, name, source);
    defer allocator.free(payload);
    const out = try allocator.alloc(u8, payload.len + trailer_len);
    @memcpy(out[0..payload.len], payload);
    std.mem.writeInt(u64, out[payload.len..][0..8], payload.len, .little);
    @memcpy(out[payload.len + 8 ..], trailer_magic);
    return out;
}

/// A standalone executable running `source` (named `name`, for messages
/// and `$0`), from the bare runtime executable `runtime`.
pub fn bundle(allocator: std.mem.Allocator, runtime: []const u8, name: []const u8, source: []const u8) Error![]u8 {
    _ = Format.detect(runtime) orelse return error.NotAnExecutable;
    if (hasTrailer(runtime)) return error.AlreadyBundled;
    const tail = try trailer(allocator, name, source);
    defer allocator.free(tail);
    const out = try allocator.alloc(u8, runtime.len + tail.len);
    @memcpy(out[0..runtime.len], runtime);
    @memcpy(out[runtime.len..], tail);
    return out;
}

/// Where the payload sits in a file of `file_len` bytes ending with
/// `tail` (its last `trailer_len` bytes), or null without a trailer.
pub fn payloadRange(file_len: u64, tail: *const [trailer_len]u8) error{InvalidPayload}!?struct { offset: u64, len: u64 } {
    if (!std.mem.eql(u8, tail[8..], trailer_magic)) return null;
    const len = std.mem.readInt(u64, tail[0..8], .little);
    if (len > file_len - trailer_len) return error.InvalidPayload;
    return .{ .offset = file_len - trailer_len - len, .len = len };
}

/// A target `folac` builds for: a runtime directory (a Zig target triple)
/// and what its executables look like.
pub const Target = struct {
    /// The Zig target triple, which names the runtime's directory.
    triple: []const u8,
    /// Whether the executable needs nothing but the kernel (no libc).
    static: bool,
    exe_suffix: []const u8 = "",

    /// The executable format the target's loader expects.
    pub fn format(t: Target) Format {
        if (std.mem.indexOf(u8, t.triple, "-macos") != null) return .macho;
        if (std.mem.indexOf(u8, t.triple, "-windows") != null) return .pe;
        return .elf;
    }
};

/// The native targets runtimes are built for (`zig build runtimes
/// -Druntime-targets=all`).
pub const targets = [_]Target{
    .{ .triple = "x86_64-linux-gnu", .static = false },
    .{ .triple = "x86_64-linux-musl", .static = true },
    .{ .triple = "aarch64-linux-gnu", .static = false },
    .{ .triple = "aarch64-linux-musl", .static = true },
    .{ .triple = "x86_64-macos", .static = false },
    .{ .triple = "aarch64-macos", .static = false },
};

pub const ResolveError = error{
    /// Not a target folac knows.
    UnknownTarget,
    /// `--static` for a target that can't link statically (macOS, where
    /// every program links libSystem).
    StaticUnsupported,
};

/// The runtime target for `name` (`x86_64-linux`, `aarch64-macos`, a full
/// triple such as `x86_64-linux-musl`, or `native`), linked statically when
/// `static`. On Linux, static picks the musl runtime, which needs no libc
/// at all; otherwise it is the glibc one.
pub fn resolve(name: []const u8, static: bool) ResolveError!Target {
    const wanted = if (std.mem.eql(u8, name, "native")) hostName() else name;
    for (targets) |t| {
        if (std.mem.eql(u8, t.triple, wanted)) {
            if (static and !t.static) {
                if (std.mem.indexOf(u8, t.triple, "-linux-") == null) return error.StaticUnsupported;
                break;
            }
            return t;
        }
    }
    // `arch-os`: the libc follows from `static`.
    var parts = std.mem.splitScalar(u8, wanted, '-');
    const arch = parts.next() orelse return error.UnknownTarget;
    const os = parts.next() orelse return error.UnknownTarget;
    const abi = parts.next();
    for (targets) |t| {
        var tp = std.mem.splitScalar(u8, t.triple, '-');
        if (!std.mem.eql(u8, tp.next().?, arch) or !std.mem.eql(u8, tp.next().?, os)) continue;
        if (abi != null and !static) continue;
        if (t.static == static) return t;
        if (static and std.mem.eql(u8, os, "macos")) return error.StaticUnsupported;
    }
    return error.UnknownTarget;
}

/// This machine's `arch-os`.
pub fn hostName() []const u8 {
    return @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag);
}

/// The runtime file's name: `fola-runtime`, or `fola-runtime-debug` for
/// the unoptimized build that keeps its symbols.
pub fn runtimeName(release: bool) []const u8 {
    return if (release) "fola-runtime" else "fola-runtime-debug";
}

test "native: a bundle is the runtime plus a trailer the runtime can find" {
    const gpa = std.testing.allocator;
    const runtime = "\x7fELF....machine code....";
    const out = try bundle(gpa, runtime, "app.fola", "puts 1\n");
    defer gpa.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, runtime));
    try std.testing.expect(hasTrailer(out));
    const range = (try payloadRange(out.len, out[out.len - trailer_len ..][0..trailer_len])).?;
    try std.testing.expectEqual(@as(u64, runtime.len), range.offset);
    const payload = try wasm.decodePayload(out[range.offset..][0..range.len]);
    try std.testing.expectEqualStrings("app.fola", payload.name);
    try std.testing.expectEqualStrings("puts 1\n", payload.source);

    try std.testing.expectError(error.AlreadyBundled, bundle(gpa, out, "b.fola", ""));
    try std.testing.expectError(error.NotAnExecutable, bundle(gpa, "#!/bin/sh\n", "b.fola", ""));
}

test "native: a bare runtime has no payload, a corrupt length is refused" {
    var tail: [trailer_len]u8 = undefined;
    @memset(&tail, 0);
    try std.testing.expectEqual(null, try payloadRange(100, &tail));
    std.mem.writeInt(u64, tail[0..8], 1000, .little);
    @memcpy(tail[8..], trailer_magic);
    try std.testing.expectError(error.InvalidPayload, payloadRange(100, &tail));
}

test "native: executable formats" {
    try std.testing.expectEqual(Format.elf, Format.detect("\x7fELF\x02").?);
    try std.testing.expectEqual(Format.macho, Format.detect("\xcf\xfa\xed\xfe").?);
    try std.testing.expectEqual(Format.pe, Format.detect("MZ\x90\x00").?);
    try std.testing.expectEqual(null, Format.detect("\x00asm"));
}

test "native: targets" {
    try std.testing.expectEqualStrings("x86_64-linux-gnu", (try resolve("x86_64-linux", false)).triple);
    try std.testing.expectEqualStrings("x86_64-linux-musl", (try resolve("x86_64-linux", true)).triple);
    try std.testing.expectEqualStrings("aarch64-linux-musl", (try resolve("aarch64-linux-musl", false)).triple);
    try std.testing.expectEqualStrings("aarch64-linux-musl", (try resolve("aarch64-linux-gnu", true)).triple);
    try std.testing.expectEqualStrings("aarch64-macos", (try resolve("aarch64-macos", false)).triple);
    try std.testing.expectError(error.StaticUnsupported, resolve("aarch64-macos", true));
    try std.testing.expectError(error.UnknownTarget, resolve("riscv64-plan9", false));
    try std.testing.expectError(error.UnknownTarget, resolve("x86_64", false));
}
