//! Parsing, validation, and formatting backing the `Date` and `DateTime`
//! builtins.
//!
//! `eval.zig` keeps a date as an instant (seconds and nanoseconds since the
//! Unix epoch) plus the UTC offset it's seen at, exactly like a `Time`, so
//! the calendar math and `strftime` in `time.zig` serve both. A `Date` is
//! midnight at offset zero. Dates use the proleptic Gregorian calendar;
//! unlike Ruby, there is no switch to the Julian calendar before 1582.
//!
//! `parse` covers the common shapes Ruby's `Date._parse` accepts (ISO 8601,
//! `dd/mm/yyyy`, month names, RFC 2822, compact digit runs, and a time with
//! a zone), and `strptime` the usual conversions. Both only split text into
//! fields; `resolve` fills in what's missing from today's date and checks
//! the result. Everything here is pure and unit-tested.

const std = @import("std");
const times = @import("time.zig");

const Allocator = std.mem.Allocator;

/// The Julian Day Number of 1970-01-01.
pub const epoch_jd: i64 = 2440588;
/// Ruby's `Date::ITALY`: the Julian Day the Gregorian calendar started,
/// shown by `inspect`.
pub const italy_jd: i64 = 2299161;
/// Seconds per day.
pub const secs_per_day: i64 = 86400;
/// Nanoseconds per day.
pub const ns_per_day: i128 = secs_per_day * times.ns_per_s;

/// The furthest year from 0 a date may name, keeping every instant well
/// inside `i64` seconds.
const max_year: i64 = 1_000_000_000;

//------------------------------------------------------------------------------
// Validation
//------------------------------------------------------------------------------

/// Days since the epoch of `year`-`month`-`day`, where a negative `month`
/// or `day` counts back from the end of the year or month (`-1` is the
/// last); `null` when there's no such date.
pub fn civilDays(year: i64, month: i64, day: i64) ?i64 {
    if (@abs(year) > max_year) return null;
    const m = if (month < 0) month + 13 else month;
    if (m < 1 or m > 12) return null;
    const dim: i64 = times.daysInMonth(year, @intCast(m));
    const d = if (day < 0) dim + day + 1 else day;
    if (d < 1 or d > dim) return null;
    return times.daysFromCivil(year, @intCast(m), @intCast(d));
}

/// Days since the epoch of day `yday` (1-based, or negative from the end)
/// of `year`; `null` when there's no such day.
pub fn ordinalDays(year: i64, yday: i64) ?i64 {
    if (@abs(year) > max_year) return null;
    const len: i64 = if (times.isLeapYear(year)) 366 else 365;
    const d = if (yday < 0) len + yday + 1 else yday;
    if (d < 1 or d > len) return null;
    return times.daysFromCivil(year, 1, 1) + d - 1;
}

/// `date` moved by `months`, with the day clamped to the end of the
/// resulting month (`Date#>>`).
pub fn addMonths(date: times.Date, months: i64) times.Date {
    const total = date.year * 12 + (date.month - 1) + months;
    const year = @divFloor(total, 12);
    const month: u8 = @intCast(@mod(total, 12) + 1);
    return .{ .year = year, .month = month, .day = @min(date.day, times.daysInMonth(year, month)) };
}

//------------------------------------------------------------------------------
// Parsed fields
//------------------------------------------------------------------------------

/// An `AM`/`PM` marker from a parsed string.
pub const Meridian = enum { am, pm };

/// The fields a string names, each `null` when it didn't mention it.
pub const Parsed = struct {
    year: ?i64 = null,
    month: ?i64 = null,
    day: ?i64 = null,
    yday: ?i64 = null,
    hour: ?i64 = null,
    min: ?i64 = null,
    sec: ?i64 = null,
    nsec: u32 = 0,
    meridian: ?Meridian = null,
    /// Seconds east of UTC.
    offset: ?i32 = null,
    /// `%s`/`%Q`: the instant itself, which overrides the other fields.
    epoch_nanos: ?i128 = null,
};

/// A resolved date and time: the wall-clock instant at `offset`.
pub const Resolved = struct {
    /// Nanoseconds since the epoch, as seen on a wall clock at `offset`.
    local_nanos: i128,
    offset: i32,

    /// The instant as nanoseconds since the Unix epoch in UTC.
    pub fn utcNanos(r: Resolved) i128 {
        return r.local_nanos - @as(i128, r.offset) * times.ns_per_s;
    }

    /// Days since the epoch of the wall-clock date.
    pub fn localDays(r: Resolved) i64 {
        return @intCast(@divFloor(r.local_nanos, ns_per_day));
    }
};

