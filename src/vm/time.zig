//! Calendar math, time zones, and `strftime` formatting backing the `Time`
//! builtin.
//!
//! A time is an instant (whole seconds since the Unix epoch plus
//! nanoseconds) seen at a UTC offset. `eval.zig` keeps those on a `Time`
//! object's ivars and converts them to a `Moment` to render them. Dates use
//! the proleptic Gregorian calendar, so any year works.
//!
//! The local zone comes from `TZ` the way the C library reads it: a
//! zoneinfo name (`Asia/Tokyo`), a TZif file path, or a POSIX rule string
//! (`EST5EDT,M3.2.0,M11.1.0`), falling back to `/etc/localtime` when `TZ`
//! is unset and to UTC when nothing can be loaded. A TZif file's footer
//! rule covers the instants after its last transition. Only
//! `loadZone` does I/O; everything else is pure and unit-tested here.

const std = @import("std");
const wasi = @import("wasi.zig");

const Allocator = std.mem.Allocator;

/// Nanoseconds per second.
pub const ns_per_s: i64 = std.time.ns_per_s;
const secs_per_day: i64 = 86400;

//------------------------------------------------------------------------------
// Calendar math
//------------------------------------------------------------------------------

/// A proleptic Gregorian calendar date; `month` and `day` are 1-based.
pub const Date = struct { year: i64, month: u8, day: u8 };

