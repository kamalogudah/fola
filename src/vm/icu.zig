//! ICU binding behind `I18n.compare`, `I18n.sort` and `I18n.normalize`:
//! locale-aware collation (UCA with each locale's tailoring) and Unicode
//! normalization (NFC, NFD, NFKC, NFKD).
//!
//! Like `sqlite.zig`, the C libraries are loaded at runtime (`dlopen`)
//! rather than linked, so building Fola never needs ICU's headers, and a
//! host without ICU only fails when a script collates or normalizes. ICU
//! renames its C symbols per major version (`ucol_open_74`), so the version
//! suffix is found at load time; Apple's `libicucore` and Windows' `icu.dll`
//! export the plain names. Everything ICU does here is computation on
//! in-memory strings: no file a script names is ever opened.

const std = @import("std");
const builtin = @import("builtin");

/// Opaque `UCollator *` and `UNormalizer2 *`.
pub const RawCollator = opaque {};
/// Opaque `UNormalizer2 *`.
pub const RawNormalizer = opaque {};

/// ICU's `UErrorCode`: negative values are warnings, positive ones errors.
const Status = c_int;
const buffer_overflow: Status = 15;

fn failed(status: Status) bool {
    return status > 0;
}

/// The ICU entry points Fola uses, resolved once from the libraries.
pub const Api = struct {
    u_getVersion: *const fn (*[4]u8) callconv(.c) void,
    u_versionToString: *const fn (*const [4]u8, [*]u8) callconv(.c) void,
    uloc_forLanguageTag: *const fn ([*:0]const u8, [*]u8, i32, ?*i32, *Status) callconv(.c) i32,
    ucol_open: *const fn ([*:0]const u8, *Status) callconv(.c) ?*RawCollator,
    ucol_close: *const fn (*RawCollator) callconv(.c) void,
    ucol_setAttribute: *const fn (*RawCollator, c_int, c_int, *Status) callconv(.c) void,
    ucol_strcollUTF8: *const fn (*RawCollator, [*]const u8, i32, [*]const u8, i32, *Status) callconv(.c) c_int,
    unorm2_getNFCInstance: *const fn (*Status) callconv(.c) ?*const RawNormalizer,
    unorm2_getNFDInstance: *const fn (*Status) callconv(.c) ?*const RawNormalizer,
    unorm2_getNFKCInstance: *const fn (*Status) callconv(.c) ?*const RawNormalizer,
    unorm2_getNFKDInstance: *const fn (*Status) callconv(.c) ?*const RawNormalizer,
    unorm2_normalize: *const fn (*const RawNormalizer, [*]const u16, i32, [*]u16, i32, *Status) callconv(.c) i32,
    unorm2_isNormalized: *const fn (*const RawNormalizer, [*]const u16, i32, *Status) callconv(.c) i8,
};

/// The library holding each entry point: the common library (`libicuuc`)
/// or the internationalization one (`libicui18n`).
fn inI18nLibrary(comptime name: []const u8) bool {
    return std.mem.startsWith(u8, name, "ucol_");
}

/// The (common, i18n) library pairs `dlopen` tries, in order. On Linux and
/// the BSDs the unversioned names only exist with ICU's development files
/// installed, so each versioned soname is tried after them.
const Libraries = struct { common: [:0]const u8, i18n: [:0]const u8 };

const fixed_libraries: []const Libraries = if (builtin.os.tag.isDarwin())
    &.{
        .{ .common = "libicucore.dylib", .i18n = "libicucore.dylib" },
        .{ .common = "/usr/lib/libicucore.A.dylib", .i18n = "/usr/lib/libicucore.A.dylib" },
        .{ .common = "/opt/homebrew/opt/icu4c/lib/libicuuc.dylib", .i18n = "/opt/homebrew/opt/icu4c/lib/libicui18n.dylib" },
    }
else if (builtin.os.tag == .windows)
    &.{
        .{ .common = "icu.dll", .i18n = "icu.dll" },
        .{ .common = "icuuc.dll", .i18n = "icuin.dll" },
    }
else
    &.{.{ .common = "libicuuc.so", .i18n = "libicui18n.so" }};

/// The ICU major versions whose sonames and symbol suffixes are tried,
/// newest first.
const newest_version = 99;
const oldest_version = 50;