/// Turn `p` into an instant, filling missing fields the way Ruby does: a
/// missing year (and month, when only a day is given) comes from `today`,
/// a time alone falls on `today`, and anything else missing is its
/// smallest value. `null` when `p` names nothing or an invalid date.
pub fn resolve(p: Parsed, today: times.Date) ?Resolved {
    const offset = p.offset orelse 0;
    if (p.epoch_nanos) |nanos| return .{ .local_nanos = nanos + @as(i128, offset) * times.ns_per_s, .offset = offset };

    const has_date = p.year != null or p.month != null or p.day != null or p.yday != null;
    if (!has_date and p.hour == null) return null;
    const year = p.year orelse today.year;
    const days = if (p.yday) |yday|
        ordinalDays(year, yday) orelse return null
    else if (!has_date)
        times.daysFromCivil(today.year, today.month, today.day)
    else
        civilDays(year, p.month orelse if (p.year == null and p.day != null) today.month else 1, p.day orelse 1) orelse return null;

    var hour = p.hour orelse 0;
    if (p.meridian) |meridian| {
        if (hour < 0 or hour > 12) return null;
        hour = @mod(hour, 12) + @as(i64, if (meridian == .pm) 12 else 0);
    }
    const min = p.min orelse 0;
    const sec = p.sec orelse 0;
    if (hour < 0 or hour > 24 or min < 0 or min > 59 or sec < 0 or sec > 60) return null;
    if (hour == 24 and (min != 0 or sec != 0 or p.nsec != 0)) return null;
    // A leap second reads as the last second of its minute.
    const seconds = days * secs_per_day + hour * 3600 + min * 60 + @min(sec, 59);
    return .{ .local_nanos = @as(i128, seconds) * times.ns_per_s + p.nsec, .offset = offset };
}

//------------------------------------------------------------------------------
// Scanning helpers
//------------------------------------------------------------------------------

/// Read `min`..`max` digits at `pos.*`, advancing past them.
fn digitsAt(text: []const u8, pos: *usize, min: usize, max: usize) ?i64 {
    const start = pos.*;
    var end = start;
    while (end < text.len and end - start < max and std.ascii.isDigit(text[end])) end += 1;
    if (end - start < min) return null;
    const n = std.fmt.parseInt(i64, text[start..end], 10) catch return null;
    pos.* = end;
    return n;
}

/// Like `digitsAt`, with an optional leading sign.
fn signedDigitsAt(text: []const u8, pos: *usize, max: usize) ?i64 {
    var p = pos.*;
    const negative = p < text.len and text[p] == '-';
    if (p < text.len and (text[p] == '-' or text[p] == '+')) p += 1;
    const n = digitsAt(text, &p, 1, max) orelse return null;
    pos.* = p;
    return if (negative) -n else n;
}