/// Days from 1970-01-01 to `year`-`month`-`day` (Howard Hinnant's
/// `days_from_civil`). `day` may run past the end of the month; the extra
/// days carry into the next one.
pub fn daysFromCivil(year: i64, month: u8, day: u8) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = @mod(@as(i64, month) + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + @as(i64, day) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// The date `days` after 1970-01-01 (Hinnant's `civil_from_days`).
pub fn civilFromDays(days: i64) Date {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day = doy - @divFloor(153 * mp + 2, 5) + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    return .{ .year = yoe + era * 400 + @intFromBool(month <= 2), .month = @intCast(month), .day = @intCast(day) };
}

/// Whether `year` is a Gregorian leap year.
pub fn isLeapYear(year: i64) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

/// The number of days in `month` (1-12) of `year`.
pub fn daysInMonth(year: i64, month: u8) u8 {
    return switch (month) {
        2 => if (isLeapYear(year)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// 0 for Sunday through 6 for Saturday.
fn weekday(days: i64) u8 {
    // 1970-01-01 was a Thursday.
    return @intCast(@mod(days + 4, 7));
}

/// The broken-down wall-clock fields of a local time.
pub const Fields = struct {
    year: i64,
    month: u8,
    day: u8,
    hour: u8,
    min: u8,
    sec: u8,
    /// 0 for Sunday through 6 for Saturday.
    wday: u8,
    /// 1 for January 1st.
    yday: u16,
};

/// The fields of `local`, seconds since the epoch as seen on a wall clock.
pub fn fieldsOf(local: i64) Fields {
    const days = @divFloor(local, secs_per_day);
    const rem: u32 = @intCast(local - days * secs_per_day);
    const date = civilFromDays(days);
    return .{
        .year = date.year,
        .month = date.month,
        .day = date.day,
        .hour = @intCast(rem / 3600),
        .min = @intCast(rem / 60 % 60),
        .sec = @intCast(rem % 60),
        .wday = weekday(days),
        .yday = @intCast(days - daysFromCivil(date.year, 1, 1) + 1),
    };
}

/// Wall-clock seconds since the epoch for the given fields (the inverse of
/// `fieldsOf`).
pub fn localSeconds(year: i64, month: u8, day: u8, hour: i64, min: i64, sec: i64) i64 {
    return daysFromCivil(year, month, day) * secs_per_day + hour * 3600 + min * 60 + sec;
}

/// The ISO 8601 week-numbering year and week (1-53) of a date.
pub fn isoWeek(f: Fields) struct { year: i64, week: u8 } {
    const monday_based: i64 = @mod(@as(i64, f.wday) + 6, 7) + 1;
    const week = @divFloor(@as(i64, f.yday) - monday_based + 10, 7);
    if (week < 1) return .{ .year = f.year - 1, .week = isoWeeksIn(f.year - 1) };
    if (week > isoWeeksIn(f.year)) return .{ .year = f.year + 1, .week = 1 };
    return .{ .year = f.year, .week = @intCast(week) };
}

fn isoWeeksIn(year: i64) u8 {
    const p = struct {
        fn f(y: i64) i64 {
            return @mod(y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400), 7);
        }
    }.f;
    return if (p(year) == 4 or p(year - 1) == 3) 53 else 52;
}

/// English month names, January first (`Date::MONTHNAMES` without the
/// leading nil).
pub const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
/// English day names, Sunday first (`Date::DAYNAMES`).
pub const day_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };

/// The month (1-12) a name or three-letter abbreviation (`"jan"`, `"Sep"`)
/// stands for.
pub fn monthFromName(name: []const u8) ?u8 {
    for (month_names, 1..) |full, i| {
        if (std.ascii.eqlIgnoreCase(name, full) or std.ascii.eqlIgnoreCase(name, full[0..3])) return @intCast(i);
    }
    return null;
}

//------------------------------------------------------------------------------
// UTC offsets
//------------------------------------------------------------------------------

/// How a `Time` is placed: in UTC, in the local zone, or at a fixed
/// offset (seconds east of UTC).
pub const Placement = union(enum) {
    utc,
    local,
    fixed: i32,
};

/// Parse a `Time` zone argument: `"+09:00"`, `"-0500"`, `"+09"`,
/// `"+09:00:30"`, `"UTC"`, `"Z"`, or a military letter (`"A"`..`"I"`,
/// `"K"`..`"Z"`). `"-00:00"` means UTC, as in Ruby. `null` when it isn't
/// one of those.
pub fn parseUtcOffset(text: []const u8) ?Placement {
    if (std.mem.eql(u8, text, "UTC") or std.mem.eql(u8, text, "Z") or std.mem.eql(u8, text, "-00:00")) return .utc;
    if (text.len == 1) {
        const c = text[0];
        const hours: i32 = switch (c) {
            'A'...'I' => c - 'A' + 1,
            'K'...'M' => c - 'K' + 10,
            'N'...'Y' => -@as(i32, c - 'N' + 1),
            else => return null,
        };
        return .{ .fixed = hours * 3600 };
    }
    if (text.len < 3 or (text[0] != '+' and text[0] != '-')) return null;
    const digits = text[1..];
    var parts: [3]i32 = .{ 0, 0, 0 };
    if (std.mem.indexOfScalar(u8, digits, ':') != null) {
        var it = std.mem.splitScalar(u8, digits, ':');
        var i: usize = 0;
        while (it.next()) |part| : (i += 1) {
            if (i == 3 or part.len != 2) return null;
            parts[i] = std.fmt.parseInt(i32, part, 10) catch return null;
        }
        if (i < 2) return null;
    } else {
        if (digits.len != 2 and digits.len != 4 and digits.len != 6) return null;
        var i: usize = 0;
        while (i * 2 < digits.len) : (i += 1) {
            parts[i] = std.fmt.parseInt(i32, digits[i * 2 .. i * 2 + 2], 10) catch return null;
        }
    }
    if (parts[0] > 23 or parts[1] > 59 or parts[2] > 59) return null;
    const seconds = parts[0] * 3600 + parts[1] * 60 + parts[2];
    return .{ .fixed = if (text[0] == '-') -seconds else seconds };
}

/// The pieces of `Time.new`'s string form, unvalidated.
pub const Parsed = struct {
    year: i64,
    month: i64,
    day: i64,
    hour: i64,
    min: i64,
    sec: i64,
    nsec: u32 = 0,
    zone: ?[]const u8 = null,
};

/// Parse `"2026-09-30 21:09:04[.frac][ zone]"` (a `T` may separate the
/// date and time, and the zone may follow the time directly, as in
/// `...04Z`); `null` when it doesn't have that shape.
pub fn parseTimeString(text: []const u8) ?Parsed {
    var pos: usize = 0;
    const Scan = struct {
        fn digits(t: []const u8, p: *usize, min: usize, max: usize) ?i64 {
            const start = p.*;
            while (p.* < t.len and p.* - start < max and std.ascii.isDigit(t[p.*])) p.* += 1;
            if (p.* - start < min) return null;
            return std.fmt.parseInt(i64, t[start..p.*], 10) catch null;
        }
        fn char(t: []const u8, p: *usize, c: u8) bool {
            if (p.* >= t.len or t[p.*] != c) return false;
            p.* += 1;
            return true;
        }
    };
    const negative = Scan.char(text, &pos, '-');
    const year = Scan.digits(text, &pos, 4, 12) orelse return null;
    if (!Scan.char(text, &pos, '-')) return null;
    const month = Scan.digits(text, &pos, 2, 2) orelse return null;
    if (!Scan.char(text, &pos, '-')) return null;
    const day = Scan.digits(text, &pos, 2, 2) orelse return null;
    if (!Scan.char(text, &pos, ' ') and !Scan.char(text, &pos, 'T')) return null;
    const hour = Scan.digits(text, &pos, 2, 2) orelse return null;
    if (!Scan.char(text, &pos, ':')) return null;
    const min = Scan.digits(text, &pos, 2, 2) orelse return null;
    if (!Scan.char(text, &pos, ':')) return null;
    const sec = Scan.digits(text, &pos, 2, 2) orelse return null;
    var result: Parsed = .{ .year = if (negative) -year else year, .month = month, .day = day, .hour = hour, .min = min, .sec = sec };
    if (Scan.char(text, &pos, '.')) {
        const start = pos;
        while (pos < text.len and std.ascii.isDigit(text[pos])) pos += 1;
        if (pos == start) return null;
        var nsec: u32 = 0;
        for (0..9) |i| nsec = nsec * 10 + if (start + i < pos) text[start + i] - '0' else 0;
        result.nsec = nsec;
    }
    while (pos < text.len and text[pos] == ' ') pos += 1;
    if (pos < text.len) result.zone = text[pos..];
    return result;
}

//------------------------------------------------------------------------------
// Time zones
//------------------------------------------------------------------------------

/// What a zone says about one instant.
pub const Local = struct {
    /// Seconds east of UTC.
    offset: i32,
    abbr: []const u8,
    isdst: bool,
};

/// A POSIX TZ rule (`EST5EDT,M3.2.0,M11.1.0`): a standard offset and, when
/// there's summer time, its offset and the yearly dates it starts and ends.
pub const Rule = struct {
    std_abbr: []const u8,
    /// Seconds east of UTC (POSIX writes them west, so `EST5` is -18000).
    std_offset: i32,
    dst: ?Dst = null,

    /// The summer-time half of a rule: its abbreviation, offset, and the local
    /// times it starts and ends each year.
    pub const Dst = struct {
        abbr: []const u8,
        offset: i32,
        start: Day,
        /// Seconds after local midnight, in standard time.
        start_time: i32 = 7200,
        end: Day,
        /// Seconds after local midnight, in summer time.
        end_time: i32 = 7200,
    };

    /// A day of the year in one of POSIX TZ's three notations.
    pub const Day = union(enum) {
        /// `Jn`: 1-365, never counting February 29th.
        julian: u16,
        /// `n`: 0-365, counting February 29th.
        zero_based: u16,
        /// `Mm.w.d`: day `d` (0 = Sunday) of week `w` (5 = the last) of
        /// month `m`.
        month_week: struct { month: u8, week: u8, day: u8 },

        /// Days from the epoch to this day in `year`.
        fn inYear(d: Day, year: i64) i64 {
            const jan1 = daysFromCivil(year, 1, 1);
            switch (d) {
                .julian => |n| return jan1 + n - 1 + @intFromBool(isLeapYear(year) and n >= 60),
                .zero_based => |n| return jan1 + n,
                .month_week => |mwd| {
                    const first = daysFromCivil(year, mwd.month, 1);
                    var day = first + @mod(@as(i64, mwd.day) - weekday(first) + 7, 7) + (@as(i64, mwd.week) - 1) * 7;
                    while (day >= first + daysInMonth(year, mwd.month)) day -= 7;
                    return day;
                },
            }
        }
    };

    /// The offset, abbreviation and DST flag in effect at Unix time `t`.
    pub fn lookup(r: Rule, t: i64) Local {
        const standard: Local = .{ .offset = r.std_offset, .abbr = r.std_abbr, .isdst = false };
        const dst = r.dst orelse return standard;
        const year = fieldsOf(t + r.std_offset).year;
        const start = dst.start.inYear(year) * secs_per_day + dst.start_time - r.std_offset;
        const end = dst.end.inYear(year) * secs_per_day + dst.end_time - dst.offset;
        // In the southern hemisphere summer time spans the new year.
        const in_dst = if (start < end) t >= start and t < end else !(t >= end and t < start);
        return if (in_dst) .{ .offset = dst.offset, .abbr = dst.abbr, .isdst = true } else standard;
    }

    /// Parse a POSIX TZ string; `null` when it's malformed.
    pub fn parse(text: []const u8) ?Rule {
        var p: RuleParser = .{ .text = text };
        return p.rule();
    }
};

const RuleParser = struct {
    text: []const u8,
    pos: usize = 0,

    fn peek(p: *RuleParser) ?u8 {
        return if (p.pos < p.text.len) p.text[p.pos] else null;
    }

    fn eat(p: *RuleParser, c: u8) bool {
        if (p.peek() != c) return false;
        p.pos += 1;
        return true;
    }

    fn rule(p: *RuleParser) ?Rule {
        const std_abbr = p.abbr() orelse return null;
        const std_offset = -(p.offset() orelse return null);
        var r: Rule = .{ .std_abbr = std_abbr, .std_offset = std_offset };
        if (p.peek() == null) return r;
        const dst_abbr = p.abbr() orelse return null;
        const dst_offset = if (p.peek() != null and p.peek() != ',') -(p.offset() orelse return null) else std_offset + 3600;
        var dst: Rule.Dst = .{
            .abbr = dst_abbr,
            .offset = dst_offset,
            // The US rules, the POSIX default when a string gives none.
            .start = .{ .month_week = .{ .month = 3, .week = 2, .day = 0 } },
            .end = .{ .month_week = .{ .month = 11, .week = 1, .day = 0 } },
        };
        if (p.eat(',')) {
            dst.start = p.day() orelse return null;
            if (p.eat('/')) dst.start_time = p.offset() orelse return null;
            if (!p.eat(',')) return null;
            dst.end = p.day() orelse return null;
            if (p.eat('/')) dst.end_time = p.offset() orelse return null;
        }
        if (p.peek() != null) return null;
        r.dst = dst;
        return r;
    }

    /// `EST`, or a quoted `<+09>`.
    fn abbr(p: *RuleParser) ?[]const u8 {
        const start = p.pos;
        if (p.eat('<')) {
            const close = std.mem.indexOfScalarPos(u8, p.text, p.pos, '>') orelse return null;
            p.pos = close + 1;
            return p.text[start + 1 .. close];
        }
        while (p.peek()) |c| : (p.pos += 1) if (!std.ascii.isAlphabetic(c)) break;
        return if (p.pos - start >= 3) p.text[start..p.pos] else null;
    }

    fn number(p: *RuleParser) ?i32 {
        const start = p.pos;
        while (p.peek()) |c| : (p.pos += 1) if (!std.ascii.isDigit(c)) break;
        if (p.pos == start) return null;
        return std.fmt.parseInt(i32, p.text[start..p.pos], 10) catch null;
    }

    /// `[+-]hh[:mm[:ss]]` in seconds, as written (west-positive for an
    /// offset).
    fn offset(p: *RuleParser) ?i32 {
        const negative = p.eat('-');
        if (!negative) _ = p.eat('+');
        var seconds = (p.number() orelse return null) * 3600;
        if (p.eat(':')) seconds += (p.number() orelse return null) * 60;
        if (p.eat(':')) seconds += p.number() orelse return null;
        return if (negative) -seconds else seconds;
    }

    fn day(p: *RuleParser) ?Rule.Day {
        if (p.eat('J')) {
            const n = p.number() orelse return null;
            return if (n >= 1 and n <= 365) .{ .julian = @intCast(n) } else null;
        }
        if (p.eat('M')) {
            const month = p.number() orelse return null;
            if (!p.eat('.')) return null;
            const week = p.number() orelse return null;
            if (!p.eat('.')) return null;
            const d = p.number() orelse return null;
            if (month < 1 or month > 12 or week < 1 or week > 5 or d > 6) return null;
            return .{ .month_week = .{ .month = @intCast(month), .week = @intCast(week), .day = @intCast(d) } };
        }
        const n = p.number() orelse return null;
        return if (n <= 365) .{ .zero_based = @intCast(n) } else null;
    }
};

/// A time zone: UTC, a POSIX TZ rule, or a compiled zoneinfo (TZif) file.
pub const Zone = union(enum) {
    utc,
    rule: Rule,
    tzif: Tzif,

    /// A parsed zoneinfo file and the rule its footer gives for later times.
    pub const Tzif = struct {
        tz: std.tz.Tz,
        /// The footer rule, for instants after the last transition.
        rule: ?Rule,
    };

    /// The offset, abbreviation and DST flag in effect at Unix time `t`.
    pub fn lookup(z: Zone, t: i64) Local {
        switch (z) {
            .utc => return .{ .offset = 0, .abbr = "UTC", .isdst = false },
            .rule => |r| return r.lookup(t),
            .tzif => |f| {
                const transitions = f.tz.transitions;
                if (transitions.len == 0 or t < transitions[0].ts) {
                    if (transitions.len == 0) if (f.rule) |r| return r.lookup(t);
                    return fromTimetype(firstStandardType(f.tz));
                }
                if (t >= transitions[transitions.len - 1].ts) if (f.rule) |r| return r.lookup(t);
                // The last transition at or before `t`.
                var lo: usize = 0;
                var hi: usize = transitions.len;
                while (hi - lo > 1) {
                    const mid = (lo + hi) / 2;
                    if (transitions[mid].ts <= t) lo = mid else hi = mid;
                }
                return fromTimetype(transitions[lo].timetype);
            },
        }
    }

    /// The instant a wall-clock time in this zone names. A time skipped by
    /// a forward jump lands after it; a repeated one picks the earlier.
    pub fn localToUtc(z: Zone, local: i64) i64 {
        const guess = local - z.lookup(local).offset;
        const second = local - z.lookup(guess).offset;
        const earlier = local - z.lookup(second - 3600).offset;
        return if (z.lookup(earlier).offset == local - earlier) @min(earlier, second) else second;
    }
};

fn fromTimetype(tt: *const std.tz.Timetype) Local {
    return .{ .offset = tt.offset, .abbr = tt.name(), .isdst = tt.isDst() };
}

fn firstStandardType(tz: std.tz.Tz) *const std.tz.Timetype {
    for (tz.timetypes) |*tt| if (!tt.isDst()) return tt;
    return &tz.timetypes[0];
}

/// The zone `TZ` names (see the file comment), or `/etc/localtime` when
/// `tz` is `null`.
pub fn loadZone(allocator: Allocator, io: std.Io, tz: ?[]const u8) Zone {
    const spec_raw = tz orelse return loadTzif(allocator, io, "/etc/localtime") orelse .utc;
    const spec = if (std.mem.startsWith(u8, spec_raw, ":")) spec_raw[1..] else spec_raw;
    if (spec.len == 0 or std.mem.eql(u8, spec, "UTC") or std.mem.eql(u8, spec, "GMT")) return .utc;
    if (spec[0] == '/') return loadTzif(allocator, io, spec) orelse .utc;
    if (std.mem.indexOf(u8, spec, "..") == null) {
        const path = std.fmt.allocPrint(allocator, "/usr/share/zoneinfo/{s}", .{spec}) catch return .utc;
        if (loadTzif(allocator, io, path)) |zone| return zone;
    }
    if (Rule.parse(spec)) |r| return .{ .rule = r };
    return .utc;
}

fn loadTzif(allocator: Allocator, io: std.Io, path: []const u8) ?Zone {
    const at = wasi.resolve(path);
    const bytes = at.dir.readFileAlloc(io, at.path, allocator, .limited(1 << 20)) catch return null;
    return parseTzif(allocator, bytes);
}

/// A zone from the contents of a zoneinfo (TZif) file, or null when they
/// don't parse or define no time types.
pub fn parseTzif(allocator: Allocator, bytes: []const u8) ?Zone {
    var reader: std.Io.Reader = .fixed(bytes);
    const tz = std.tz.Tz.parse(allocator, &reader) catch return null;
    if (tz.timetypes.len == 0) return null;
    const rule = if (tz.footer) |footer| Rule.parse(footer) else null;
    return .{ .tzif = .{ .tz = tz, .rule = rule } };
}

//------------------------------------------------------------------------------
// Formatting
//------------------------------------------------------------------------------

/// A time as it's rendered: the instant, the offset it's seen at, and the
/// zone name `%Z` shows (`null` for a fixed offset).
pub const Moment = struct {
    sec: i64,
    nsec: u32 = 0,
    offset: i32 = 0,
    zone: ?[]const u8 = null,
    utc: bool = false,

    /// The calendar fields of the moment in its own offset.
    pub fn fields(m: Moment) Fields {
        return fieldsOf(m.sec + m.offset);
    }
};

/// `Time#to_s` (`2026-09-30 21:09:04 +0300`, or `... UTC`), or with
/// `inspect` the same with any fraction of a second after the seconds.
pub fn toString(allocator: Allocator, m: Moment, inspect: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try formatInto(&out, allocator, "%Y-%m-%d %H:%M:%S", m);
    if (inspect and m.nsec != 0) {
        var digits: [9]u8 = undefined;
        _ = std.fmt.bufPrint(&digits, "{d:0>9}", .{m.nsec}) catch unreachable;
        const trimmed = std.mem.trimEnd(u8, &digits, "0");
        try out.append(allocator, '.');
        try out.appendSlice(allocator, trimmed);
    }
    try formatInto(&out, allocator, if (m.utc) " UTC" else " %z", m);
    return out.toOwnedSlice(allocator);
}

/// `Time#iso8601(fraction_digits)`: `2026-09-30T21:09:04+03:00`, or
/// ending in `Z` in UTC.
pub fn iso8601(allocator: Allocator, m: Moment, fraction_digits: u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try formatInto(&out, allocator, "%Y-%m-%dT%H:%M:%S", m);
    if (fraction_digits > 0) {
        try out.append(allocator, '.');
        try appendFraction(&out, allocator, m.nsec, fraction_digits);
    }
    try formatInto(&out, allocator, if (m.utc) "Z" else "%:z", m);
    return out.toOwnedSlice(allocator);
}

/// `Time#strftime`.
pub fn strftime(allocator: Allocator, format: []const u8, m: Moment) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try formatInto(&out, allocator, format, m);
    return out.toOwnedSlice(allocator);
}

/// The first `digits` digits of the fraction of a second, zero-filled past
/// nanoseconds (`%N`'s behavior).
fn appendFraction(out: *std.ArrayList(u8), allocator: Allocator, nsec: u32, digits: usize) Allocator.Error!void {
    var buf: [9]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{d:0>9}", .{nsec}) catch unreachable;
    try out.appendSlice(allocator, buf[0..@min(digits, 9)]);
    if (digits > 9) try out.appendNTimes(allocator, '0', digits - 9);
}

/// A `%z`-style offset: `+hhmm`, or with `colons` 1 `+hh:mm` and 2
/// `+hh:mm:ss`.
fn appendOffset(out: *std.ArrayList(u8), allocator: Allocator, offset: i32, colons: usize) Allocator.Error!void {
    const abs: u32 = @abs(offset);
    const sign: u8 = if (offset < 0) '-' else '+';
    const h = abs / 3600;
    const mi = abs / 60 % 60;
    const s = abs % 60;
    var buf: [16]u8 = undefined;
    const text = switch (colons) {
        0 => std.fmt.bufPrint(&buf, "{c}{d:0>2}{d:0>2}", .{ sign, h, mi }),
        1 => std.fmt.bufPrint(&buf, "{c}{d:0>2}:{d:0>2}", .{ sign, h, mi }),
        else => std.fmt.bufPrint(&buf, "{c}{d:0>2}:{d:0>2}:{d:0>2}", .{ sign, h, mi, s }),
    } catch unreachable;
    try out.appendSlice(allocator, text);
}

const Padding = enum { default, none, space, zero };

fn formatInto(out: *std.ArrayList(u8), allocator: Allocator, format: []const u8, m: Moment) Allocator.Error!void {
    const f = m.fields();
    var i: usize = 0;
    while (i < format.len) {
        const c = format[i];
        if (c != '%' or i + 1 == format.len) {
            try out.append(allocator, c);
            i += 1;
            continue;
        }
        const start = i;
        i += 1;
        // Flags, then a width, then `:`s (for `%z`), then the conversion.
        var padding: Padding = .default;
        var upcase = false;
        var swapcase = false;
        while (i < format.len) : (i += 1) {
            switch (format[i]) {
                '-' => padding = .none,
                '_' => padding = .space,
                '0' => padding = .zero,
                '^' => upcase = true,
                '#' => swapcase = true,
                else => break,
            }
        }
        var width: ?usize = null;
        while (i < format.len and std.ascii.isDigit(format[i])) : (i += 1) {
            width = (width orelse 0) * 10 + (format[i] - '0');
        }
        var colons: usize = 0;
        while (i < format.len and format[i] == ':') : (i += 1) colons += 1;
        if (i == format.len) {
            try out.appendSlice(allocator, format[start..]);
            break;
        }
        const conversion = format[i];
        i += 1;
        if (colons > 0 and conversion != 'z') {
            try out.appendSlice(allocator, format[start..i]);
            continue;
        }

        const Piece = union(enum) {
            number: struct { value: i64, width: usize, pad: u8 = '0' },
            text: []const u8,
            /// Rendered straight into `out`, then padded as text.
            formatted,
        };
        const mark = out.items.len;
        const hour12: i64 = if (f.hour % 12 == 0) 12 else f.hour % 12;
        const piece: Piece = switch (conversion) {
            'Y' => .{ .number = .{ .value = f.year, .width = if (f.year < 0) 5 else 4 } },
            'C' => .{ .number = .{ .value = @divFloor(f.year, 100), .width = 2 } },
            'y' => .{ .number = .{ .value = @mod(f.year, 100), .width = 2 } },
            'm' => .{ .number = .{ .value = f.month, .width = 2 } },
            'd' => .{ .number = .{ .value = f.day, .width = 2 } },
            'e' => .{ .number = .{ .value = f.day, .width = 2, .pad = ' ' } },
            'j' => .{ .number = .{ .value = f.yday, .width = 3 } },
            'H' => .{ .number = .{ .value = f.hour, .width = 2 } },
            'k' => .{ .number = .{ .value = f.hour, .width = 2, .pad = ' ' } },
            'I' => .{ .number = .{ .value = hour12, .width = 2 } },
            'l' => .{ .number = .{ .value = hour12, .width = 2, .pad = ' ' } },
            'M' => .{ .number = .{ .value = f.min, .width = 2 } },
            'S' => .{ .number = .{ .value = f.sec, .width = 2 } },
            'u' => .{ .number = .{ .value = if (f.wday == 0) 7 else f.wday, .width = 1 } },
            'w' => .{ .number = .{ .value = f.wday, .width = 1 } },
            's' => .{ .number = .{ .value = m.sec, .width = 1 } },
            'U' => .{ .number = .{ .value = @divFloor(@as(i64, f.yday) - 1 + 7 - f.wday, 7), .width = 2 } },
            'W' => .{ .number = .{ .value = @divFloor(@as(i64, f.yday) - 1 + 7 - @mod(@as(i64, f.wday) + 6, 7), 7), .width = 2 } },
            'G' => .{ .number = .{ .value = isoWeek(f).year, .width = 4 } },
            'g' => .{ .number = .{ .value = @mod(isoWeek(f).year, 100), .width = 2 } },
            'V' => .{ .number = .{ .value = isoWeek(f).week, .width = 2 } },
            'L', 'N' => blk: {
                // The width is the number of digits, not padding.
                try appendFraction(out, allocator, m.nsec, width orelse if (conversion == 'L') 3 else 9);
                width = null;
                break :blk .formatted;
            },
            'z' => blk: {
                try appendOffset(out, allocator, m.offset, colons);
                break :blk .formatted;
            },
            'Z' => .{ .text = if (m.utc) "UTC" else m.zone orelse "" },
            'A' => .{ .text = day_names[f.wday] },
            'a' => .{ .text = day_names[f.wday][0..3] },
            'B' => .{ .text = month_names[f.month - 1] },
            'b', 'h' => .{ .text = month_names[f.month - 1][0..3] },
            'p' => .{ .text = if (f.hour < 12) "AM" else "PM" },
            'P' => .{ .text = if (f.hour < 12) "am" else "pm" },
            'n' => .{ .text = "\n" },
            't' => .{ .text = "\t" },
            '%' => .{ .text = "%" },
            'F', 'T', 'D', 'x', 'X', 'R', 'r', 'c', 'v', '+' => blk: {
                const expansion = switch (conversion) {
                    'F' => "%Y-%m-%d",
                    'T', 'X' => "%H:%M:%S",
                    'D', 'x' => "%m/%d/%y",
                    'R' => "%H:%M",
                    'r' => "%I:%M:%S %p",
                    'c' => "%a %b %e %H:%M:%S %Y",
                    'v' => "%e-%^b-%Y",
                    else => "%a %b %e %H:%M:%S %Z %Y",
                };
                try formatInto(out, allocator, expansion, m);
                break :blk .formatted;
            },
            else => {
                // Not a conversion: kept as written.
                try out.appendSlice(allocator, format[start..i]);
                continue;
            },
        };

        switch (piece) {
            .number => |num| {
                const pad: ?u8 = switch (padding) {
                    .default => num.pad,
                    .none => null,
                    .space => ' ',
                    .zero => '0',
                };
                var buf: [24]u8 = undefined;
                const digits = std.fmt.bufPrint(&buf, "{d}", .{@abs(num.value)}) catch unreachable;
                const total = width orelse num.width;
                const len = digits.len + @intFromBool(num.value < 0);
                const fill = if (pad != null and total > len) total - len else 0;
                if (pad == ' ') try out.appendNTimes(allocator, ' ', fill);
                if (num.value < 0) try out.append(allocator, '-');
                if (pad == '0') try out.appendNTimes(allocator, '0', fill);
                try out.appendSlice(allocator, digits);
            },
            .text => |text| try out.appendSlice(allocator, text),
            .formatted => {},
        }
        if (piece != .number) {
            const rendered = out.items[mark..];
            if (upcase or (swapcase and conversion != 'p')) {
                for (rendered) |*ch| ch.* = std.ascii.toUpper(ch.*);
            } else if (swapcase) {
                for (rendered) |*ch| ch.* = std.ascii.toLower(ch.*);
            }
            if (width) |w| if (w > rendered.len and padding != .none) {
                const pad: u8 = if (padding == .zero) '0' else ' ';
                const fill = try allocator.alloc(u8, w - rendered.len);
                defer allocator.free(fill);
                @memset(fill, pad);
                try out.insertSlice(allocator, mark, fill);
            };
        }
    }
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

test "calendar: civil dates round-trip through day counts" {
    try testing.expectEqual(@as(i64, 0), daysFromCivil(1970, 1, 1));
    try testing.expectEqual(@as(i64, 10957), daysFromCivil(2000, 1, 1));
    try testing.expectEqual(@as(i64, -1), daysFromCivil(1969, 12, 31));
    const cases = [_]i64{ -719468, -1, 0, 59, 10957, 11016, 20726, 2932896 };
    for (cases) |days| {
        const d = civilFromDays(days);
        try testing.expectEqual(days, daysFromCivil(d.year, d.month, d.day));
    }
    const leap = civilFromDays(daysFromCivil(2024, 2, 29));
    try testing.expectEqual(Date{ .year = 2024, .month = 2, .day = 29 }, leap);
    // Day overflow carries into the next month.
    try testing.expectEqual(daysFromCivil(2001, 3, 3), daysFromCivil(2001, 2, 31));
}

test "calendar: fields, weekdays, and ISO weeks" {
    const f = fieldsOf(1790622544); // 2026-09-28 19:09:04 UTC, a Monday
    try testing.expectEqual(@as(i64, 2026), f.year);
    try testing.expectEqual(@as(u8, 9), f.month);
    try testing.expectEqual(@as(u8, 28), f.day);
    try testing.expectEqual(@as(u8, 19), f.hour);
    try testing.expectEqual(@as(u8, 9), f.min);
    try testing.expectEqual(@as(u8, 4), f.sec);
    try testing.expectEqual(@as(u8, 1), f.wday);
    try testing.expectEqual(@as(u16, 271), f.yday);
    try testing.expectEqual(@as(i64, 1790622544), localSeconds(2026, 9, 28, 19, 9, 4));

    const before_epoch = fieldsOf(-1);
    try testing.expectEqual(@as(i64, 1969), before_epoch.year);
    try testing.expectEqual(@as(u8, 23), before_epoch.hour);
    try testing.expectEqual(@as(u8, 59), before_epoch.sec);

    // 2021-01-03 falls in ISO week 53 of 2020; 2024-12-30 in week 1 of 2025.
    const w1 = isoWeek(fieldsOf(localSeconds(2021, 1, 3, 0, 0, 0)));
    try testing.expectEqual(@as(i64, 2020), w1.year);
    try testing.expectEqual(@as(u8, 53), w1.week);
    const w2 = isoWeek(fieldsOf(localSeconds(2024, 12, 30, 0, 0, 0)));
    try testing.expectEqual(@as(i64, 2025), w2.year);
    try testing.expectEqual(@as(u8, 1), w2.week);
}

test "offsets: parseUtcOffset accepts Ruby's zone arguments" {
    try testing.expectEqual(Placement{ .fixed = 32400 }, parseUtcOffset("+09:00").?);
    try testing.expectEqual(Placement{ .fixed = -18000 }, parseUtcOffset("-0500").?);
    try testing.expectEqual(Placement{ .fixed = 3600 }, parseUtcOffset("+01").?);
    try testing.expectEqual(Placement{ .fixed = 19830 }, parseUtcOffset("+05:30:30").?);
    try testing.expectEqual(Placement.utc, parseUtcOffset("UTC").?);
    try testing.expectEqual(Placement.utc, parseUtcOffset("Z").?);
    try testing.expectEqual(Placement.utc, parseUtcOffset("-00:00").?);
    try testing.expectEqual(Placement{ .fixed = 3600 }, parseUtcOffset("A").?);
    try testing.expectEqual(Placement{ .fixed = -43200 }, parseUtcOffset("Y").?);
    try testing.expect(parseUtcOffset("+24:00") == null);
    try testing.expect(parseUtcOffset("09:00") == null);
    try testing.expect(parseUtcOffset("+9:00") == null);
    try testing.expect(parseUtcOffset("J") == null);
}

test "offsets: parseTimeString splits Time.new's string form" {
    const p = parseTimeString("2026-09-30 21:09:04.25 +09:00").?;
    try testing.expectEqual(@as(i64, 2026), p.year);
    try testing.expectEqual(@as(i64, 9), p.month);
    try testing.expectEqual(@as(i64, 30), p.day);
    try testing.expectEqual(@as(i64, 21), p.hour);
    try testing.expectEqual(@as(i64, 4), p.sec);
    try testing.expectEqual(@as(u32, 250000000), p.nsec);
    try testing.expectEqualStrings("+09:00", p.zone.?);
    const z = parseTimeString("2026-09-30T00:00:00Z").?;
    try testing.expectEqualStrings("Z", z.zone.?);
    try testing.expect(parseTimeString("2026-09-30 00:00:00").?.zone == null);
    try testing.expect(parseTimeString("2026-09-30") == null);
    try testing.expect(parseTimeString("26-09-30 00:00:00") == null);
    try testing.expect(parseTimeString("2026-09-30 00:00:00.") == null);
}

test "zones: TZif files load with their footer rule" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const zone = loadZone(arena.allocator(), io, "America/New_York");
    if (zone != .tzif) return error.SkipZigTest; // No zoneinfo database here.
    const winter = zone.lookup(localSeconds(1990, 1, 15, 12, 0, 0));
    try testing.expectEqual(@as(i32, -18000), winter.offset);
    try testing.expectEqualStrings("EST", winter.abbr);
    const summer = zone.lookup(localSeconds(2090, 7, 15, 12, 0, 0));
    try testing.expectEqual(@as(i32, -14400), summer.offset);
    try testing.expectEqualStrings("EDT", summer.abbr);
    try testing.expect(loadZone(arena.allocator(), io, "UTC") == .utc);
    try testing.expect(loadZone(arena.allocator(), io, "No/Such_Zone") == .utc);
}

test "zones: POSIX rules switch to summer time on the right instants" {
    const r = Rule.parse("EST5EDT,M3.2.0,M11.1.0").?;
    const zone: Zone = .{ .rule = r };
    // 2026-03-08 06:59:59 UTC is 01:59:59 EST; a second later it's 03:00 EDT.
    const before = zone.lookup(localSeconds(2026, 3, 8, 6, 59, 59));
    try testing.expectEqual(@as(i32, -18000), before.offset);
    try testing.expectEqualStrings("EST", before.abbr);
    const after = zone.lookup(localSeconds(2026, 3, 8, 7, 0, 0));
    try testing.expectEqual(@as(i32, -14400), after.offset);
    try testing.expectEqualStrings("EDT", after.abbr);
    try testing.expect(after.isdst);
    // 2026-11-01 06:00 UTC is 01:00 EST, after falling back from 02:00 EDT.
    try testing.expectEqual(@as(i32, -14400), zone.lookup(localSeconds(2026, 11, 1, 5, 59, 59)).offset);
    try testing.expectEqual(@as(i32, -18000), zone.lookup(localSeconds(2026, 11, 1, 6, 0, 0)).offset);
    // Wall-clock times convert back to instants in either season.
    try testing.expectEqual(localSeconds(2026, 7, 4, 16, 0, 0), zone.localToUtc(localSeconds(2026, 7, 4, 12, 0, 0)));
    try testing.expectEqual(localSeconds(2026, 1, 1, 5, 0, 0), zone.localToUtc(localSeconds(2026, 1, 1, 0, 0, 0)));

    // Southern hemisphere: summer time spans the new year.
    const sydney: Zone = .{ .rule = Rule.parse("AEST-10AEDT,M10.1.0,M4.1.0/3").? };
    try testing.expectEqual(@as(i32, 39600), sydney.lookup(localSeconds(2026, 1, 15, 0, 0, 0)).offset);
    try testing.expectEqual(@as(i32, 36000), sydney.lookup(localSeconds(2026, 7, 15, 0, 0, 0)).offset);

    const quoted = Rule.parse("<+0530>-5:30").?;
    try testing.expectEqualStrings("+0530", quoted.std_abbr);
    try testing.expectEqual(@as(i32, 19800), quoted.std_offset);
    try testing.expect(Rule.parse("EST") == null);
    try testing.expect(Rule.parse("EST5EDT,M3.2.0") == null);
}

test "format: to_s, inspect, and iso8601" {
    const m: Moment = .{ .sec = 1790622544, .nsec = 500000000, .offset = 10800, .zone = "EAT" };
    const a = testing.allocator;
    const s = try toString(a, m, false);
    defer a.free(s);
    try testing.expectEqualStrings("2026-09-28 22:09:04 +0300", s);
    const i = try toString(a, m, true);
    defer a.free(i);
    try testing.expectEqualStrings("2026-09-28 22:09:04.5 +0300", i);
    const utc = try toString(a, .{ .sec = 0, .zone = "UTC", .utc = true }, true);
    defer a.free(utc);
    try testing.expectEqualStrings("1970-01-01 00:00:00 UTC", utc);
    const iso = try iso8601(a, m, 3);
    defer a.free(iso);
    try testing.expectEqualStrings("2026-09-28T22:09:04.500+03:00", iso);
    const iso_utc = try iso8601(a, .{ .sec = 0, .utc = true }, 0);
    defer a.free(iso_utc);
    try testing.expectEqualStrings("1970-01-01T00:00:00Z", iso_utc);
}

test "format: strftime conversions, flags, and widths" {
    const a = testing.allocator;
    // 2026-01-04 07:05:09.123456789 -05:00, a Sunday.
    const m: Moment = .{ .sec = localSeconds(2026, 1, 4, 12, 5, 9), .nsec = 123456789, .offset = -18000, .zone = "EST" };
    const cases = [_]struct { fmt: []const u8, want: []const u8 }{
        .{ .fmt = "%Y-%m-%d %H:%M:%S", .want = "2026-01-04 07:05:09" },
        .{ .fmt = "%F %T", .want = "2026-01-04 07:05:09" },
        .{ .fmt = "%y %C %j %e|%-d|%_m", .want = "26 20 004  4|4| 1" },
        .{ .fmt = "%I %l %p %P %r", .want = "07  7 AM am 07:05:09 AM" },
        .{ .fmt = "%A %a %B %b %h", .want = "Sunday Sun January Jan Jan" },
        .{ .fmt = "%^A %^b %#p %10A|%-10A", .want = "SUNDAY JAN am     Sunday|Sunday" },
        .{ .fmt = "%L %N %3N %6N %12N", .want = "123 123456789 123 123456 123456789000" },
        .{ .fmt = "%z %:z %::z %Z", .want = "-0500 -05:00 -05:00:00 EST" },
        .{ .fmt = "%u %w %U %W %G-W%V %g", .want = "7 0 01 00 2026-W01 26" },
        .{ .fmt = "%s", .want = "1767528309" },
        .{ .fmt = "%c", .want = "Sun Jan  4 07:05:09 2026" },
        .{ .fmt = "%D %x %X %R", .want = "01/04/26 01/04/26 07:05:09 07:05" },
        .{ .fmt = "100%% %n%t|", .want = "100% \n\t|" },
        .{ .fmt = "%05Y %3H %Q %", .want = "02026 007 %Q %" },
        .{ .fmt = "%v", .want = " 4-JAN-2026" },
    };
    for (cases) |case| {
        const got = try strftime(a, case.fmt, m);
        defer a.free(got);
        try testing.expectEqualStrings(case.want, got);
    }
}