/// Why ICU couldn't be used: libicu isn't installed, or lacks a function.
pub const LoadError = error{ LibraryNotFound, MissingSymbol };

var loaded: ?Api = null;
var load_failure: ?LoadError = null;
/// Guards the first load against interpreter threads racing to it.
var load_mutex: std.atomic.Mutex = .unlocked;

/// The ICU entry points, loading the libraries on first use. They stay
/// loaded for the life of the process.
pub fn api() LoadError!*const Api {
    while (!load_mutex.tryLock()) std.atomic.spinLoopHint();
    defer load_mutex.unlock();
    if (loaded) |*a| return a;
    if (load_failure) |err| return err;
    const result = load() catch |err| {
        load_failure = err;
        return err;
    };
    loaded = result;
    return &loaded.?;
}

/// The opened libraries; `shared` when both are the same one (Apple's
/// `libicucore`, Windows' `icu.dll`), opened once.
const Opened = struct { common: std.DynLib, i18n: std.DynLib, shared: bool, version: ?u32 };

fn openPair(common: [:0]const u8, i18n: [:0]const u8, major: ?u32) ?Opened {
    var c = std.DynLib.openZ(common) catch return null;
    if (std.mem.eql(u8, common, i18n)) return .{ .common = c, .i18n = c, .shared = true, .version = major };
    const i = std.DynLib.openZ(i18n) catch {
        c.close();
        return null;
    };
    return .{ .common = c, .i18n = i, .shared = false, .version = major };
}

fn openLibraries() ?Opened {
    for (fixed_libraries) |pair| if (openPair(pair.common, pair.i18n, null)) |o| return o;
    if (builtin.os.tag.isDarwin() or builtin.os.tag == .windows) return null;
    var v: u32 = newest_version;
    while (v >= oldest_version) : (v -= 1) {
        var common_buf: [32]u8 = undefined;
        var i18n_buf: [32]u8 = undefined;
        const common = std.fmt.bufPrintZ(&common_buf, "libicuuc.so.{d}", .{v}) catch unreachable;
        const i18n = std.fmt.bufPrintZ(&i18n_buf, "libicui18n.so.{d}", .{v}) catch unreachable;
        if (openPair(common, i18n, v)) |o| return o;
    }
    return null;
}

/// The symbol suffix of the opened libraries: `""` when they export plain
/// names, else `"_<major>"`.
fn symbolSuffix(lib: *std.DynLib, known: ?u32, buf: []u8) ?[]const u8 {
    const Probe = *const fn (*[4]u8) callconv(.c) void;
    if (lib.lookup(Probe, "u_getVersion") != null) return "";
    if (known) |v| return std.fmt.bufPrint(buf, "_{d}", .{v}) catch unreachable;
    var v: u32 = newest_version;
    while (v >= oldest_version) : (v -= 1) {
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrintZ(&name_buf, "u_getVersion_{d}", .{v}) catch unreachable;
        if (lib.lookup(Probe, name) != null) return std.fmt.bufPrint(buf, "_{d}", .{v}) catch unreachable;
    }
    return null;
}