/// A fraction of a second written as digits (`"5"` is half a second), in
/// nanoseconds; digits past nanoseconds are read and dropped.
fn fractionAt(text: []const u8, pos: *usize, max: usize) ?u32 {
    const start = pos.*;
    var end = start;
    while (end < text.len and end - start < max and std.ascii.isDigit(text[end])) end += 1;
    if (end == start) return null;
    var nsec: u32 = 0;
    for (0..9) |i| nsec = nsec * 10 + if (start + i < end) text[start + i] - '0' else 0;
    pos.* = end;
    return nsec;
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

/// Match a full or three-letter name from `names` at `pos.*`, preferring
/// the full name; its index.
fn nameAt(text: []const u8, pos: *usize, names: []const []const u8) ?usize {
    for (names, 0..) |name, i| if (startsWithIgnoreCase(text[pos.*..], name)) {
        pos.* += name.len;
        return i;
    };
    for (names, 0..) |name, i| if (startsWithIgnoreCase(text[pos.*..], name[0..3])) {
        pos.* += 3;
        return i;
    };
    return null;
}

/// `am`, `pm`, `a.m.`, or `p.m.` at `pos.*`.
fn meridianAt(text: []const u8, pos: *usize) ?Meridian {
    const rest = text[pos.*..];
    const meridian: Meridian = if (rest.len > 0 and (rest[0] == 'a' or rest[0] == 'A')) .am else if (rest.len > 0 and (rest[0] == 'p' or rest[0] == 'P')) .pm else return null;
    if (startsWithIgnoreCase(rest[1..], ".m.")) {
        pos.* += 4;
    } else if (startsWithIgnoreCase(rest[1..], "m") and (rest.len == 2 or !std.ascii.isAlphabetic(rest[2]))) {
        pos.* += 2;
    } else return null;
    return meridian;
}

/// A parsed UTC offset: seconds east of UTC, and how many bytes it used.
pub const Offset = struct { seconds: i32, len: usize };

const named_zones = [_]struct { name: []const u8, hours: i32 }{
    .{ .name = "utc", .hours = 0 },  .{ .name = "gmt", .hours = 0 },  .{ .name = "ut", .hours = 0 },
    .{ .name = "z", .hours = 0 },    .{ .name = "est", .hours = -5 }, .{ .name = "edt", .hours = -4 },
    .{ .name = "cst", .hours = -6 }, .{ .name = "cdt", .hours = -5 }, .{ .name = "mst", .hours = -7 },
    .{ .name = "mdt", .hours = -6 }, .{ .name = "pst", .hours = -8 }, .{ .name = "pdt", .hours = -7 },
    .{ .name = "cet", .hours = 1 },  .{ .name = "cest", .hours = 2 }, .{ .name = "jst", .hours = 9 },
};

/// A zone at the start of `text`: `+09:00`, `-0500`, `+9`, `+09:00:30`,
/// `Z`, `UTC`/`GMT`, or a common abbreviation (`EST`, `PDT`, ...).
pub fn parseOffset(text: []const u8) ?Offset {
    if (text.len == 0) return null;
    if (text[0] == '+' or text[0] == '-') {
        var pos: usize = 1;
        const hours = digitsAt(text, &pos, 1, 2) orelse return null;
        var mins: i64 = 0;
        var secs: i64 = 0;
        if (pos < text.len and text[pos] == ':') {
            var p = pos + 1;
            if (digitsAt(text, &p, 2, 2)) |m| {
                mins = m;
                pos = p;
                if (pos < text.len and text[pos] == ':') {
                    p = pos + 1;
                    if (digitsAt(text, &p, 2, 2)) |s| {
                        secs = s;
                        pos = p;
                    }
                }
            }
        } else if (pos == 3) {
            if (digitsAt(text, &pos, 2, 2)) |m| mins = m;
        }
        if (hours > 23 or mins > 59 or secs > 59) return null;
        const total = hours * 3600 + mins * 60 + secs;
        return .{ .seconds = @intCast(if (text[0] == '-') -total else total), .len = pos };
    }
    var end: usize = 0;
    while (end < text.len and std.ascii.isAlphabetic(text[end])) end += 1;
    for (named_zones) |zone| {
        if (std.ascii.eqlIgnoreCase(text[0..end], zone.name)) return .{ .seconds = zone.hours * 3600, .len = end };
    }
    return null;
}

/// A two-digit year as `Date.parse` and `%y` complete it: 69-99 are in the
/// 1900s, the rest in the 2000s.
fn completeYear(year: i64) i64 {
    return year + @as(i64, if (year >= 69) 1900 else 2000);
}

//------------------------------------------------------------------------------
// strptime
//------------------------------------------------------------------------------

/// Split `text` into fields by `format` (`Date.strptime`); `null` when it
/// doesn't match or leaves text over. Whitespace in `format` matches any
/// run of whitespace (or none), and `-_0^#` flags are accepted and ignored.
pub fn strptime(text: []const u8, format: []const u8) ?Parsed {
    var p: Parsed = .{};
    var pos: usize = 0;
    if (!scanFormat(text, &pos, format, &p, false)) return null;
    if (pos != text.len) return null;
    return p;
}

/// Whether the directive or text starting `format` begins with a digit, so
/// the number before it must stop at its natural width (`%Y%m%d`).
fn startsNumeric(format: []const u8) bool {
    if (format.len == 0) return false;
    if (std.ascii.isDigit(format[0])) return true;
    if (format[0] != '%') return false;
    var i: usize = 1;
    while (i < format.len and (std.mem.indexOfScalar(u8, "-_0^#:", format[i]) != null or std.ascii.isDigit(format[i]))) i += 1;
    return i < format.len and std.mem.indexOfScalar(u8, "CDdeFGgHIjkLlMmNQRrSsTUuVvWwXxYy", format[i]) != null;
}

fn scanFormat(text: []const u8, pos: *usize, format: []const u8, p: *Parsed, outer_numeric: bool) bool {
    var i: usize = 0;
    while (i < format.len) {
        const c = format[i];
        if (std.ascii.isWhitespace(c)) {
            i += 1;
            while (pos.* < text.len and std.ascii.isWhitespace(text[pos.*])) pos.* += 1;
            continue;
        }
        if (c != '%' or i + 1 == format.len) {
            if (pos.* >= text.len or text[pos.*] != c) return false;
            pos.* += 1;
            i += 1;
            continue;
        }
        i += 1;
        while (i < format.len and std.mem.indexOfScalar(u8, "-_0^#", format[i]) != null) i += 1;
        var width: ?usize = null;
        while (i < format.len and std.ascii.isDigit(format[i])) : (i += 1) width = (width orelse 0) * 10 + (format[i] - '0');
        while (i < format.len and format[i] == ':') i += 1;
        if (i == format.len) return false;
        const conversion = format[i];
        i += 1;
        const narrow = if (i == format.len) outer_numeric else startsNumeric(format[i..]);

        switch (conversion) {
            'Y' => p.year = signedDigitsAt(text, pos, width orelse if (narrow) 4 else 12) orelse return false,
            'C' => {
                const century = signedDigitsAt(text, pos, width orelse 2) orelse return false;
                p.year = century * 100 + if (p.year) |y| @mod(y, 100) else 0;
            },
            'y' => {
                const y = digitsAt(text, pos, 1, width orelse 2) orelse return false;
                p.year = completeYear(y);
            },
            'm' => p.month = digitsAt(text, pos, 1, width orelse 2) orelse return false,
            'd', 'e' => {
                if (pos.* < text.len and text[pos.*] == ' ') pos.* += 1;
                p.day = digitsAt(text, pos, 1, width orelse 2) orelse return false;
            },
            'j' => p.yday = digitsAt(text, pos, 1, width orelse 3) orelse return false,
            'H', 'k', 'I', 'l' => {
                if (pos.* < text.len and text[pos.*] == ' ') pos.* += 1;
                p.hour = digitsAt(text, pos, 1, width orelse 2) orelse return false;
            },
            'M' => p.min = digitsAt(text, pos, 1, width orelse 2) orelse return false,
            'S' => p.sec = digitsAt(text, pos, 1, width orelse 2) orelse return false,
            'L', 'N' => p.nsec = fractionAt(text, pos, width orelse if (narrow) (if (conversion == 'L') 3 else 9) else std.math.maxInt(usize)) orelse return false,
            'p', 'P' => p.meridian = meridianAt(text, pos) orelse return false,
            'b', 'h', 'B' => p.month = @intCast((nameAt(text, pos, &times.month_names) orelse return false) + 1),
            'a', 'A' => _ = nameAt(text, pos, &times.day_names) orelse return false,
            'u', 'w' => _ = digitsAt(text, pos, 1, 1) orelse return false,
            'z', 'Z' => {
                const offset = parseOffset(text[pos.*..]) orelse return false;
                pos.* += offset.len;
                p.offset = offset.seconds;
            },
            's' => p.epoch_nanos = @as(i128, signedDigitsAt(text, pos, 19) orelse return false) * times.ns_per_s,
            'Q' => p.epoch_nanos = @as(i128, signedDigitsAt(text, pos, 19) orelse return false) * std.time.ns_per_ms,
            'n', 't' => while (pos.* < text.len and std.ascii.isWhitespace(text[pos.*])) {
                pos.* += 1;
            },
            '%' => {
                if (pos.* >= text.len or text[pos.*] != '%') return false;
                pos.* += 1;
            },
            'F', 'T', 'X', 'D', 'x', 'R', 'r', 'c', 'v', '+' => {
                const expansion = switch (conversion) {
                    'F' => "%Y-%m-%d",
                    'T', 'X' => "%H:%M:%S",
                    'D', 'x' => "%m/%d/%y",
                    'R' => "%H:%M",
                    'r' => "%I:%M:%S %p",
                    'c' => "%a %b %e %H:%M:%S %Y",
                    'v' => "%e-%b-%Y",
                    else => "%a %b %e %H:%M:%S %Z %Y",
                };
                if (!scanFormat(text, pos, expansion, p, narrow)) return false;
            },
            else => return false,
        }
    }
    return true;
}

//------------------------------------------------------------------------------
// parse
//------------------------------------------------------------------------------

/// Split free-form `text` into fields (`Date.parse`/`DateTime.parse`);
/// `null` when it names neither a date nor a time.
pub fn parse(text: []const u8) ?Parsed {
    var buf: [256]u8 = undefined;
    if (text.len > buf.len) return null;
    const s = std.ascii.lowerString(&buf, text);
    var p: Parsed = .{};
    parseTimeInto(s, &p);
    parseDateInto(s, &p);
    if (p.year == null and p.month == null and p.day == null and p.yday == null and p.hour == null) return null;
    return p;
}

/// Find a time (`21:09`, `21:09:04.5`, `9pm`, `9:30 a.m.`), with an
/// optional zone after it, and blank it out of `s` so the date scan
/// doesn't see its digits.
fn parseTimeInto(s: []u8, p: *Parsed) void {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (!std.ascii.isDigit(s[i]) or (i > 0 and std.ascii.isDigit(s[i - 1]))) continue;
        var pos = i;
        const hour = digitsAt(s, &pos, 1, 2) orelse continue;
        var t: Parsed = .{ .hour = hour };
        if (pos < s.len and s[pos] == ':') {
            pos += 1;
            t.min = digitsAt(s, &pos, 2, 2) orelse continue;
            if (pos < s.len and s[pos] == ':') {
                var p2 = pos + 1;
                if (digitsAt(s, &p2, 2, 2)) |sec| {
                    t.sec = sec;
                    pos = p2;
                    if (pos + 1 < s.len and (s[pos] == '.' or s[pos] == ',') and std.ascii.isDigit(s[pos + 1])) {
                        pos += 1;
                        t.nsec = fractionAt(s, &pos, std.math.maxInt(usize)).?;
                    }
                }
            }
            var p2 = pos;
            while (p2 < s.len and s[p2] == ' ') p2 += 1;
            if (meridianAt(s, &p2)) |meridian| {
                t.meridian = meridian;
                pos = p2;
            }
        } else {
            while (pos < s.len and s[pos] == ' ') pos += 1;
            t.meridian = meridianAt(s, &pos) orelse continue;
        }
        if (pos < s.len and std.ascii.isDigit(s[pos])) continue;
        var p2 = pos;
        while (p2 < s.len and s[p2] == ' ') p2 += 1;
        if (parseOffset(s[p2..])) |offset| {
            const end = p2 + offset.len;
            if (end == s.len or !std.ascii.isAlphanumeric(s[end])) {
                t.offset = offset.seconds;
                pos = end;
            }
        }
        p.hour = t.hour;
        p.min = t.min;
        p.sec = t.sec;
        p.nsec = t.nsec;
        p.meridian = t.meridian;
        p.offset = t.offset;
        @memset(s[i..pos], ' ');
        return;
    }
}

const Token = struct {
    kind: enum { num, word, sep },
    start: usize,
    end: usize,

    fn digits(t: Token) usize {
        return t.end - t.start;
    }

    fn value(t: Token, s: []const u8) i64 {
        return std.fmt.parseInt(i64, s[t.start..t.end], 10) catch std.math.maxInt(i64);
    }

    fn isOrdinalSuffix(t: Token, s: []const u8) bool {
        if (t.kind != .word) return false;
        const w = s[t.start..t.end];
        return std.mem.eql(u8, w, "st") or std.mem.eql(u8, w, "nd") or std.mem.eql(u8, w, "rd") or std.mem.eql(u8, w, "th");
    }
};

/// The month a word names: a full name or any prefix of one at least three
/// letters long (`"sep"`, `"sept"`).
fn monthWord(word: []const u8) ?i64 {
    if (word.len < 3) return null;
    for (times.month_names, 1..) |name, i| {
        if (word.len <= name.len and std.ascii.eqlIgnoreCase(word, name[0..word.len])) return @intCast(i);
    }
    return null;
}

/// A year as written: two digits or fewer complete to 1969-2068.
fn writtenYear(t: Token, s: []const u8) i64 {
    const y = t.value(s);
    return if (t.digits() <= 2) completeYear(y) else y;
}