fn load() LoadError!Api {
    if (builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return error.LibraryNotFound;
    // Without libc, `std.DynLib` maps an ELF file itself and doesn't load
    // its dependencies (libicudata, libstdc++), so ICU can't run there.
    if (!builtin.link_libc and !builtin.os.tag.isDarwin() and builtin.os.tag != .windows) return error.LibraryNotFound;
    var libs = openLibraries() orelse return error.LibraryNotFound;
    errdefer {
        libs.common.close();
        if (!libs.shared) libs.i18n.close();
    }
    var suffix_buf: [8]u8 = undefined;
    const suffix = symbolSuffix(&libs.common, libs.version, &suffix_buf) orelse return error.MissingSymbol;
    var result: Api = undefined;
    inline for (@typeInfo(Api).@"struct".fields) |field| {
        var name_buf: [64]u8 = undefined;
        const name = std.fmt.bufPrintZ(&name_buf, "{s}{s}", .{ field.name, suffix }) catch unreachable;
        const lib = if (comptime inI18nLibrary(field.name)) &libs.i18n else &libs.common;
        @field(result, field.name) = lib.lookup(field.type, name) orelse return error.MissingSymbol;
    }
    return result;
}

/// ICU's version, such as `"74.2"`, written to `buf`.
pub fn version(a: *const Api, buf: *[24]u8) []const u8 {
    var info: [4]u8 = undefined;
    a.u_getVersion(&info);
    @memset(buf, 0);
    a.u_versionToString(&info, buf);
    return std.mem.sliceTo(buf, 0);
}

//------------------------------------------------------------------------------
// Collation
//------------------------------------------------------------------------------

/// ICU's `UColAttribute` and `UColAttributeValue` constants used here.
const attr_alternate_handling: c_int = 1;
const attr_case_first: c_int = 2;
const attr_strength: c_int = 5;
const attr_numeric_collation: c_int = 7;
const value_on: c_int = 17;
const value_shifted: c_int = 20;
const value_lower_first: c_int = 24;
const value_upper_first: c_int = 25;

/// How many levels of difference a comparison sees: `primary` only base
/// letters (a = á = A), `secondary` also accents (a = A ≠ á), `tertiary`
/// also case (ICU's default), `quaternary` also punctuation when it's
/// ignored at the other levels, `identical` every code point.
pub const Strength = enum(c_int) {
    primary = 0,
    secondary = 1,
    tertiary = 2,
    quaternary = 3,
    identical = 15,
};

/// Which case sorts first among strings that differ only by case.
pub const CaseFirst = enum { upper, lower };

/// Tailoring for `Collator.open`.
pub const CollatorOptions = struct {
    /// `null` keeps the locale's default (tertiary nearly everywhere).
    strength: ?Strength = null,
    /// Compare runs of digits by their numeric value ("file2" < "file10").
    numeric: bool = false,
    /// Which case sorts first when strings differ only by case.
    case_first: ?CaseFirst = null,
    /// Ignore spaces and punctuation, below the quaternary level.
    ignore_punctuation: bool = false,
};

/// `InvalidLocale` for a malformed locale id; `Icu` for any failure ICU reports.
pub const Error = error{ InvalidLocale, Icu, OutOfMemory };

/// An open ICU collator for one locale.
pub const Collator = struct {
    api: *const Api,
    handle: *RawCollator,

    /// A collator for `locale`, a BCP 47 tag (`-` or `_` between subtags,
    /// Unicode extensions such as `de-u-co-phonebk` honored). An unknown
    /// locale gets ICU's root collation, as ICU itself does.
    pub fn open(a: *const Api, locale: []const u8, options: CollatorOptions) Error!Collator {
        var tag_buf: [128]u8 = undefined;
        if (locale.len >= tag_buf.len) return error.InvalidLocale;
        for (locale, 0..) |c, idx| tag_buf[idx] = if (c == '_') '-' else c;
        tag_buf[locale.len] = 0;
        var id_buf: [160]u8 = undefined;
        var status: Status = 0;
        const len = a.uloc_forLanguageTag(@ptrCast(&tag_buf), &id_buf, id_buf.len - 1, null, &status);
        if (failed(status) or len < 0 or len >= id_buf.len) return error.InvalidLocale;
        id_buf[@intCast(len)] = 0;

        status = 0;
        const handle = a.ucol_open(@ptrCast(&id_buf), &status) orelse return error.Icu;
        if (failed(status)) {
            a.ucol_close(handle);
            return error.Icu;
        }
        const collator: Collator = .{ .api = a, .handle = handle };
        errdefer collator.close();
        if (options.strength) |s| try collator.set(attr_strength, @intFromEnum(s));
        if (options.numeric) try collator.set(attr_numeric_collation, value_on);
        if (options.case_first) |c| try collator.set(attr_case_first, if (c == .upper) value_upper_first else value_lower_first);
        if (options.ignore_punctuation) try collator.set(attr_alternate_handling, value_shifted);
        return collator;
    }

    fn set(c: Collator, attribute: c_int, val: c_int) Error!void {
        var status: Status = 0;
        c.api.ucol_setAttribute(c.handle, attribute, val, &status);
        if (failed(status)) return error.Icu;
    }

    /// Close the collator. It must not be used afterwards.
    pub fn close(c: Collator) void {
        c.api.ucol_close(c.handle);
    }

    /// How `a` sorts against `b` (UTF-8; invalid bytes compare as U+FFFD).
    pub fn compare(c: Collator, a: []const u8, b: []const u8) std.math.Order {
        var status: Status = 0;
        const max: usize = std.math.maxInt(i32);
        const result = c.api.ucol_strcollUTF8(c.handle, a.ptr, @intCast(@min(a.len, max)), b.ptr, @intCast(@min(b.len, max)), &status);
        if (result < 0) return .lt;
        if (result > 0) return .gt;
        return .eq;
    }
};

//------------------------------------------------------------------------------
// Normalization
//------------------------------------------------------------------------------

/// A Unicode normalization form.
pub const Form = enum { nfc, nfd, nfkc, nfkd };

/// Why `normalize` failed: the input isn't UTF-8, or ICU reported an error.
pub const NormalizeError = error{ InvalidUtf8, Icu, OutOfMemory };

fn normalizer(a: *const Api, form: Form) NormalizeError!*const RawNormalizer {
    var status: Status = 0;
    const n = switch (form) {
        .nfc => a.unorm2_getNFCInstance(&status),
        .nfd => a.unorm2_getNFDInstance(&status),
        .nfkc => a.unorm2_getNFKCInstance(&status),
        .nfkd => a.unorm2_getNFKDInstance(&status),
    };
    if (failed(status)) return error.Icu;
    return n orelse error.Icu;
}

/// `text` as ICU's native-endian UTF-16.
fn toUtf16(allocator: std.mem.Allocator, text: []const u8) NormalizeError![]u16 {
    const units = std.unicode.utf8ToUtf16LeAlloc(allocator, text) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidUtf8,
    };
    if (builtin.cpu.arch.endian() == .big) for (units) |*u| {
        u.* = @byteSwap(u.*);
    };
    if (units.len > std.math.maxInt(i32)) return error.OutOfMemory;
    return units;
}