fn parseDateInto(s: []const u8, p: *Parsed) void {
    var tokens: [64]Token = undefined;
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len and count < tokens.len) {
        const start = i;
        if (std.ascii.isDigit(s[i])) {
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            tokens[count] = .{ .kind = .num, .start = start, .end = i };
        } else if (std.ascii.isAlphabetic(s[i])) {
            while (i < s.len and std.ascii.isAlphabetic(s[i])) i += 1;
            tokens[count] = .{ .kind = .word, .start = start, .end = i };
        } else if (s[i] == '-' or s[i] == '/' or s[i] == '.') {
            i += 1;
            tokens[count] = .{ .kind = .sep, .start = start, .end = i };
        } else {
            i += 1;
            continue;
        }
        count += 1;
    }
    const toks = tokens[0..count];

    // `30 Sep 2026`, `Sep 30, 2026`, `30-sep-26`, `September 2026`.
    for (toks, 0..) |t, k| {
        if (t.kind != .word) continue;
        const month = monthWord(s[t.start..t.end]) orelse continue;
        p.month = month;
        var before: ?Token = null;
        var j = k;
        while (j > 0) {
            j -= 1;
            if (toks[j].kind == .sep or toks[j].isOrdinalSuffix(s)) continue;
            if (toks[j].kind == .num and toks[j].digits() <= 2) before = toks[j];
            break;
        }
        var after: [2]Token = undefined;
        var after_count: usize = 0;
        j = k + 1;
        while (j < toks.len and after_count < 2) : (j += 1) {
            if (toks[j].kind == .sep or toks[j].isOrdinalSuffix(s)) continue;
            if (toks[j].kind != .num) break;
            after[after_count] = toks[j];
            after_count += 1;
        }
        if (before) |d| {
            p.day = d.value(s);
            if (after_count > 0) p.year = writtenYear(after[0], s);
        } else if (after_count > 0) {
            if (after[0].digits() <= 2) {
                p.day = after[0].value(s);
                if (after_count > 1) p.year = writtenYear(after[1], s);
            } else {
                p.year = after[0].value(s);
            }
        }
        return;
    }

    // `2026-09-30`, `30/09/2026`, `30.09.2026`, `26/09/30`.
    var k: usize = 0;
    while (k + 4 < toks.len) : (k += 1) {
        const a = toks[k];
        const sep1 = toks[k + 1];
        const b = toks[k + 2];
        const sep2 = toks[k + 3];
        const c = toks[k + 4];
        if (a.kind != .num or sep1.kind != .sep or b.kind != .num or sep2.kind != .sep or c.kind != .num) continue;
        if (s[sep1.start] != s[sep2.start] or a.end != sep1.start or sep1.end != b.start or b.end != sep2.start or sep2.end != c.start) continue;
        if (a.digits() > 2) {
            p.year = a.value(s);
            p.month = b.value(s);
            p.day = c.value(s);
        } else if (c.digits() > 2) {
            p.day = a.value(s);
            p.month = b.value(s);
            p.year = c.value(s);
        } else {
            p.year = writtenYear(a, s);
            p.month = b.value(s);
            p.day = c.value(s);
        }
        return;
    }

    // `9/30` (month/day) and `2026-09` (year-month).
    k = 0;
    while (k + 2 < toks.len) : (k += 1) {
        const a = toks[k];
        const sep = toks[k + 1];
        const b = toks[k + 2];
        if (a.kind != .num or sep.kind != .sep or b.kind != .num or a.end != sep.start or sep.end != b.start) continue;
        if (s[sep.start] == '/') {
            p.month = a.value(s);
            p.day = b.value(s);
            return;
        }
        if (s[sep.start] == '-' and a.digits() == 4) {
            p.year = a.value(s);
            p.month = b.value(s);
            return;
        }
    }

    // A run of digits: `30` (day), `273` (day of year), `0930`, `260930`,
    // `20260930`, or `20260930210904`.
    for (toks) |t| {
        if (t.kind != .num) continue;
        const d = s[t.start..t.end];
        const n = struct {
            fn at(text: []const u8, from: usize, len: usize) i64 {
                return std.fmt.parseInt(i64, text[from..][0..len], 10) catch unreachable;
            }
        }.at;
        switch (d.len) {
            1, 2 => p.day = n(d, 0, d.len),
            3 => p.yday = n(d, 0, 3),
            4 => {
                p.month = n(d, 0, 2);
                p.day = n(d, 2, 2);
            },
            6 => {
                p.year = completeYear(n(d, 0, 2));
                p.month = n(d, 2, 2);
                p.day = n(d, 4, 2);
            },
            8, 14 => {
                p.year = n(d, 0, 4);
                p.month = n(d, 4, 2);
                p.day = n(d, 6, 2);
                if (d.len == 14 and p.hour == null) {
                    p.hour = n(d, 8, 2);
                    p.min = n(d, 10, 2);
                    p.sec = n(d, 12, 2);
                }
            },
            else => {},
        }
        return;
    }
}

/// `Date.iso8601`/`DateTime.iso8601`/`rfc3339`/`xmlschema`: the extended
/// and basic calendar forms, the ordinal form, and a time with a zone.
pub fn parseIso8601(text: []const u8) ?Parsed {
    const formats = [_][]const u8{
        "%Y-%m-%dT%H:%M:%S.%N%z", "%Y-%m-%dT%H:%M:%S%z", "%Y-%m-%dT%H:%M%z",
        "%Y-%m-%dT%H:%M:%S.%N",   "%Y-%m-%dT%H:%M:%S",   "%Y-%m-%dT%H:%M",
        "%Y%m%dT%H%M%S%z",        "%Y%m%dT%H%M%S",       "%Y-%m-%d",
        "%Y%m%d",                 "%Y-%j",               "%Y-%m",
    };
    for (formats) |format| if (strptime(text, format)) |p| return p;
    return null;
}

//------------------------------------------------------------------------------
// Formatting
//------------------------------------------------------------------------------

/// `+hh:mm`, the zone name a `DateTime` shows.
pub fn offsetName(buf: *[16]u8, offset: i32) []const u8 {
    const abs: u32 = @abs(offset);
    const sign: u8 = if (offset < 0) '-' else '+';
    return std.fmt.bufPrint(buf, "{c}{d:0>2}:{d:0>2}", .{ sign, abs / 3600, abs / 60 % 60 }) catch unreachable;
}