fn fromUtf16(allocator: std.mem.Allocator, units: []u16) NormalizeError![]u8 {
    if (builtin.cpu.arch.endian() == .big) for (units) |*u| {
        u.* = @byteSwap(u.*);
    };
    return std.unicode.utf16LeToUtf8Alloc(allocator, units) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Icu,
    };
}

/// `text` (UTF-8) in normalization form `form`, as a new UTF-8 string.
pub fn normalize(a: *const Api, allocator: std.mem.Allocator, text: []const u8, form: Form) NormalizeError![]u8 {
    const n = try normalizer(a, form);
    const src = try toUtf16(allocator, text);
    defer allocator.free(src);
    // Most text grows little; ICU says how much room it needs when not.
    var capacity: usize = src.len + src.len / 2 + 16;
    while (true) {
        if (capacity > std.math.maxInt(i32)) return error.OutOfMemory;
        const dest = try allocator.alloc(u16, capacity);
        defer allocator.free(dest);
        var status: Status = 0;
        const len = a.unorm2_normalize(n, src.ptr, @intCast(src.len), dest.ptr, @intCast(dest.len), &status);
        if (status == buffer_overflow) {
            capacity = @intCast(len);
            continue;
        }
        if (failed(status) or len < 0) return error.Icu;
        return fromUtf16(allocator, dest[0..@intCast(len)]);
    }
}

/// Whether `text` (UTF-8) is already in normalization form `form`.
pub fn isNormalized(a: *const Api, allocator: std.mem.Allocator, text: []const u8, form: Form) NormalizeError!bool {
    const n = try normalizer(a, form);
    const src = try toUtf16(allocator, text);
    defer allocator.free(src);
    var status: Status = 0;
    const result = a.unorm2_isNormalized(n, src.ptr, @intCast(src.len), &status);
    if (failed(status)) return error.Icu;
    return result != 0;
}

//------------------------------------------------------------------------------
// Tests (skipped when ICU isn't installed)
//------------------------------------------------------------------------------

const testing = std.testing;

fn testApi() !*const Api {
    return api() catch error.SkipZigTest;
}

fn sorted(a: *const Api, locale: []const u8, options: CollatorOptions, words: []const []const u8) ![]const []const u8 {
    const collator = try Collator.open(a, locale, options);
    defer collator.close();
    const out = try testing.allocator.dupe([]const u8, words);
    std.mem.sort([]const u8, out, collator, struct {
        fn lessThan(c: Collator, x: []const u8, y: []const u8) bool {
            return c.compare(x, y) == .lt;
        }
    }.lessThan);
    return out;
}

fn expectSorted(want: []const []const u8, locale: []const u8, options: CollatorOptions, words: []const []const u8) !void {
    const a = try testApi();
    const got = try sorted(a, locale, options, words);
    defer testing.allocator.free(got);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "ICU loads and reports its version" {
    const a = try testApi();
    var buf: [24]u8 = undefined;
    const v = version(a, &buf);
    try testing.expect(v.len >= 2);
    try testing.expect(std.ascii.isDigit(v[0]));
}

test "ICU collation follows each locale's alphabet" {
    // Swedish sorts å, ä, ö after z; German sorts them with a and o.
    try expectSorted(&.{ "zebra", "åsna", "ärlig", "öga" }, "sv", .{}, &.{ "öga", "zebra", "ärlig", "åsna" });
    try expectSorted(&.{ "ärlig", "åsna", "öga", "zebra" }, "de", .{}, &.{ "öga", "zebra", "ärlig", "åsna" });
    // Spanish ñ is its own letter after n.
    try expectSorted(&.{ "nube", "ñu", "oso" }, "es", .{}, &.{ "oso", "ñu", "nube" });
    // Case and accents are tie-breakers, not primary differences.
    try expectSorted(&.{ "Äpfel", "apple", "Apple", "banana" }, "en", .{}, &.{ "banana", "Apple", "Äpfel", "apple" });
    try expectSorted(&.{ "Apple", "apple" }, "en", .{ .case_first = .upper }, &.{ "apple", "Apple" });
    try expectSorted(&.{ "file2", "file10" }, "en", .{ .numeric = true }, &.{ "file10", "file2" });
    try expectSorted(&.{ "file10", "file2" }, "en", .{}, &.{ "file2", "file10" });
}

test "ICU collation strength and punctuation" {
    const a = try testApi();
    const primary = try Collator.open(a, "en", .{ .strength = .primary });
    defer primary.close();
    try testing.expectEqual(std.math.Order.eq, primary.compare("resume", "Résumé"));
    const secondary = try Collator.open(a, "en", .{ .strength = .secondary });
    defer secondary.close();
    try testing.expectEqual(std.math.Order.eq, secondary.compare("resume", "RESUME"));
    try testing.expectEqual(std.math.Order.lt, secondary.compare("resume", "résumé"));
    const shifted = try Collator.open(a, "en", .{ .strength = .tertiary, .ignore_punctuation = true });
    defer shifted.close();
    try testing.expectEqual(std.math.Order.eq, shifted.compare("e-mail", "email"));
    const phonebook = try Collator.open(a, "de_u_co_phonebk", .{});
    defer phonebook.close();
    // Phone-book order reads ü as "ue"; the standard order as u.
    try testing.expectEqual(std.math.Order.lt, phonebook.compare("Müller", "Muf"));
    const standard = try Collator.open(a, "de", .{});
    defer standard.close();
    try testing.expectEqual(std.math.Order.gt, standard.compare("Müller", "Muf"));
    try testing.expectError(error.InvalidLocale, Collator.open(a, "x" ** 200, .{}));
}

test "ICU normalization" {
    const a = try testApi();
    const alloc = testing.allocator;
    const composed = "Caf\u{e9}";
    const decomposed = "Cafe\u{301}";
    const nfd = try normalize(a, alloc, composed, .nfd);
    defer alloc.free(nfd);
    try testing.expectEqualStrings(decomposed, nfd);
    const nfc = try normalize(a, alloc, decomposed, .nfc);
    defer alloc.free(nfc);
    try testing.expectEqualStrings(composed, nfc);
    const nfkc = try normalize(a, alloc, "\u{fb01}x\u{2075}", .nfkc);
    defer alloc.free(nfkc);
    try testing.expectEqualStrings("fix5", nfkc);
    // NFKD can grow a string many times over (U+FDFA is 18 code points).
    const long = try normalize(a, alloc, "\u{fdfa}", .nfkd);
    defer alloc.free(long);
    try testing.expectEqual(@as(usize, 18), try std.unicode.utf8CountCodepoints(long));
    try testing.expect(try isNormalized(a, alloc, composed, .nfc));
    try testing.expect(!try isNormalized(a, alloc, decomposed, .nfc));
    try testing.expect(try isNormalized(a, alloc, decomposed, .nfd));
    try testing.expectError(error.InvalidUtf8, normalize(a, alloc, "\xff", .nfc));
    const empty = try normalize(a, alloc, "", .nfc);
    defer alloc.free(empty);
    try testing.expectEqualStrings("", empty);
}