/// `Date#inspect`/`DateTime#inspect`: the value's `to_s` followed by the
/// astronomical day number, seconds and nanoseconds into that UTC day,
/// offset, and calendar reform day, as in
/// `#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>`.
pub fn inspect(allocator: Allocator, class_name: []const u8, shown: []const u8, sec: i64, nsec: u32, offset: i32) Allocator.Error![]u8 {
    const days = @divFloor(sec, secs_per_day);
    return std.fmt.allocPrint(allocator, "#<{s}: {s} (({d}j,{d}s,{d}n),{s}{d}s,{d}j)>", .{
        class_name,                   shown,        days + epoch_jd, sec - days * secs_per_day, nsec,
        if (offset < 0) "-" else "+", @abs(offset), italy_jd,
    });
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

const test_today: times.Date = .{ .year = 2026, .month = 9, .day = 30 };

fn expectDate(expected: [3]i64, p: ?Parsed) !void {
    const r = resolve(p orelse return error.TestUnexpectedNull, test_today) orelse return error.TestUnexpectedNull;
    const date = times.civilFromDays(r.localDays());
    try testing.expectEqual(expected, [3]i64{ date.year, date.month, date.day });
}

test "validation: negative fields count from the end" {
    try testing.expectEqual(times.daysFromCivil(2026, 12, 31), civilDays(2026, -1, -1).?);
    try testing.expectEqual(times.daysFromCivil(2024, 2, 29), civilDays(2024, 2, -1).?);
    try testing.expectEqual(@as(?i64, null), civilDays(2026, 2, 29));
    try testing.expectEqual(@as(?i64, null), civilDays(2026, 13, 1));
    try testing.expectEqual(@as(?i64, null), civilDays(2026, 1, 0));
    try testing.expectEqual(times.daysFromCivil(2024, 12, 31), ordinalDays(2024, 366).?);
    try testing.expectEqual(@as(?i64, null), ordinalDays(2026, 366));
}

test "validation: adding months clamps the day" {
    try testing.expectEqual(times.Date{ .year = 2026, .month = 2, .day = 28 }, addMonths(.{ .year = 2026, .month = 1, .day = 31 }, 1));
    try testing.expectEqual(times.Date{ .year = 2025, .month = 12, .day = 31 }, addMonths(.{ .year = 2026, .month = 1, .day = 31 }, -1));
    try testing.expectEqual(times.Date{ .year = 2028, .month = 2, .day = 29 }, addMonths(.{ .year = 2024, .month = 2, .day = 29 }, 48));
    try testing.expectEqual(times.Date{ .year = 2025, .month = 2, .day = 28 }, addMonths(.{ .year = 2024, .month = 2, .day = 29 }, 12));
}

test "offsets: numeric and named zones" {
    try testing.expectEqual(@as(i32, 10800), parseOffset("+03:00").?.seconds);
    try testing.expectEqual(@as(i32, -18000), parseOffset("-0500").?.seconds);
    try testing.expectEqual(@as(usize, 5), parseOffset("-0500x").?.len);
    try testing.expectEqual(@as(i32, 9 * 3600), parseOffset("+9").?.seconds);
    try testing.expectEqual(@as(i32, 0), parseOffset("Z").?.seconds);
    try testing.expectEqual(@as(i32, -7 * 3600), parseOffset("PDT").?.seconds);
    try testing.expectEqual(@as(?Offset, null), parseOffset("Sep"));
    try testing.expectEqual(@as(?Offset, null), parseOffset("+25:00"));
}

test "strptime: conversions, widths, and leftovers" {
    try expectDate(.{ 2026, 9, 30 }, strptime("2026-09-30", "%Y-%m-%d"));
    try expectDate(.{ 2026, 9, 30 }, strptime("20260930", "%Y%m%d"));
    try expectDate(.{ 2026, 9, 30 }, strptime("30/09/26", "%d/%m/%y"));
    try expectDate(.{ 1999, 9, 30 }, strptime("Sep 30 99", "%b %d %y"));
    try expectDate(.{ 2026, 9, 30 }, strptime("Wednesday, September 30, 2026", "%A, %B %d, %Y"));
    try expectDate(.{ 2026, 9, 30 }, strptime("2026 273", "%Y %j"));
    try expectDate(.{ 2026, 9, 15 }, strptime("15", "%d"));
    try expectDate(.{ 2026, 9, 30 }, strptime("1790791744", "%s"));
    try testing.expectEqual(@as(?Parsed, null), strptime("2026-09-30x", "%Y-%m-%d"));
    try testing.expectEqual(@as(?Parsed, null), strptime("2026/09/30", "%Y-%m-%d"));
    try testing.expectEqual(@as(?Parsed, null), strptime("2026", "%Q%"));

    const p = strptime("2026-09-30 09:09:04.25 PM +03:00", "%F %I:%M:%S.%L %p %z").?;
    const r = resolve(p, test_today).?;
    try testing.expectEqual(@as(i32, 10800), r.offset);
    try testing.expectEqual(@as(i128, 1790791744_250_000_000), r.utcNanos());
}

test "strptime: invalid dates don't resolve" {
    try testing.expectEqual(@as(?Resolved, null), resolve(strptime("2026-02-30", "%F").?, test_today));
    try testing.expectEqual(@as(?Resolved, null), resolve(strptime("13:00 pm", "%H:%M %p").?, test_today));
    try testing.expectEqual(@as(?Resolved, null), resolve(.{}, test_today));
}

test "parse: the common date shapes" {
    try expectDate(.{ 2026, 9, 30 }, parse("2026-09-30"));
    try expectDate(.{ 2026, 9, 30 }, parse("2026/9/30"));
    try expectDate(.{ 2026, 9, 30 }, parse("30/09/2026"));
    try expectDate(.{ 2026, 9, 30 }, parse("30.09.2026"));
    try expectDate(.{ 2010, 11, 12 }, parse("10/11/12"));
    try expectDate(.{ 2026, 9, 30 }, parse("Sep 30 2026"));
    try expectDate(.{ 2026, 9, 30 }, parse("September 30, 2026"));
    try expectDate(.{ 2026, 9, 30 }, parse("30th Sept 2026"));
    try expectDate(.{ 2026, 9, 30 }, parse("30-sep-26"));
    try expectDate(.{ 2026, 9, 1 }, parse("September 2026"));
    try expectDate(.{ 2026, 3, 4 }, parse("Mar 4"));
    try expectDate(.{ 2026, 9, 30 }, parse("Wed, 30 Sep 2026 12:00:00 GMT"));
    try expectDate(.{ 2026, 9, 30 }, parse("20260930"));
    try expectDate(.{ 2026, 9, 30 }, parse("260930"));
    try expectDate(.{ 2026, 9, 12 }, parse("12"));
    try expectDate(.{ 2026, 9, 30 }, parse("273"));
    try expectDate(.{ 2026, 9, 30 }, parse("21:09"));
    try testing.expectEqual(@as(?Parsed, null), parse("nonsense"));
    try testing.expectEqual(@as(?Parsed, null), parse(""));
}

test "parse: times and zones" {
    const p = parse("2026-09-30T21:09:04.5+03:00").?;
    try testing.expectEqual(@as(?i64, 21), p.hour);
    try testing.expectEqual(@as(?i64, 4), p.sec);
    try testing.expectEqual(@as(u32, 500_000_000), p.nsec);
    try testing.expectEqual(@as(?i32, 10800), p.offset);
    try testing.expectEqual(@as(?i64, 30), p.day);

    const pm = parse("Sep 30 2026 9:15 pm EST").?;
    const r = resolve(pm, test_today).?;
    try testing.expectEqual(@as(i32, -18000), r.offset);
    try testing.expectEqual(@as(i128, (times.localSeconds(2026, 9, 30, 21, 15, 0) + 18000)) * times.ns_per_s, r.utcNanos());

    const z = parse("2026-09-30 12:00:00Z").?;
    try testing.expectEqual(@as(?i32, 0), z.offset);
    try testing.expectEqual(@as(?i64, 12), parse("12pm").?.hour);
}

test "iso8601: calendar, basic, ordinal, and time forms" {
    try expectDate(.{ 2026, 9, 30 }, parseIso8601("2026-09-30"));
    try expectDate(.{ 2026, 9, 30 }, parseIso8601("20260930"));
    try expectDate(.{ 2026, 9, 30 }, parseIso8601("2026-273"));
    try testing.expectEqual(@as(?i32, -3600), parseIso8601("2026-09-30T21:09:04-01:00").?.offset);
    try testing.expectEqual(@as(u32, 123_000_000), parseIso8601("2026-09-30T21:09:04.123Z").?.nsec);
    try testing.expectEqual(@as(?Parsed, null), parseIso8601("Sep 30 2026"));
}

test "format: offset names and inspect" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("+03:00", offsetName(&buf, 10800));
    try testing.expectEqualStrings("-05:30", offsetName(&buf, -19800));
    const date_sec = times.daysFromCivil(2026, 9, 30) * secs_per_day;
    const text = try inspect(testing.allocator, "Date", "2026-09-30", date_sec, 0, 0);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("#<Date: 2026-09-30 ((2461314j,0s,0n),+0s,2299161j)>", text);
    const dt = try inspect(testing.allocator, "DateTime", "2026-09-30T21:09:04+03:00", 1790791744, 0, 10800);
    defer testing.allocator.free(dt);
    try testing.expectEqualStrings("#<DateTime: 2026-09-30T21:09:04+03:00 ((2461314j,65344s,0n),+10800s,2299161j)>", dt);
}
