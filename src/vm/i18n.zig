//! Locale logic behind `I18n` (`require 'fola/i18n'`): CLDR cardinal plural
//! rules, locale tag validation and fallbacks, POSIX locale detection,
//! `Accept-Language` negotiation, `%{name}` interpolation templates, and the
//! built-in localization data `I18n.l` and the number formatters use (month
//! and day names, date/time formats, separators, currencies), with the
//! decimal rounding and grouping they need. Nothing here touches runtime
//! values; `eval.zig` holds the glue, and `icu.zig` the ICU collation and
//! normalization.

const std = @import("std");
const times = @import("time.zig");

//------------------------------------------------------------------------------
// Plural rules
//------------------------------------------------------------------------------

/// A CLDR plural category, in CLDR's order.
pub const Category = enum { zero, one, two, few, many, other };

/// The CLDR plural operands of a number (see UTS #35, "Plural Operand
/// Meanings"): `i` the integer digits, `v` the count of visible fraction
/// digits, `f` those digits as an integer, and `t` the same without trailing
/// zeros. `n` is `i.f`; only its integral values are compared, which
/// `nMod` and `nIs` handle.
pub const Operands = struct {
    i: u64,
    v: u32 = 0,
    f: u64 = 0,
    t: u64 = 0,

    /// The operands of an Integer: `i` is its absolute value, with no fraction.
    pub fn fromInt(n: i64) Operands {
        return .{ .i = @abs(n) };
    }

    /// The operands of `x` as Ruby writes it: `1.0` has one visible
    /// fraction digit (so it's "1.0 messages" in English), `1.5` has one.
    pub fn fromFloat(x: f64) Operands {
        const a = @abs(x);
        if (!std.math.isFinite(a) or a >= 1e18) return .{ .i = std.math.maxInt(u64) };
        if (a == @floor(a)) return .{ .i = @intFromFloat(a), .v = 1 };
        var buf: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}", .{a}) catch return .{ .i = @intFromFloat(a) };
        return fromDecimal(text) orelse .{ .i = @intFromFloat(a) };
    }

    /// The operands of a plain decimal like `"1.50"` (sign allowed), or
    /// `null` when `text` isn't one.
    pub fn fromDecimal(text: []const u8) ?Operands {
        const digits = if (text.len > 0 and (text[0] == '-' or text[0] == '+')) text[1..] else text;
        const dot = std.mem.indexOfScalar(u8, digits, '.');
        const int_part = digits[0 .. dot orelse digits.len];
        if (int_part.len == 0) return null;
        const i = std.fmt.parseInt(u64, int_part, 10) catch return null;
        const frac = if (dot) |d| digits[d + 1 ..] else "";
        if (dot != null and frac.len == 0) return null;
        // More fraction digits than a u64 holds can't change a category.
        const kept = frac[0..@min(frac.len, 18)];
        for (kept) |c| if (!std.ascii.isDigit(c)) return null;
        const f = if (kept.len == 0) 0 else std.fmt.parseInt(u64, kept, 10) catch return null;
        const trimmed = std.mem.trimEnd(u8, kept, "0");
        const t = if (trimmed.len == 0) 0 else std.fmt.parseInt(u64, trimmed, 10) catch return null;
        return .{ .i = i, .v = @intCast(kept.len), .f = f, .t = t };
    }

    /// `n % m` when `n` is integral; `null` otherwise, since CLDR's integer
    /// ranges never match a number with a nonzero fraction.
    fn nMod(o: Operands, m: u64) ?u64 {
        return if (o.t == 0) o.i % m else null;
    }

    fn nIs(o: Operands, x: u64) bool {
        return o.t == 0 and o.i == x;
    }
};

fn in(x: ?u64, lo: u64, hi: u64) bool {
    const v = x orelse return false;
    return v >= lo and v <= hi;
}

/// The rule families CLDR's cardinal plural rules fall into; each language
/// maps to one in `rules`.
const Rule = enum {
    /// No plural forms (Japanese, Chinese, Korean, ...).
    other_only,
    /// one: i = 1 and v = 0 (English, German, Dutch, ...). Also the
    /// default for languages without an entry, matching I18n's
    /// `count == 1 ? :one : :other`.
    one_i1_v0,
    /// one: n = 1 (Greek, Hungarian, Turkish, Norwegian, ...).
    one_n1,
    /// one: i = 0,1 (Armenian, Fula, Kabyle).
    one_i01,
    /// one: i = 0 or n = 1 (Hindi, Bengali, Persian, ...).
    one_i0_or_n1,
    /// one: i = 0,1; many: millions (French).
    french,
    /// one: i = 0..1; many: millions (Brazilian Portuguese).
    portuguese,
    /// one: i = 1 and v = 0; many: millions (European Portuguese, Italian,
    /// Catalan).
    italian,
    /// one: n = 1; many: millions (Spanish).
    spanish,
    danish,
    icelandic,
    macedonian,
    filipino,
    /// Russian, Ukrainian, Belarusian.
    russian,
    polish,
    /// Czech, Slovak.
    czech,
    /// Croatian, Serbian, Bosnian.
    croatian,
    slovenian,
    lithuanian,
    latvian,
    /// Romanian, Moldavian.
    romanian,
    arabic,
    hebrew,
    irish,
    welsh,
};

const rules = std.StaticStringMap(Rule).initComptime(.{
    .{ "ja", .other_only },   .{ "zh", .other_only },   .{ "ko", .other_only },   .{ "vi", .other_only },
    .{ "th", .other_only },   .{ "id", .other_only },   .{ "ms", .other_only },   .{ "lo", .other_only },
    .{ "my", .other_only },   .{ "km", .other_only },   .{ "yo", .other_only },   .{ "ig", .other_only },
    .{ "jv", .other_only },   .{ "su", .other_only },   .{ "bo", .other_only },   .{ "dz", .other_only },
    .{ "to", .other_only },   .{ "wo", .other_only },   .{ "sah", .other_only },  .{ "ii", .other_only },
    .{ "kea", .other_only },  .{ "ses", .other_only },  .{ "sg", .other_only },   .{ "nqo", .other_only },

    .{ "en", .one_i1_v0 },    .{ "de", .one_i1_v0 },    .{ "nl", .one_i1_v0 },    .{ "sv", .one_i1_v0 },
    .{ "fi", .one_i1_v0 },    .{ "et", .one_i1_v0 },    .{ "ur", .one_i1_v0 },    .{ "sw", .one_i1_v0 },
    .{ "gl", .one_i1_v0 },    .{ "fy", .one_i1_v0 },    .{ "ia", .one_i1_v0 },    .{ "io", .one_i1_v0 },
    .{ "yi", .one_i1_v0 },    .{ "ji", .one_i1_v0 },    .{ "ast", .one_i1_v0 },   .{ "lij", .one_i1_v0 },
    .{ "sc", .one_i1_v0 },    .{ "scn", .one_i1_v0 },   .{ "nb", .one_n1 },       .{ "no", .one_n1 },
    .{ "nn", .one_n1 },       .{ "el", .one_n1 },       .{ "hu", .one_n1 },       .{ "tr", .one_n1 },
    .{ "bg", .one_n1 },       .{ "af", .one_n1 },       .{ "sq", .one_n1 },       .{ "eu", .one_n1 },
    .{ "az", .one_n1 },       .{ "ka", .one_n1 },       .{ "kk", .one_n1 },       .{ "ky", .one_n1 },
    .{ "ta", .one_n1 },       .{ "te", .one_n1 },       .{ "ml", .one_n1 },       .{ "mn", .one_n1 },
    .{ "ne", .one_n1 },       .{ "uz", .one_n1 },       .{ "ps", .one_n1 },       .{ "or", .one_n1 },
    .{ "ku", .one_n1 },       .{ "ckb", .one_n1 },      .{ "ug", .one_n1 },       .{ "tk", .one_n1 },
    .{ "ha", .one_n1 },       .{ "om", .one_n1 },       .{ "so", .one_n1 },       .{ "sd", .one_n1 },
    .{ "sn", .one_n1 },       .{ "ee", .one_n1 },       .{ "fo", .one_n1 },       .{ "lb", .one_n1 },
    .{ "rm", .one_n1 },       .{ "mr", .one_n1 },       .{ "chr", .one_n1 },      .{ "gsw", .one_n1 },
    .{ "brx", .one_n1 },      .{ "hy", .one_i01 },      .{ "ff", .one_i01 },      .{ "kab", .one_i01 },

    .{ "hi", .one_i0_or_n1 }, .{ "bn", .one_i0_or_n1 }, .{ "gu", .one_i0_or_n1 }, .{ "kn", .one_i0_or_n1 },
    .{ "zu", .one_i0_or_n1 }, .{ "am", .one_i0_or_n1 }, .{ "fa", .one_i0_or_n1 }, .{ "as", .one_i0_or_n1 },

    .{ "fr", .french },       .{ "pt", .portuguese },   .{ "it", .italian },      .{ "ca", .italian },
    .{ "es", .spanish },      .{ "da", .danish },       .{ "is", .icelandic },    .{ "mk", .macedonian },
    .{ "fil", .filipino },    .{ "tl", .filipino },     .{ "ru", .russian },      .{ "uk", .russian },
    .{ "be", .russian },      .{ "pl", .polish },       .{ "cs", .czech },        .{ "sk", .czech },
    .{ "hr", .croatian },     .{ "sr", .croatian },     .{ "bs", .croatian },     .{ "sh", .croatian },
    .{ "sl", .slovenian },    .{ "lt", .lithuanian },   .{ "lv", .latvian },      .{ "ro", .romanian },
    .{ "mo", .romanian },     .{ "ar", .arabic },       .{ "ars", .arabic },      .{ "he", .hebrew },
    .{ "iw", .hebrew },       .{ "ga", .irish },        .{ "cy", .welsh },
});

/// The rule family for `locale`, by its language subtag (`pt-PT` is the one
/// regional variant CLDR gives its own rules).
fn ruleFor(locale: []const u8) Rule {
    var buf: [8]u8 = undefined;
    const lang = language(locale);
    if (lang.len > buf.len) return .one_i1_v0;
    const lower = std.ascii.lowerString(&buf, lang);
    if (std.mem.eql(u8, lower, "pt") and locale.len > 3) {
        var region: [8]u8 = undefined;
        const rest = locale[3..];
        const end = std.mem.indexOfAny(u8, rest, "-_") orelse rest.len;
        if (end <= region.len and std.mem.eql(u8, std.ascii.lowerString(&region, rest[0..end]), "pt")) return .italian;
    }
    return rules.get(lower) orelse .one_i1_v0;
}

/// The CLDR cardinal plural category of a number with operands `o` in
/// `locale`.
pub fn category(locale: []const u8, o: Operands) Category {
    const i = o.i;
    const v = o.v;
    const f = o.f;
    const millions = i != 0 and i % 1_000_000 == 0 and v == 0;
    return switch (ruleFor(locale)) {
        .other_only => .other,
        .one_i1_v0 => if (i == 1 and v == 0) .one else .other,
        .one_n1 => if (o.nIs(1)) .one else .other,
        .one_i01 => if (i <= 1) .one else .other,
        .one_i0_or_n1 => if (i == 0 or o.nIs(1)) .one else .other,
        .french, .portuguese => if (i <= 1) .one else if (millions) .many else .other,
        .italian => if (i == 1 and v == 0) .one else if (millions) .many else .other,
        .spanish => if (o.nIs(1)) .one else if (millions) .many else .other,
        .danish => if (o.nIs(1) or (o.t != 0 and i <= 1)) .one else .other,
        .icelandic => if ((o.t == 0 and i % 10 == 1 and i % 100 != 11) or (o.t % 10 == 1 and o.t % 100 != 11)) .one else .other,
        .macedonian => if ((v == 0 and i % 10 == 1 and i % 100 != 11) or (f % 10 == 1 and f % 100 != 11)) .one else .other,
        .filipino => blk: {
            const excluded = struct {
                fn has(d: u64) bool {
                    return d == 4 or d == 6 or d == 9;
                }
            };
            break :blk if ((v == 0 and i >= 1 and i <= 3) or (v == 0 and !excluded.has(i % 10)) or (v != 0 and !excluded.has(f % 10))) .one else .other;
        },
        .russian => if (v != 0)
            .other
        else if (i % 10 == 1 and i % 100 != 11)
            .one
        else if (in(i % 10, 2, 4) and !in(i % 100, 12, 14))
            .few
        else
            .many,
        .polish => if (v != 0)
            .other
        else if (i == 1)
            .one
        else if (in(i % 10, 2, 4) and !in(i % 100, 12, 14))
            .few
        else
            .many,
        .czech => if (v != 0) .many else if (i == 1) .one else if (in(i, 2, 4)) .few else .other,
        .croatian => if ((v == 0 and i % 10 == 1 and i % 100 != 11) or (f % 10 == 1 and f % 100 != 11))
            .one
        else if ((v == 0 and in(i % 10, 2, 4) and !in(i % 100, 12, 14)) or (in(f % 10, 2, 4) and !in(f % 100, 12, 14)))
            .few
        else
            .other,
        .slovenian => if (v != 0) .few else switch (i % 100) {
            1 => .one,
            2 => .two,
            3, 4 => .few,
            else => .other,
        },
        .lithuanian => if (o.f != 0)
            .many
        else if (o.nMod(10) == 1 and !in(o.nMod(100), 11, 19))
            .one
        else if (in(o.nMod(10), 2, 9) and !in(o.nMod(100), 11, 19))
            .few
        else
            .other,
        .latvian => if (o.nMod(10) == 0 or in(o.nMod(100), 11, 19) or (v == 2 and in(f % 100, 11, 19)))
            .zero
        else if ((o.nMod(10) == 1 and o.nMod(100) != 11) or (v == 2 and f % 10 == 1 and f % 100 != 11) or (v != 2 and f % 10 == 1))
            .one
        else
            .other,
        .romanian => if (i == 1 and v == 0)
            .one
        else if (v != 0 or o.nIs(0) or in(o.nMod(100), 1, 19))
            .few
        else
            .other,
        .arabic => if (o.nIs(0))
            .zero
        else if (o.nIs(1))
            .one
        else if (o.nIs(2))
            .two
        else if (in(o.nMod(100), 3, 10))
            .few
        else if (in(o.nMod(100), 11, 99))
            .many
        else
            .other,
        .hebrew => if ((i == 1 and v == 0) or (i == 0 and v != 0)) .one else if (i == 2 and v == 0) .two else .other,
        .irish => if (o.nIs(1)) .one else if (o.nIs(2)) .two else if (o.t == 0 and in(o.i, 3, 6)) .few else if (o.t == 0 and in(o.i, 7, 10)) .many else .other,
        .welsh => if (o.nIs(0)) .zero else if (o.nIs(1)) .one else if (o.nIs(2)) .two else if (o.nIs(3)) .few else if (o.nIs(6)) .many else .other,
    };
}

/// The categories `locale` distinguishes, in CLDR order.
pub fn categories(locale: []const u8) []const Category {
    return switch (ruleFor(locale)) {
        .other_only => &.{.other},
        .one_i1_v0, .one_n1, .one_i01, .one_i0_or_n1, .danish, .icelandic, .macedonian, .filipino => &.{ .one, .other },
        .french, .portuguese, .italian, .spanish => &.{ .one, .many, .other },
        .russian, .polish, .czech, .lithuanian => &.{ .one, .few, .many, .other },
        .croatian, .romanian => &.{ .one, .few, .other },
        .slovenian => &.{ .one, .two, .few, .other },
        .latvian => &.{ .zero, .one, .other },
        .hebrew => &.{ .one, .two, .other },
        .irish => &.{ .one, .two, .few, .many, .other },
        .arabic, .welsh => &.{ .zero, .one, .two, .few, .many, .other },
    };
}

//------------------------------------------------------------------------------
// Locale tags
//------------------------------------------------------------------------------

fn isSeparator(c: u8) bool {
    return c == '-' or c == '_';
}

/// Whether `tag` is a locale I18n accepts: subtags of 1-8 letters and digits
/// separated by `-` or `_`, the first being 2-8 letters (`en`, `pt-BR`,
/// `zh_Hant_TW`, `sr-Latn`). This also keeps a locale safe to use as a
/// file name.
pub fn isValidLocale(tag: []const u8) bool {
    if (tag.len == 0 or tag.len > 64) return false;
    var it = std.mem.tokenizeAny(u8, tag, "-_");
    var first = true;
    var count: usize = 0;
    while (it.next()) |sub| : (count += 1) {
        if (sub.len > 8) return false;
        for (sub) |c| if (!(std.ascii.isAlphabetic(c) or (!first and std.ascii.isDigit(c)))) return false;
        if (first and sub.len < 2) return false;
        first = false;
    }
    // tokenize skips empty subtags, so check the separators directly.
    if (isSeparator(tag[0]) or isSeparator(tag[tag.len - 1])) return false;
    for (tag[1..], 1..) |c, idx| if (isSeparator(c) and isSeparator(tag[idx - 1])) return false;
    return count > 0;
}

/// The language subtag of `tag` (`"de"` for `"de-AT"`).
pub fn language(tag: []const u8) []const u8 {
    return tag[0 .. std.mem.indexOfAny(u8, tag, "-_") orelse tag.len];
}

/// `tag` without its last subtag (`"zh-Hant"` for `"zh-Hant-TW"`), or `null`
/// for a bare language: the next locale to look a missing key up in.
pub fn parent(tag: []const u8) ?[]const u8 {
    const at = std.mem.lastIndexOfAny(u8, tag, "-_") orelse return null;
    return tag[0..at];
}

/// Whether two tags name the same locale, ignoring case and `-`/`_`.
pub fn sameLocale(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (isSeparator(x) and isSeparator(y)) continue;
        if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return true;
}

/// The BCP 47 form of a POSIX locale name (`"de_DE.UTF-8@euro"` →
/// `"de-DE"`), written to `buf`; `null` for the `C`/`POSIX` locale or a
/// name that isn't a valid locale.
pub fn fromPosix(name: []const u8, buf: []u8) ?[]const u8 {
    const end = std.mem.indexOfAny(u8, name, ".@") orelse name.len;
    const base = name[0..end];
    if (base.len == 0 or base.len > buf.len) return null;
    if (std.mem.eql(u8, base, "C") or std.mem.eql(u8, base, "POSIX")) return null;
    for (base, 0..) |c, idx| buf[idx] = if (c == '_') '-' else c;
    const tag = buf[0..base.len];
    return if (isValidLocale(tag)) tag else null;
}

/// The locale the environment selects for messages, in BCP 47 form, as
/// gettext picks it: the first set of `LC_ALL`, `LC_MESSAGES` and `LANG`,
/// unless that's the `C` locale; then `LANGUAGE`'s first entry, when set,
/// takes precedence. `null` when nothing (but `C`) is selected.
pub fn systemLocale(lc_all: ?[]const u8, lc_messages: ?[]const u8, lang: ?[]const u8, language_list: ?[]const u8, buf: []u8) ?[]const u8 {
    const chosen = for ([_]?[]const u8{ lc_all, lc_messages, lang }) |candidate| {
        if (candidate) |text| if (text.len > 0) break text;
    } else return null;
    const locale = fromPosix(chosen, buf) orelse return null;
    if (language_list) |list| {
        var it = std.mem.tokenizeScalar(u8, list, ':');
        if (it.next()) |first| {
            var other: [64]u8 = undefined;
            if (fromPosix(first, &other)) |preferred| {
                @memcpy(buf[0..preferred.len], preferred);
                return buf[0..preferred.len];
            }
        }
    }
    return locale;
}

//------------------------------------------------------------------------------
// Negotiation
//------------------------------------------------------------------------------

/// One `Accept-Language` entry.
pub const Preference = struct {
    tag: []const u8,
    /// The `q` weight in thousandths.
    q: u16,
};

/// The language ranges in an `Accept-Language` header, most preferred first
/// (ties keep their order). Entries with `q=0` or a malformed tag are
/// dropped; `*` is kept. The tags borrow from `header`.
pub fn parseAcceptLanguage(allocator: std.mem.Allocator, header: []const u8) error{OutOfMemory}![]Preference {
    var list: std.ArrayList(Preference) = .empty;
    errdefer list.deinit(allocator);
    var entries = std.mem.splitScalar(u8, header, ',');
    while (entries.next()) |raw| {
        var parts = std.mem.splitScalar(u8, raw, ';');
        const tag = std.mem.trim(u8, parts.first(), " \t");
        if (!std.mem.eql(u8, tag, "*") and !isValidLocale(tag)) continue;
        var q: u16 = 1000;
        while (parts.next()) |param| {
            const p = std.mem.trim(u8, param, " \t");
            if (p.len < 2 or (p[0] != 'q' and p[0] != 'Q') or p[1] != '=') continue;
            q = parseQ(p[2..]) orelse 0;
        }
        if (q == 0) continue;
        try list.append(allocator, .{ .tag = tag, .q = q });
    }
    const items = try list.toOwnedSlice(allocator);
    std.sort.insertion(Preference, items, {}, struct {
        fn lessThan(_: void, a: Preference, b: Preference) bool {
            return a.q > b.q;
        }
    }.lessThan);
    return items;
}

/// A `q` value (`1`, `0.8`, `0.125`) in thousandths, or `null` if invalid.
fn parseQ(text: []const u8) ?u16 {
    if (text.len == 0 or text.len > 5) return null;
    if (text[0] == '1') {
        for (text[1..], 0..) |c, idx| if ((idx == 0 and c != '.') or (idx > 0 and c != '0')) return null;
        return 1000;
    }
    if (text[0] != '0') return null;
    if (text.len == 1) return 0;
    if (text[1] != '.') return null;
    var q: u16 = 0;
    var scale: u16 = 100;
    for (text[2..]) |c| {
        if (!std.ascii.isDigit(c)) return null;
        q += (c - '0') * scale;
        scale /= 10;
    }
    return q;
}

/// The index in `available` of the best locale for `preferred` (most
/// preferred first; `*` accepts anything), or `null` when none fits. Each
/// preference tries an exact match (ignoring case and `-`/`_`), then its
/// parents (`de-CH` → `de`), then any regional variant of its language
/// (`de` → `de-DE`), before the next preference is considered.
pub fn negotiate(preferred: []const []const u8, available: []const []const u8) ?usize {
    for (preferred) |want| {
        if (std.mem.eql(u8, want, "*")) return if (available.len > 0) 0 else null;
        var candidate: ?[]const u8 = want;
        while (candidate) |c| : (candidate = parent(c)) {
            for (available, 0..) |have, idx| if (sameLocale(c, have)) return idx;
        }
        const lang = language(want);
        for (available, 0..) |have, idx| if (sameLocale(language(have), lang)) return idx;
    }
    return null;
}

//------------------------------------------------------------------------------
// Interpolation
//------------------------------------------------------------------------------

/// A piece of a translation template: text to copy, or the name of a
/// `%{name}` placeholder.
pub const Segment = union(enum) {
    text: []const u8,
    placeholder: []const u8,
};

/// Splits a template into `Segment`s: `%{name}` is a placeholder (names are
/// word characters), `%%` a literal `%`, and anything else text.
pub const Template = struct {
    source: []const u8,
    pos: usize = 0,

    /// The next segment, or null at the end of the template.
    pub fn next(self: *Template) ?Segment {
        const s = self.source;
        if (self.pos >= s.len) return null;
        const start = self.pos;
        if (s[start] == '%' and start + 1 < s.len) {
            if (s[start + 1] == '%') {
                self.pos += 2;
                return .{ .text = s[start .. start + 1] };
            }
            if (s[start + 1] == '{') {
                if (std.mem.indexOfScalarPos(u8, s, start + 2, '}')) |close| {
                    const name = s[start + 2 .. close];
                    if (name.len > 0 and isWord(name)) {
                        self.pos = close + 1;
                        return .{ .placeholder = name };
                    }
                }
            }
        }
        var end = start + 1;
        while (end < s.len and s[end] != '%') end += 1;
        self.pos = end;
        return .{ .text = s[start..end] };
    }
};

fn isWord(name: []const u8) bool {
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

//------------------------------------------------------------------------------
// Localization data
//------------------------------------------------------------------------------

/// How the integer digits of a number are grouped.
pub const Grouping = enum {
    /// Thousands: 1,234,567.
    standard,
    /// Thousands, then hundreds: 12,34,567 (Hindi, Indian English).
    indian,
};

/// The words `strftime` conversions show for a locale.
pub const DateNames = struct {
    /// Sunday first, as `%w` counts.
    days: [7][]const u8,
    abbr_days: [7][]const u8,
    /// The forms used next to a day of the month: genitive in Slavic
    /// languages ("5 января"), partitive in Finnish.
    months: [12][]const u8,
    abbr_months: [12][]const u8,
    /// The nominative forms, used when a format shows no day of the month
    /// ("январь 2026"); `null` when they're the same as `months`.
    standalone_months: ?[12][]const u8 = null,
    standalone_abbr_months: ?[12][]const u8 = null,
    /// `%p` shows these upcased and `%P` downcased, like the `i18n` gem.
    am: []const u8 = "am",
    pm: []const u8 = "pm",
};

/// The `strftime` formats a locale names `:default`, `:short` and `:long`.
pub const Formats = struct {
    default: []const u8,
    short: []const u8,
    long: []const u8,

    /// The format named `name` (`"default"`, `"short"` or `"long"`), or null.
    pub fn get(f: Formats, name: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, name, "default")) return f.default;
        if (std.mem.eql(u8, name, "short")) return f.short;
        if (std.mem.eql(u8, name, "long")) return f.long;
        return null;
    }
};

/// How a locale writes the digits of a number.
pub const NumberStyle = struct {
    separator: []const u8 = ".",
    delimiter: []const u8 = ",",
    grouping: Grouping = .standard,
    /// CLDR's minimum grouping digits: with 2, the delimiter only appears
    /// once the highest group has two digits ("1234" but "12 345"), as in
    /// Spanish and Polish.
    min_grouping: u8 = 1,
};

/// Everything `I18n.l` and the number formatters need for one locale.
pub const LocaleData = struct {
    names: DateNames,
    date: Formats,
    time: Formats,
    number: NumberStyle = .{},
    /// `%u` is the currency unit and `%n` the number.
    currency_format: []const u8 = "%u%n",
    /// The ISO 4217 code of the locale's currency.
    currency: []const u8 = "USD",
    /// `%n` is the number.
    percent_format: []const u8 = "%n%",
};

const nbsp = "\u{a0}";
const narrow_nbsp = "\u{202f}";

const numeric_months = [12][]const u8{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12" };

fn suffixed(comptime suffix: []const u8) [12][]const u8 {
    var out: [12][]const u8 = undefined;
    for (numeric_months, 0..) |m, idx| out[idx] = m ++ suffix;
    return out;
}

const en_names: DateNames = .{
    .days = .{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" },
    .abbr_days = .{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" },
    .months = .{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" },
    .abbr_months = .{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" },
};

/// American English, with the formats of Rails' `en.yml`.
const l10n_en: LocaleData = .{
    .names = en_names,
    .date = .{ .default = "%Y-%m-%d", .short = "%b %d", .long = "%B %d, %Y" },
    .time = .{ .default = "%a, %d %b %Y %H:%M:%S %z", .short = "%d %b %H:%M", .long = "%B %d, %Y %H:%M" },
};

/// English outside North America: day before month.
const l10n_en_gb: LocaleData = .{
    .names = en_names,
    .date = .{ .default = "%d/%m/%Y", .short = "%-d %b", .long = "%-d %B %Y" },
    .time = .{ .default = "%a, %-d %b %Y %H:%M:%S %z", .short = "%-d %b %H:%M", .long = "%-d %B %Y %H:%M" },
    .currency = "GBP",
};

const l10n_de: LocaleData = .{
    .names = .{
        .days = .{ "Sonntag", "Montag", "Dienstag", "Mittwoch", "Donnerstag", "Freitag", "Samstag" },
        .abbr_days = .{ "So", "Mo", "Di", "Mi", "Do", "Fr", "Sa" },
        .months = .{ "Januar", "Februar", "März", "April", "Mai", "Juni", "Juli", "August", "September", "Oktober", "November", "Dezember" },
        .abbr_months = .{ "Jan", "Feb", "Mär", "Apr", "Mai", "Jun", "Jul", "Aug", "Sep", "Okt", "Nov", "Dez" },
        .am = "vormittags",
        .pm = "nachmittags",
    },
    .date = .{ .default = "%d.%m.%Y", .short = "%-d. %b", .long = "%-d. %B %Y" },
    .time = .{ .default = "%d.%m.%Y %H:%M:%S", .short = "%-d. %b, %H:%M", .long = "%A, %-d. %B %Y, %H:%M Uhr" },
    .number = .{ .separator = ",", .delimiter = "." },
    .currency_format = "%n" ++ nbsp ++ "%u",
    .currency = "EUR",
    .percent_format = "%n" ++ nbsp ++ "%",
};

const l10n_fr: LocaleData = .{
    .names = .{
        .days = .{ "dimanche", "lundi", "mardi", "mercredi", "jeudi", "vendredi", "samedi" },
        .abbr_days = .{ "dim.", "lun.", "mar.", "mer.", "jeu.", "ven.", "sam." },
        .months = .{ "janvier", "février", "mars", "avril", "mai", "juin", "juillet", "août", "septembre", "octobre", "novembre", "décembre" },
        .abbr_months = .{ "janv.", "févr.", "mars", "avr.", "mai", "juin", "juil.", "août", "sept.", "oct.", "nov.", "déc." },
    },
    .date = .{ .default = "%d/%m/%Y", .short = "%-d %b", .long = "%-d %B %Y" },
    .time = .{ .default = "%d/%m/%Y %H:%M:%S", .short = "%-d %b %H:%M", .long = "%A %-d %B %Y %H:%M" },
    .number = .{ .separator = ",", .delimiter = narrow_nbsp },
    .currency_format = "%n" ++ nbsp ++ "%u",
    .currency = "EUR",
    .percent_format = "%n" ++ narrow_nbsp ++ "%",
};

const l10n_es: LocaleData = .{
    .names = .{
        .days = .{ "domingo", "lunes", "martes", "miércoles", "jueves", "viernes", "sábado" },
        .abbr_days = .{ "dom", "lun", "mar", "mié", "jue", "vie", "sáb" },
        .months = .{ "enero", "febrero", "marzo", "abril", "mayo", "junio", "julio", "agosto", "septiembre", "octubre", "noviembre", "diciembre" },
        .abbr_months = .{ "ene", "feb", "mar", "abr", "may", "jun", "jul", "ago", "sept", "oct", "nov", "dic" },
        .am = "a. m.",
        .pm = "p. m.",
    },
    .date = .{ .default = "%d/%m/%Y", .short = "%-d %b", .long = "%-d de %B de %Y" },
    .time = .{ .default = "%d/%m/%Y %H:%M:%S", .short = "%-d %b %H:%M", .long = "%-d de %B de %Y %H:%M" },
    .number = .{ .separator = ",", .delimiter = ".", .min_grouping = 2 },
    .currency_format = "%n" ++ nbsp ++ "%u",
    .currency = "EUR",
    .percent_format = "%n" ++ nbsp ++ "%",
};

const l10n_it: LocaleData = .{
    .names = .{
        .days = .{ "domenica", "lunedì", "martedì", "mercoledì", "giovedì", "venerdì", "sabato" },
        .abbr_days = .{ "dom", "lun", "mar", "mer", "gio", "ven", "sab" },
        .months = .{ "gennaio", "febbraio", "marzo", "aprile", "maggio", "giugno", "luglio", "agosto", "settembre", "ottobre", "novembre", "dicembre" },
        .abbr_months = .{ "gen", "feb", "mar", "apr", "mag", "giu", "lug", "ago", "set", "ott", "nov", "dic" },
    },
    .date = .{ .default = "%d/%m/%Y", .short = "%-d %b", .long = "%-d %B %Y" },
    .time = .{ .default = "%d/%m/%Y %H:%M:%S", .short = "%-d %b %H:%M", .long = "%A %-d %B %Y %H:%M" },
    .number = .{ .separator = ",", .delimiter = "." },
    .currency_format = "%n" ++ nbsp ++ "%u",
    .currency = "EUR",
};

/// Brazilian Portuguese; `pt-PT` and the other regions adjust the numbers.
const l10n_pt: LocaleData = .{
    .names = .{
        .days = .{ "domingo", "segunda-feira", "terça-feira", "quarta-feira", "quinta-feira", "sexta-feira", "sábado" },
        .abbr_days = .{ "dom", "seg", "ter", "qua", "qui", "sex", "sáb" },
        .months = .{ "janeiro", "fevereiro", "março", "abril", "maio", "junho", "julho", "agosto", "setembro", "outubro", "novembro", "dezembro" },
        .abbr_months = .{ "jan", "fev", "mar", "abr", "mai", "jun", "jul", "ago", "set", "out", "nov", "dez" },
    },
    .date = .{ .default = "%d/%m/%Y", .short = "%-d de %b", .long = "%-d de %B de %Y" },
    .time = .{ .default = "%d/%m/%Y %H:%M:%S", .short = "%-d de %b, %H:%M", .long = "%-d de %B de %Y, %H:%M" },
    .number = .{ .separator = ",", .delimiter = "." },
    .currency_format = "%u" ++ nbsp ++ "%n",
    .currency = "BRL",
};

const l10n_nl: LocaleData = .{
    .names = .{
        .days = .{ "zondag", "maandag", "dinsdag", "woensdag", "donderdag", "vrijdag", "zaterdag" },
        .abbr_days = .{ "zo", "ma", "di", "wo", "do", "vr", "za" },
        .months = .{ "januari", "februari", "maart", "april", "mei", "juni", "juli", "augustus", "september", "oktober", "november", "december" },
        .abbr_months = .{ "jan", "feb", "mrt", "apr", "mei", "jun", "jul", "aug", "sep", "okt", "nov", "dec" },
    },
    .date = .{ .default = "%d-%m-%Y", .short = "%-d %b", .long = "%-d %B %Y" },
    .time = .{ .default = "%d-%m-%Y %H:%M:%S", .short = "%-d %b %H:%M", .long = "%A %-d %B %Y %H:%M" },
    .number = .{ .separator = ",", .delimiter = "." },
    .currency_format = "%u" ++ nbsp ++ "%n",
    .currency = "EUR",
};

const l10n_ru: LocaleData = .{
    .names = .{
        .days = .{ "воскресенье", "понедельник", "вторник", "среда", "четверг", "пятница", "суббота" },
        .abbr_days = .{ "вс", "пн", "вт", "ср", "чт", "пт", "сб" },
        .months = .{ "января", "февраля", "марта", "апреля", "мая", "июня", "июля", "августа", "сентября", "октября", "ноября", "декабря" },
        .abbr_months = .{ "янв.", "февр.", "мар.", "апр.", "мая", "июн.", "июл.", "авг.", "сент.", "окт.", "нояб.", "дек." },
        .standalone_months = .{ "январь", "февраль", "март", "апрель", "май", "июнь", "июль", "август", "сентябрь", "октябрь", "ноябрь", "декабрь" },
        .standalone_abbr_months = .{ "янв.", "февр.", "март", "апр.", "май", "июнь", "июль", "авг.", "сент.", "окт.", "нояб.", "дек." },
    },
    .date = .{ .default = "%d.%m.%Y", .short = "%-d %b", .long = "%-d %B %Y" },
    .time = .{ .default = "%d.%m.%Y %H:%M:%S", .short = "%-d %b, %H:%M", .long = "%-d %B %Y, %H:%M" },
    .number = .{ .separator = ",", .delimiter = nbsp },
    .currency_format = "%n" ++ nbsp ++ "%u",
    .currency = "RUB",
    .percent_format = "%n" ++ nbsp ++ "%",
};

const l10n_uk: LocaleData = .{
    .names = .{
        .days = .{ "неділя", "понеділок", "вівторок", "середа", "четвер", "пʼятниця", "субота" },
        .abbr_days = .{ "нд", "пн", "вт", "ср", "чт", "пт", "сб" },
        .months = .{ "січня", "лютого", "березня", "квітня", "травня", "червня", "липня", "серпня", "вересня", "жовтня", "листопада", "грудня" },
        .abbr_months = .{ "січ.", "лют.", "бер.", "квіт.", "трав.", "черв.", "лип.", "серп.", "вер.", "жовт.", "лист.", "груд." },
        .standalone_months = .{ "січень", "лютий", "березень", "квітень", "травень", "червень", "липень", "серпень", "вересень", "жовтень", "листопад", "грудень" },
    },
    .date = .{ .default = "%d.%m.%Y", .short = "%-d %b", .long = "%-d %B %Y р." },
    .time = .{ .default = "%d.%m.%Y %H:%M:%S", .short = "%-d %b, %H:%M", .long = "%-d %B %Y р., %H:%M" },
    .number = .{ .separator = ",", .delimiter = nbsp },
    .currency_format = "%n" ++ nbsp ++ "%u",
    .currency = "UAH",
};

const l10n_pl: LocaleData = .{
    .names = .{
        .days = .{ "niedziela", "poniedziałek", "wtorek", "środa", "czwartek", "piątek", "sobota" },
        .abbr_days = .{ "niedz.", "pon.", "wt.", "śr.", "czw.", "pt.", "sob." },
        .months = .{ "stycznia", "lutego", "marca", "kwietnia", "maja", "czerwca", "lipca", "sierpnia", "września", "października", "listopada", "grudnia" },
        .abbr_months = .{ "sty", "lut", "mar", "kwi", "maj", "cze", "lip", "sie", "wrz", "paź", "lis", "gru" },
        .standalone_months = .{ "styczeń", "luty", "marzec", "kwiecień", "maj", "czerwiec", "lipiec", "sierpień", "wrzesień", "październik", "listopad", "grudzień" },
    },
    .date = .{ .default = "%d.%m.%Y", .short = "%-d %b", .long = "%-d %B %Y" },
    .time = .{ .default = "%d.%m.%Y %H:%M:%S", .short = "%-d %b, %H:%M", .long = "%-d %B %Y, %H:%M" },
    .number = .{ .separator = ",", .delimiter = nbsp, .min_grouping = 2 },
    .currency_format = "%n" ++ nbsp ++ "%u",
    .currency = "PLN",
};

const l10n_cs: LocaleData = .{
    .names = .{
        .days = .{ "neděle", "pondělí", "úterý", "středa", "čtvrtek", "pátek", "sobota" },
        .abbr_days = .{ "ne", "po", "út", "st", "čt", "pá", "so" },
        .months = .{ "ledna", "února", "března", "dubna", "května", "června", "července", "srpna", "září", "října", "listopadu", "prosince" },
        .abbr_months = .{ "led", "úno", "bře", "dub", "kvě", "čvn", "čvc", "srp", "zář", "říj", "lis", "pro" },
        .standalone_months = .{ "leden", "únor", "březen", "duben", "květen", "červen", "červenec", "srpen", "září", "říjen", "listopad", "prosinec" },
        .am = "dop.",
        .pm = "odp.",
    },
    .date = .{ .default = "%-d. %-m. %Y", .short = "%-d. %b", .long = "%-d. %B %Y" },
    .time = .{ .default = "%-d. %-m. %Y %H:%M:%S", .short = "%-d. %b %H:%M", .long = "%-d. %B %Y %H:%M" },
    .number = .{ .separator = ",", .delimiter = nbsp },
    .currency_format = "%n" ++ nbsp ++ "%u",
    .currency = "CZK",
    .percent_format = "%n" ++ nbsp ++ "%",
};

const l10n_sv: LocaleData = .{
    .names = .{
        .days = .{ "söndag", "måndag", "tisdag", "onsdag", "torsdag", "fredag", "lördag" },
        .abbr_days = .{ "sön", "mån", "tis", "ons", "tors", "fre", "lör" },
        .months = .{ "januari", "februari", "mars", "april", "maj", "juni", "juli", "augusti", "september", "oktober", "november", "december" },
        .abbr_months = .{ "jan.", "feb.", "mars", "apr.", "maj", "juni", "juli", "aug.", "sep.", "okt.", "nov.", "dec." },
        .am = "fm",
        .pm = "em",
    },
    .date = .{ .default = "%Y-%m-%d", .short = "%-d %b", .long = "%-d %B %Y" },
    .time = .{ .default = "%Y-%m-%d %H:%M:%S", .short = "%-d %b %H:%M", .long = "%-d %B %Y %H:%M" },
    .number = .{ .separator = ",", .delimiter = nbsp },
    .currency_format = "%n" ++ nbsp ++ "%u",
    .currency = "SEK",
    .percent_format = "%n" ++ nbsp ++ "%",
};

const l10n_da: LocaleData = .{
    .names = .{
        .days = .{ "søndag", "mandag", "tirsdag", "onsdag", "torsdag", "fredag", "lørdag" },
        .abbr_days = .{ "søn.", "man.", "tirs.", "ons.", "tors.", "fre.", "lør." },
        .months = .{ "januar", "februar", "marts", "april", "maj", "juni", "juli", "august", "september", "oktober", "november", "december" },
        .abbr_months = .{ "jan.", "feb.", "mar.", "apr.", "maj", "jun.", "jul.", "aug.", "sep.", "okt.", "nov.", "dec." },
    },
    .date = .{ .default = "%d.%m.%Y", .short = "%-d. %b", .long = "%-d. %B %Y" },
    .time = .{ .default = "%d.%m.%Y %H.%M.%S", .short = "%-d. %b %H.%M", .long = "%-d. %B %Y %H.%M" },
    .number = .{ .separator = ",", .delimiter = "." },
    .currency_format = "%n" ++ nbsp ++ "%u",
    .currency = "DKK",
    .percent_format = "%n" ++ nbsp ++ "%",
};

const l10n_nb: LocaleData = .{
    .names = .{
        .days = .{ "søndag", "mandag", "tirsdag", "onsdag", "torsdag", "fredag", "lørdag" },
        .abbr_days = .{ "søn.", "man.", "tir.", "ons.", "tor.", "fre.", "lør." },
        .months = .{ "januar", "februar", "mars", "april", "mai", "juni", "juli", "august", "september", "oktober", "november", "desember" },
        .abbr_months = .{ "jan.", "feb.", "mar.", "apr.", "mai", "jun.", "jul.", "aug.", "sep.", "okt.", "nov.", "des." },
    },
    .date = .{ .default = "%d.%m.%Y", .short = "%-d. %b", .long = "%-d. %B %Y" },
    .time = .{ .default = "%d.%m.%Y %H:%M:%S", .short = "%-d. %b, %H:%M", .long = "%-d. %B %Y, %H:%M" },
    .number = .{ .separator = ",", .delimiter = nbsp },
    .currency_format = "%n" ++ nbsp ++ "%u",
    .currency = "NOK",
    .percent_format = "%n" ++ nbsp ++ "%",
};

const l10n_fi: LocaleData = .{
    .names = .{
        .days = .{ "sunnuntai", "maanantai", "tiistai", "keskiviikko", "torstai", "perjantai", "lauantai" },
        .abbr_days = .{ "su", "ma", "ti", "ke", "to", "pe", "la" },
        .months = .{ "tammikuuta", "helmikuuta", "maaliskuuta", "huhtikuuta", "toukokuuta", "kesäkuuta", "heinäkuuta", "elokuuta", "syyskuuta", "lokakuuta", "marraskuuta", "joulukuuta" },
        .abbr_months = .{ "tammik.", "helmik.", "maalisk.", "huhtik.", "toukok.", "kesäk.", "heinäk.", "elok.", "syysk.", "lokak.", "marrask.", "jouluk." },
        .standalone_months = .{ "tammikuu", "helmikuu", "maaliskuu", "huhtikuu", "toukokuu", "kesäkuu", "heinäkuu", "elokuu", "syyskuu", "lokakuu", "marraskuu", "joulukuu" },
        .standalone_abbr_months = .{ "tammi", "helmi", "maalis", "huhti", "touko", "kesä", "heinä", "elo", "syys", "loka", "marras", "joulu" },
        .am = "ap.",
        .pm = "ip.",
    },
    .date = .{ .default = "%-d.%-m.%Y", .short = "%-d. %b", .long = "%-d. %B %Y" },
    .time = .{ .default = "%-d.%-m.%Y %H.%M.%S", .short = "%-d. %b klo %H.%M", .long = "%-d. %B %Y klo %H.%M" },
    .number = .{ .separator = ",", .delimiter = nbsp },
    .currency_format = "%n" ++ nbsp ++ "%u",
    .currency = "EUR",
    .percent_format = "%n" ++ nbsp ++ "%",
};

const l10n_tr: LocaleData = .{
    .names = .{
        .days = .{ "Pazar", "Pazartesi", "Salı", "Çarşamba", "Perşembe", "Cuma", "Cumartesi" },
        .abbr_days = .{ "Paz", "Pzt", "Sal", "Çar", "Per", "Cum", "Cmt" },
        .months = .{ "Ocak", "Şubat", "Mart", "Nisan", "Mayıs", "Haziran", "Temmuz", "Ağustos", "Eylül", "Ekim", "Kasım", "Aralık" },
        .abbr_months = .{ "Oca", "Şub", "Mar", "Nis", "May", "Haz", "Tem", "Ağu", "Eyl", "Eki", "Kas", "Ara" },
        .am = "ÖÖ",
        .pm = "ÖS",
    },
    .date = .{ .default = "%d.%m.%Y", .short = "%-d %b", .long = "%-d %B %Y" },
    .time = .{ .default = "%d.%m.%Y %H:%M:%S", .short = "%-d %b %H:%M", .long = "%-d %B %Y %A %H:%M" },
    .number = .{ .separator = ",", .delimiter = "." },
    .currency_format = "%u%n",
    .currency = "TRY",
    .percent_format = "%%n",
};

const l10n_ja: LocaleData = .{
    .names = .{
        .days = .{ "日曜日", "月曜日", "火曜日", "水曜日", "木曜日", "金曜日", "土曜日" },
        .abbr_days = .{ "日", "月", "火", "水", "木", "金", "土" },
        .months = suffixed("月"),
        .abbr_months = suffixed("月"),
        .am = "午前",
        .pm = "午後",
    },
    .date = .{ .default = "%Y/%m/%d", .short = "%m/%d", .long = "%Y年%-m月%-d日(%a)" },
    .time = .{ .default = "%Y/%m/%d %H:%M:%S", .short = "%m/%d %H:%M", .long = "%Y年%-m月%-d日(%a) %H時%M分%S秒" },
    .currency = "JPY",
};

const zh_names: DateNames = .{
    .days = .{ "星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六" },
    .abbr_days = .{ "周日", "周一", "周二", "周三", "周四", "周五", "周六" },
    .months = .{ "一月", "二月", "三月", "四月", "五月", "六月", "七月", "八月", "九月", "十月", "十一月", "十二月" },
    .abbr_months = suffixed("月"),
    .am = "上午",
    .pm = "下午",
};

const l10n_zh: LocaleData = .{
    .names = zh_names,
    .date = .{ .default = "%Y-%m-%d", .short = "%-m月%-d日", .long = "%Y年%-m月%-d日" },
    .time = .{ .default = "%Y-%m-%d %H:%M:%S", .short = "%-m月%-d日 %H:%M", .long = "%Y年%-m月%-d日 %A %H:%M" },
    .currency = "CNY",
};

const l10n_ko: LocaleData = .{
    .names = .{
        .days = .{ "일요일", "월요일", "화요일", "수요일", "목요일", "금요일", "토요일" },
        .abbr_days = .{ "일", "월", "화", "수", "목", "금", "토" },
        .months = suffixed("월"),
        .abbr_months = suffixed("월"),
        .am = "오전",
        .pm = "오후",
    },
    .date = .{ .default = "%Y. %-m. %-d.", .short = "%-m월 %-d일", .long = "%Y년 %-m월 %-d일 (%a)" },
    .time = .{ .default = "%Y. %-m. %-d. %H:%M:%S", .short = "%-m월 %-d일 %H:%M", .long = "%Y년 %-m월 %-d일 (%a) %H시 %M분" },
    .currency = "KRW",
};

const l10n_sw: LocaleData = .{
    .names = .{
        .days = .{ "Jumapili", "Jumatatu", "Jumanne", "Jumatano", "Alhamisi", "Ijumaa", "Jumamosi" },
        .abbr_days = .{ "Jumapili", "Jumatatu", "Jumanne", "Jumatano", "Alhamisi", "Ijumaa", "Jumamosi" },
        .months = .{ "Januari", "Februari", "Machi", "Aprili", "Mei", "Juni", "Julai", "Agosti", "Septemba", "Oktoba", "Novemba", "Desemba" },
        .abbr_months = .{ "Jan", "Feb", "Mac", "Apr", "Mei", "Jun", "Jul", "Ago", "Sep", "Okt", "Nov", "Des" },
        .am = "AM",
        .pm = "PM",
    },
    .date = .{ .default = "%d/%m/%Y", .short = "%-d %b", .long = "%-d %B %Y" },
    .time = .{ .default = "%d/%m/%Y %H:%M:%S", .short = "%-d %b %H:%M", .long = "%A, %-d %B %Y %H:%M" },
    .currency_format = "%u" ++ nbsp ++ "%n",
    .currency = "TZS",
};

const l10n_hi: LocaleData = .{
    .names = .{
        .days = .{ "रविवार", "सोमवार", "मंगलवार", "बुधवार", "गुरुवार", "शुक्रवार", "शनिवार" },
        .abbr_days = .{ "रवि", "सोम", "मंगल", "बुध", "गुरु", "शुक्र", "शनि" },
        .months = .{ "जनवरी", "फ़रवरी", "मार्च", "अप्रैल", "मई", "जून", "जुलाई", "अगस्त", "सितंबर", "अक्तूबर", "नवंबर", "दिसंबर" },
        .abbr_months = .{ "जन॰", "फ़र॰", "मार्च", "अप्रैल", "मई", "जून", "जुल॰", "अग॰", "सित॰", "अक्तू॰", "नव॰", "दिस॰" },
    },
    .date = .{ .default = "%-d/%-m/%Y", .short = "%-d %b", .long = "%-d %B %Y" },
    .time = .{ .default = "%-d/%-m/%Y %H:%M:%S", .short = "%-d %b %H:%M", .long = "%A, %-d %B %Y %H:%M" },
    .number = .{ .grouping = .indian },
    .currency = "INR",
};

/// Built-in data by language subtag. A language without an entry uses
/// English's.
const languages = std.StaticStringMap(*const LocaleData).initComptime(.{
    .{ "en", &l10n_en }, .{ "de", &l10n_de }, .{ "fr", &l10n_fr }, .{ "es", &l10n_es }, .{ "it", &l10n_it }, .{ "pt", &l10n_pt },
    .{ "nl", &l10n_nl }, .{ "ru", &l10n_ru }, .{ "uk", &l10n_uk }, .{ "pl", &l10n_pl }, .{ "cs", &l10n_cs }, .{ "sv", &l10n_sv },
    .{ "da", &l10n_da }, .{ "nb", &l10n_nb }, .{ "no", &l10n_nb }, .{ "nn", &l10n_nb }, .{ "fi", &l10n_fi }, .{ "tr", &l10n_tr },
    .{ "ja", &l10n_ja }, .{ "zh", &l10n_zh }, .{ "ko", &l10n_ko }, .{ "sw", &l10n_sw }, .{ "hi", &l10n_hi },
});

/// The languages with built-in localization data.
pub fn localizedLanguages() []const []const u8 {
    return languages.keys();
}

/// A currency's symbols and minor digits.
pub const Currency = struct {
    /// The symbol used abroad (`CA$`, `CN¥`), as CLDR's English data has it.
    symbol: []const u8,
    /// The symbol used at home (`$` in Canada, `￥` in Japan).
    local: []const u8,
    digits: u8 = 2,
};

const currencies = std.StaticStringMap(Currency).initComptime(.{
    .{ "USD", Currency{ .symbol = "$", .local = "$" } },
    .{ "EUR", Currency{ .symbol = "€", .local = "€" } },
    .{ "GBP", Currency{ .symbol = "£", .local = "£" } },
    .{ "JPY", Currency{ .symbol = "¥", .local = "￥", .digits = 0 } },
    .{ "CNY", Currency{ .symbol = "CN¥", .local = "¥" } },
    .{ "KRW", Currency{ .symbol = "₩", .local = "₩", .digits = 0 } },
    .{ "INR", Currency{ .symbol = "₹", .local = "₹" } },
    .{ "RUB", Currency{ .symbol = "RUB", .local = "₽" } },
    .{ "UAH", Currency{ .symbol = "UAH", .local = "₴" } },
    .{ "PLN", Currency{ .symbol = "PLN", .local = "zł" } },
    .{ "CZK", Currency{ .symbol = "CZK", .local = "Kč" } },
    .{ "SEK", Currency{ .symbol = "SEK", .local = "kr" } },
    .{ "NOK", Currency{ .symbol = "NOK", .local = "kr" } },
    .{ "DKK", Currency{ .symbol = "DKK", .local = "kr." } },
    .{ "CHF", Currency{ .symbol = "CHF", .local = "CHF" } },
    .{ "TRY", Currency{ .symbol = "TRY", .local = "₺" } },
    .{ "BRL", Currency{ .symbol = "R$", .local = "R$" } },
    .{ "MXN", Currency{ .symbol = "MX$", .local = "$" } },
    .{ "ARS", Currency{ .symbol = "ARS", .local = "$" } },
    .{ "COP", Currency{ .symbol = "COP", .local = "$" } },
    .{ "CLP", Currency{ .symbol = "CLP", .local = "$", .digits = 0 } },
    .{ "CAD", Currency{ .symbol = "CA$", .local = "$" } },
    .{ "AUD", Currency{ .symbol = "A$", .local = "$" } },
    .{ "NZD", Currency{ .symbol = "NZ$", .local = "$" } },
    .{ "SGD", Currency{ .symbol = "SGD", .local = "$" } },
    .{ "HKD", Currency{ .symbol = "HK$", .local = "HK$" } },
    .{ "TWD", Currency{ .symbol = "NT$", .local = "$" } },
    .{ "KES", Currency{ .symbol = "KES", .local = "Ksh" } },
    .{ "TZS", Currency{ .symbol = "TZS", .local = "TSh", .digits = 0 } },
    .{ "UGX", Currency{ .symbol = "UGX", .local = "USh", .digits = 0 } },
    .{ "NGN", Currency{ .symbol = "NGN", .local = "₦" } },
    .{ "ZAR", Currency{ .symbol = "ZAR", .local = "R" } },
    .{ "EGP", Currency{ .symbol = "EGP", .local = "E£" } },
    .{ "ILS", Currency{ .symbol = "₪", .local = "₪" } },
    .{ "AED", Currency{ .symbol = "AED", .local = "AED" } },
    .{ "SAR", Currency{ .symbol = "SAR", .local = "SAR" } },
    .{ "BTC", Currency{ .symbol = "BTC", .local = "BTC", .digits = 8 } },
});

/// What's known about the currency with ISO code `code` (case-insensitive).
pub fn currency(code: []const u8) ?Currency {
    var buf: [3]u8 = undefined;
    if (code.len != 3) return null;
    return currencies.get(std.ascii.upperString(&buf, code));
}

/// The currency of each region, for regional locales whose currency isn't
/// their language's (`en-GB`, `de-CH`, `sw-KE`).
const region_currencies = std.StaticStringMap([]const u8).initComptime(.{
    .{ "US", "USD" }, .{ "GB", "GBP" }, .{ "IE", "EUR" }, .{ "IN", "INR" }, .{ "AU", "AUD" }, .{ "NZ", "NZD" },
    .{ "CA", "CAD" }, .{ "SG", "SGD" }, .{ "HK", "HKD" }, .{ "TW", "TWD" }, .{ "KE", "KES" }, .{ "TZ", "TZS" },
    .{ "UG", "UGX" }, .{ "NG", "NGN" }, .{ "ZA", "ZAR" }, .{ "EG", "EGP" }, .{ "IL", "ILS" }, .{ "AE", "AED" },
    .{ "SA", "SAR" }, .{ "DE", "EUR" }, .{ "AT", "EUR" }, .{ "FR", "EUR" }, .{ "BE", "EUR" }, .{ "LU", "EUR" },
    .{ "ES", "EUR" }, .{ "IT", "EUR" }, .{ "NL", "EUR" }, .{ "PT", "EUR" }, .{ "FI", "EUR" }, .{ "GR", "EUR" },
    .{ "CH", "CHF" }, .{ "LI", "CHF" }, .{ "BR", "BRL" }, .{ "MX", "MXN" }, .{ "AR", "ARS" }, .{ "CO", "COP" },
    .{ "CL", "CLP" }, .{ "JP", "JPY" }, .{ "CN", "CNY" }, .{ "KR", "KRW" }, .{ "RU", "RUB" }, .{ "UA", "UAH" },
    .{ "PL", "PLN" }, .{ "CZ", "CZK" }, .{ "SE", "SEK" }, .{ "NO", "NOK" }, .{ "DK", "DKK" }, .{ "TR", "TRY" },
});

/// The region subtag of `tag` upcased into `buf` (`"CH"` for `de-CH`,
/// `"TW"` for `zh-Hant-TW`, `"419"` for `es-419`), or `null`.
fn regionOf(tag: []const u8, buf: *[3]u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, tag, "-_");
    _ = it.next();
    while (it.next()) |sub| {
        const is_region = (sub.len == 2 and std.ascii.isAlphabetic(sub[0]) and std.ascii.isAlphabetic(sub[1])) or
            (sub.len == 3 and std.ascii.isDigit(sub[0]) and std.ascii.isDigit(sub[1]) and std.ascii.isDigit(sub[2]));
        if (is_region) return std.ascii.upperString(buf, sub);
        // A script (4 letters) may come before the region; anything else
        // ends the search.
        if (sub.len != 4) return null;
    }
    return null;
}

fn hasScript(tag: []const u8, script: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, tag, "-_");
    _ = it.next();
    const sub = it.next() orelse return false;
    return std.ascii.eqlIgnoreCase(sub, script);
}

fn oneOf(text: []const u8, comptime options: []const []const u8) bool {
    inline for (options) |o| if (std.mem.eql(u8, text, o)) return true;
    return false;
}

/// The built-in localization data for `locale`: its language's, adjusted
/// for its region (`en-GB` dates, `de-CH` and `es-MX` numbers, `pt-PT`
/// grouping, each region's currency). An unknown language uses English's.
pub fn localeData(locale: []const u8) LocaleData {
    var lang_buf: [8]u8 = undefined;
    const lang_tag = language(locale);
    const lang = if (lang_tag.len <= lang_buf.len) std.ascii.lowerString(&lang_buf, lang_tag) else "en";
    var data = (languages.get(lang) orelse &l10n_en).*;
    var region_buf: [3]u8 = undefined;
    const reg = regionOf(locale, &region_buf);

    if (std.mem.eql(u8, lang, "en")) {
        if (reg) |r| if (!oneOf(r, &.{ "US", "CA", "PH", "PR", "UM", "VI", "AS", "GU", "MP" })) {
            data = l10n_en_gb;
        };
        if (reg) |r| if (std.mem.eql(u8, r, "IN")) {
            data.number.grouping = .indian;
        };
    } else if (std.mem.eql(u8, lang, "de")) {
        if (reg) |r| if (oneOf(r, &.{ "CH", "LI" })) {
            data.number = .{ .separator = ".", .delimiter = "’" };
            data.currency_format = "%u" ++ nbsp ++ "%n";
            data.percent_format = "%n%";
        } else if (std.mem.eql(u8, r, "AT")) {
            data.currency_format = "%u" ++ nbsp ++ "%n";
        };
    } else if (std.mem.eql(u8, lang, "fr")) {
        if (reg) |r| if (std.mem.eql(u8, r, "CA")) {
            data.number.delimiter = nbsp;
            data.date = .{ .default = "%Y-%m-%d", .short = "%-d %b", .long = "%-d %B %Y" };
        };
    } else if (std.mem.eql(u8, lang, "es")) {
        if (reg) |r| if (oneOf(r, &.{ "MX", "US", "419", "PR", "GT", "DO", "HN", "NI", "PA", "SV" })) {
            data.number = .{ .separator = ".", .delimiter = "," };
            data.currency_format = "%u%n";
        };
    } else if (std.mem.eql(u8, lang, "pt")) {
        // Brazil's conventions are the language default; elsewhere
        // Portuguese follows Portugal.
        if (reg) |r| if (!std.mem.eql(u8, r, "BR")) {
            data.number = .{ .separator = ",", .delimiter = nbsp, .min_grouping = 2 };
            data.currency_format = "%n" ++ nbsp ++ "%u";
        };
    } else if (std.mem.eql(u8, lang, "zh")) {
        const traditional = hasScript(locale, "Hant") or (reg != null and oneOf(reg.?, &.{ "TW", "HK", "MO" }));
        if (traditional) data.names.abbr_days = .{ "週日", "週一", "週二", "週三", "週四", "週五", "週六" };
    }

    if (reg) |r| if (region_currencies.get(r)) |code| {
        data.currency = code;
    };
    return data;
}

//------------------------------------------------------------------------------
// Numbers
//------------------------------------------------------------------------------

/// A plain decimal split into its parts: `-1234.50` is negative, `"1234"`
/// and `"50"`.
const Decimal = struct {
    negative: bool,
    int: []const u8,
    frac: []const u8,

    fn parse(text: []const u8) ?Decimal {
        const negative = text.len > 0 and text[0] == '-';
        const body = if (text.len > 0 and (text[0] == '-' or text[0] == '+')) text[1..] else text;
        const dot = std.mem.indexOfScalar(u8, body, '.');
        const int = body[0 .. dot orelse body.len];
        const frac = if (dot) |d| body[d + 1 ..] else "";
        if (int.len == 0) return null;
        for (int) |c| if (!std.ascii.isDigit(c)) return null;
        for (frac) |c| if (!std.ascii.isDigit(c)) return null;
        return .{ .negative = negative, .int = int, .frac = frac };
    }
};

/// `text`, a plain decimal (`-1234.567`), rounded half away from zero to
/// `precision` fraction digits, which it then always has: `"2.675"` at 2 is
/// `"2.68"` and `"7"` is `"7.00"`. Rounding the decimal text rather than
/// the binary float is what makes 2.675 round up, as Ruby's `round` and
/// Rails' number helpers do. Returns `null` when `text` isn't a decimal.
pub fn roundDecimal(allocator: std.mem.Allocator, text: []const u8, precision: usize) error{OutOfMemory}!?[]u8 {
    const d = Decimal.parse(text) orelse return null;
    // The kept digits, most significant first, with room for a carry.
    var digits: std.ArrayList(u8) = .empty;
    defer digits.deinit(allocator);
    try digits.append(allocator, '0');
    try digits.appendSlice(allocator, d.int);
    for (0..precision) |idx| try digits.append(allocator, if (idx < d.frac.len) d.frac[idx] else '0');
    if (precision < d.frac.len and d.frac[precision] >= '5') {
        var idx = digits.items.len;
        while (idx > 0) {
            idx -= 1;
            if (digits.items[idx] == '9') {
                digits.items[idx] = '0';
            } else {
                digits.items[idx] += 1;
                break;
            }
        }
    }
    const int_len = digits.items.len - precision;
    var int: []const u8 = digits.items[0..int_len];
    while (int.len > 1 and int[0] == '0') int = int[1..];
    const frac = digits.items[int_len..];
    const zero = std.mem.allEqual(u8, int, '0') and std.mem.allEqual(u8, frac, '0');
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (d.negative and !zero) try out.append(allocator, '-');
    try out.appendSlice(allocator, int);
    if (precision > 0) {
        try out.append(allocator, '.');
        try out.appendSlice(allocator, frac);
    }
    return try out.toOwnedSlice(allocator);
}

/// `text` (a plain decimal) without trailing fraction zeros, or the
/// fraction at all when it's only zeros: `"1.50"` → `"1.5"`, `"2.00"` →
/// `"2"`.
pub fn stripInsignificantZeros(text: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, text, '.') == null) return text;
    const trimmed = std.mem.trimEnd(u8, text, "0");
    return if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '.') trimmed[0 .. trimmed.len - 1] else trimmed;
}

/// `text`, a plain decimal (`-1234567.5`), written the way `style` says:
/// integer digits grouped with its delimiter, its decimal separator.
/// Returns `null` when `text` isn't a decimal.
pub fn formatDecimal(allocator: std.mem.Allocator, text: []const u8, style: NumberStyle) error{OutOfMemory}!?[]u8 {
    const d = Decimal.parse(text) orelse return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (d.negative) try out.append(allocator, '-');
    const n = d.int.len;
    const grouped = style.delimiter.len > 0 and n > 3 and n - 3 >= style.min_grouping;
    if (!grouped) {
        try out.appendSlice(allocator, d.int);
    } else {
        // The width of the first group; the rest are 3 digits (standard),
        // or 2 then a final 3 (Indian).
        const lead = switch (style.grouping) {
            .standard => (n - 1) % 3 + 1,
            .indian => (n - 3 - 1) % 2 + 1,
        };
        try out.appendSlice(allocator, d.int[0..lead]);
        var pos = lead;
        while (pos < n) {
            const width: usize = if (style.grouping == .indian and n - pos > 3) 2 else 3;
            try out.appendSlice(allocator, style.delimiter);
            try out.appendSlice(allocator, d.int[pos .. pos + width]);
            pos += width;
        }
    }
    if (d.frac.len > 0) {
        try out.appendSlice(allocator, style.separator);
        try out.appendSlice(allocator, d.frac);
    }
    return try out.toOwnedSlice(allocator);
}

/// `pattern` with `%n` replaced by `number` and `%u` by `unit` (Rails'
/// currency and percentage formats).
pub fn applyPattern(allocator: std.mem.Allocator, pattern: []const u8, number: []const u8, unit: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < pattern.len) {
        if (pattern[i] == '%' and i + 1 < pattern.len and (pattern[i + 1] == 'n' or pattern[i + 1] == 'u')) {
            try out.appendSlice(allocator, if (pattern[i + 1] == 'n') number else unit);
            i += 2;
            continue;
        }
        try out.append(allocator, pattern[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Whether `cp` is a currency symbol (Unicode category Sc).
fn isCurrencySymbol(cp: u21) bool {
    return switch (cp) {
        '$', 0xA2...0xA5, 0x58F, 0x60B, 0x7FE, 0x7FF, 0x9F2, 0x9F3, 0x9FB, 0xAF1, 0xBF9, 0xE3F, 0x17DB, 0x20A0...0x20C0, 0xA838, 0xFDFC, 0xFE69, 0xFF04, 0xFFE0, 0xFFE1, 0xFFE5, 0xFFE6 => true,
        else => false,
    };
}

/// `pattern` (a currency format) with a no-break space added between `%u`
/// and `%n` where CLDR's currency spacing puts one: when the unit's
/// character next to the number is a letter or punctuation rather than a
/// symbol, so `Ksh 1,234.50` and `CHF 1’234.50` but `$1,234.50`.
pub fn spaceCurrency(allocator: std.mem.Allocator, pattern: []const u8, unit: []const u8) error{OutOfMemory}![]const u8 {
    if (unit.len == 0) return pattern;
    const view = std.unicode.Utf8View.init(unit) catch return pattern;
    var it = view.iterator();
    const first = it.nextCodepoint().?;
    var last = first;
    while (it.nextCodepoint()) |cp| last = cp;
    const needs = struct {
        fn f(cp: u21) bool {
            return !isCurrencySymbol(cp) and cp != ' ' and cp != 0xA0 and cp != 0x202F;
        }
    }.f;
    if (std.mem.indexOf(u8, pattern, "%u%n")) |at| if (needs(last)) {
        return std.mem.concat(allocator, u8, &.{ pattern[0 .. at + 2], nbsp, pattern[at + 2 ..] });
    };
    if (std.mem.indexOf(u8, pattern, "%n%u")) |at| if (needs(first)) {
        return std.mem.concat(allocator, u8, &.{ pattern[0 .. at + 2], nbsp, pattern[at + 2 ..] });
    };
    return pattern;
}

//------------------------------------------------------------------------------
// Dates and times
//------------------------------------------------------------------------------

/// Whether `format` shows the day of the month (`%d`, `%e`, `%-d`, ...),
/// which picks the genitive month names over the standalone ones.
fn showsDay(format: []const u8) bool {
    var i: usize = 0;
    while (i < format.len) : (i += 1) {
        if (format[i] != '%') continue;
        i += 1;
        while (i < format.len and std.mem.indexOfScalar(u8, "-_0^#", format[i]) != null) i += 1;
        while (i < format.len and std.ascii.isDigit(format[i])) i += 1;
        if (i < format.len and (format[i] == 'd' or format[i] == 'e')) return true;
    }
    return false;
}

/// `format` with the conversions that show words (`%a %A %b %B %h %p %P`,
/// and the `%c %+ %r %v` that contain them) replaced by `names`' words for
/// the time with fields `f`, ready for `strftime`: the rest are kept and
/// the words' own `%` are escaped. The `^` and `#` flags upcase a word (see
/// `toUpper`) and a width pads it with spaces, as `strftime` would.
pub fn localizeFormat(allocator: std.mem.Allocator, format: []const u8, names: DateNames, f: times.Fields) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try localizeInto(&out, allocator, format, names, f, showsDay(format));
    return out.toOwnedSlice(allocator);
}

fn localizeInto(out: *std.ArrayList(u8), allocator: std.mem.Allocator, format: []const u8, names: DateNames, f: times.Fields, with_day: bool) error{OutOfMemory}!void {
    var i: usize = 0;
    while (i < format.len) {
        if (format[i] != '%' or i + 1 == format.len) {
            try out.append(allocator, format[i]);
            i += 1;
            continue;
        }
        const start = i;
        i += 1;
        var upcase = false;
        var flags = false;
        while (i < format.len and std.mem.indexOfScalar(u8, "-_0^#", format[i]) != null) : (i += 1) {
            if (format[i] == '^' or format[i] == '#') upcase = true;
            flags = true;
        }
        var width: usize = 0;
        while (i < format.len and std.ascii.isDigit(format[i])) : (i += 1) width = width *| 10 +| (format[i] - '0');
        if (i == format.len) {
            try out.appendSlice(allocator, format[start..]);
            return;
        }
        const conversion = format[i];
        i += 1;
        const months = if (with_day) names.months else names.standalone_months orelse names.months;
        const abbr_months = if (with_day) names.abbr_months else names.standalone_abbr_months orelse names.abbr_months;
        const word: []const u8 = switch (conversion) {
            'A' => names.days[f.wday],
            'a' => names.abbr_days[f.wday],
            'B' => months[f.month - 1],
            'b', 'h' => abbr_months[f.month - 1],
            'p', 'P' => {
                const text = if (f.hour < 12) names.am else names.pm;
                const cased = try allocator.dupe(u8, text);
                defer allocator.free(cased);
                if (conversion == 'p') _ = std.ascii.upperString(cased, cased) else _ = std.ascii.lowerString(cased, cased);
                try appendWord(out, allocator, cased, false, width);
                continue;
            },
            'c', '+', 'r', 'v' => {
                if (flags or width > 0) {
                    try out.appendSlice(allocator, format[start..i]);
                    continue;
                }
                const expansion = switch (conversion) {
                    'c' => "%a %b %e %H:%M:%S %Y",
                    '+' => "%a %b %e %H:%M:%S %Z %Y",
                    'r' => "%I:%M:%S %p",
                    else => "%e-%^b-%Y",
                };
                try localizeInto(out, allocator, expansion, names, f, true);
                continue;
            },
            else => {
                try out.appendSlice(allocator, format[start..i]);
                continue;
            },
        };
        try appendWord(out, allocator, word, upcase, width);
    }
}

/// `word` for `strftime`: `%` escaped, upcased when asked, left-padded
/// with spaces to `width` characters.
fn appendWord(out: *std.ArrayList(u8), allocator: std.mem.Allocator, word: []const u8, upcase: bool, width: usize) error{OutOfMemory}!void {
    const chars = std.unicode.utf8CountCodepoints(word) catch word.len;
    if (width > chars) try out.appendNTimes(allocator, ' ', width - chars);
    var view = std.unicode.Utf8View.init(word) catch {
        // Not UTF-8: escape the bytes as they are.
        for (word) |c| {
            if (c == '%') try out.append(allocator, '%');
            try out.append(allocator, c);
        }
        return;
    };
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp == '%') try out.append(allocator, '%');
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(if (upcase) toUpper(cp) else cp, &buf) catch unreachable;
        try out.appendSlice(allocator, buf[0..len]);
    }
}

/// The uppercase of `cp` for the scripts the built-in month and day names
/// use: ASCII, Latin-1, Latin Extended-A, Greek and Cyrillic. Other
/// characters (and those without a simple uppercase, like `ß`) are kept.
pub fn toUpper(cp: u21) u21 {
    return switch (cp) {
        'a'...'z' => cp - 0x20,
        0xE0...0xF6, 0xF8...0xFE => cp - 0x20,
        0xFF => 0x178,
        // Latin Extended-A pairs its cases odd-after-even, except in the two
        // runs that start one letter later.
        0x101...0x137, 0x14B...0x177 => if (cp % 2 == 1) cp - 1 else cp,
        0x13A...0x148, 0x17A...0x17E => if (cp % 2 == 0) cp - 1 else cp,
        0x3AC => 0x386,
        0x3AD...0x3AF => cp - 0x25,
        0x3B1...0x3C1, 0x3C3...0x3CB => cp - 0x20,
        0x3C2 => 0x3A3,
        0x3CC => 0x38C,
        0x3CD, 0x3CE => cp - 0x3F,
        0x430...0x44F => cp - 0x20,
        0x450...0x45F => cp - 0x50,
        // Cyrillic extensions (Ukrainian ґ among them) pair even-odd.
        0x461...0x481, 0x48B...0x4BF => if (cp % 2 == 1) cp - 1 else cp,
        else => cp,
    };
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

fn cat(locale: []const u8, n: i64) Category {
    return category(locale, .fromInt(n));
}

fn catDecimal(locale: []const u8, text: []const u8) Category {
    return category(locale, Operands.fromDecimal(text).?);
}

test "plural operands" {
    const o = Operands.fromDecimal("1.50").?;
    try testing.expectEqual(@as(u64, 1), o.i);
    try testing.expectEqual(@as(u32, 2), o.v);
    try testing.expectEqual(@as(u64, 50), o.f);
    try testing.expectEqual(@as(u64, 5), o.t);
    try testing.expectEqual(Operands{ .i = 1, .v = 1 }, Operands.fromFloat(1.0));
    try testing.expectEqual(Operands{ .i = 2, .v = 1, .f = 5, .t = 5 }, Operands.fromFloat(-2.5));
    try testing.expectEqual(Operands{ .i = 7 }, Operands.fromInt(-7));
    try testing.expect(Operands.fromDecimal("1.") == null);
    try testing.expect(Operands.fromDecimal("x") == null);
}

test "plural rules: English, German, Japanese, French" {
    try testing.expectEqual(Category.one, cat("en", 1));
    try testing.expectEqual(Category.other, cat("en", 0));
    try testing.expectEqual(Category.other, cat("en", 2));
    try testing.expectEqual(Category.other, catDecimal("en", "1.0"));
    try testing.expectEqual(Category.one, cat("de-AT", 1));
    try testing.expectEqual(Category.other, cat("de", 5));
    try testing.expectEqual(Category.other, cat("ja", 1));
    try testing.expectEqual(Category.one, cat("fr", 0));
    try testing.expectEqual(Category.one, catDecimal("fr", "1.5"));
    try testing.expectEqual(Category.other, cat("fr", 2));
    try testing.expectEqual(Category.many, cat("fr", 1_000_000));
    try testing.expectEqual(Category.one, cat("unknown", 1));
    try testing.expectEqual(Category.other, cat("unknown", 3));
}

test "plural rules: Slavic languages" {
    const ru = [_]struct { i64, Category }{
        .{ 1, .one },    .{ 21, .one },  .{ 101, .one }, .{ 2, .few },   .{ 4, .few },  .{ 22, .few },
        .{ 5, .many },   .{ 11, .many }, .{ 12, .many }, .{ 14, .many }, .{ 0, .many }, .{ 111, .many },
        .{ 112, .many },
    };
    for (ru) |case| try testing.expectEqual(case[1], cat("ru", case[0]));
    try testing.expectEqual(Category.other, catDecimal("ru", "1.5"));
    try testing.expectEqual(Category.few, cat("uk", 3));

    try testing.expectEqual(Category.one, cat("pl", 1));
    try testing.expectEqual(Category.many, cat("pl", 21));
    try testing.expectEqual(Category.few, cat("pl", 22));
    try testing.expectEqual(Category.many, cat("pl", 0));
    try testing.expectEqual(Category.many, cat("pl", 12));

    try testing.expectEqual(Category.one, cat("cs", 1));
    try testing.expectEqual(Category.few, cat("cs", 3));
    try testing.expectEqual(Category.other, cat("cs", 5));
    try testing.expectEqual(Category.many, catDecimal("cs", "1.5"));

    try testing.expectEqual(Category.one, cat("hr", 21));
    try testing.expectEqual(Category.few, cat("sr", 23));
    try testing.expectEqual(Category.other, cat("bs", 11));
    try testing.expectEqual(Category.one, catDecimal("hr", "0.1"));

    try testing.expectEqual(Category.one, cat("sl", 101));
    try testing.expectEqual(Category.two, cat("sl", 2));
    try testing.expectEqual(Category.few, cat("sl", 4));
    try testing.expectEqual(Category.other, cat("sl", 5));
}

test "plural rules: Arabic, Hebrew, Welsh, Irish, Baltic, Romanian" {
    const ar = [_]struct { i64, Category }{
        .{ 0, .zero },  .{ 1, .one },   .{ 2, .two },     .{ 3, .few },     .{ 10, .few }, .{ 103, .few },
        .{ 11, .many }, .{ 99, .many }, .{ 100, .other }, .{ 102, .other },
    };
    for (ar) |case| try testing.expectEqual(case[1], cat("ar", case[0]));
    try testing.expectEqual(Category.other, catDecimal("ar", "0.5"));

    try testing.expectEqual(Category.one, cat("he", 1));
    try testing.expectEqual(Category.two, cat("he", 2));
    try testing.expectEqual(Category.other, cat("he", 20));
    try testing.expectEqual(Category.many, cat("cy", 6));
    try testing.expectEqual(Category.few, cat("cy", 3));
    try testing.expectEqual(Category.other, cat("cy", 4));
    try testing.expectEqual(Category.few, cat("ga", 5));
    try testing.expectEqual(Category.many, cat("ga", 8));
    try testing.expectEqual(Category.other, cat("ga", 11));

    try testing.expectEqual(Category.one, cat("lt", 21));
    try testing.expectEqual(Category.few, cat("lt", 9));
    try testing.expectEqual(Category.other, cat("lt", 11));
    try testing.expectEqual(Category.many, catDecimal("lt", "0.5"));
    try testing.expectEqual(Category.zero, cat("lv", 10));
    try testing.expectEqual(Category.one, cat("lv", 21));
    try testing.expectEqual(Category.other, cat("lv", 2));

    try testing.expectEqual(Category.one, cat("ro", 1));
    try testing.expectEqual(Category.few, cat("ro", 0));
    try testing.expectEqual(Category.few, cat("ro", 19));
    try testing.expectEqual(Category.other, cat("ro", 20));
    try testing.expectEqual(Category.few, cat("ro", 101));
}

test "plural rules: Portuguese variants and others" {
    try testing.expectEqual(Category.one, cat("pt", 0));
    try testing.expectEqual(Category.one, cat("pt-BR", 1));
    try testing.expectEqual(Category.other, cat("pt-PT", 0));
    try testing.expectEqual(Category.one, cat("pt_PT", 1));
    try testing.expectEqual(Category.one, cat("es", 1));
    try testing.expectEqual(Category.many, cat("es", 2_000_000));
    try testing.expectEqual(Category.one, cat("hi", 0));
    try testing.expectEqual(Category.one, catDecimal("da", "0.5"));
    try testing.expectEqual(Category.one, cat("is", 21));
    try testing.expectEqual(Category.other, cat("is", 11));
    try testing.expectEqual(Category.one, cat("fil", 5));
    try testing.expectEqual(Category.other, cat("fil", 4));
    try testing.expectEqual(Category.one, cat("tr", 1));
    try testing.expectEqual(Category.other, catDecimal("tr", "1.5"));
}

test "plural categories per locale" {
    try testing.expectEqualSlices(Category, &.{.other}, categories("ja"));
    try testing.expectEqualSlices(Category, &.{ .one, .other }, categories("de"));
    try testing.expectEqualSlices(Category, &.{ .one, .few, .many, .other }, categories("ru"));
    try testing.expectEqualSlices(Category, &.{ .zero, .one, .two, .few, .many, .other }, categories("ar"));
    // Every category a locale produces is one it declares.
    const locales = [_][]const u8{ "en", "fr", "ru", "pl", "cs", "hr", "sl", "lt", "lv", "ro", "ar", "he", "ga", "cy", "pt-PT", "is", "fil", "da" };
    for (locales) |locale| {
        for (0..1200) |n| {
            const c = cat(locale, @intCast(n));
            try testing.expect(std.mem.indexOfScalar(Category, categories(locale), c) != null);
        }
        try testing.expect(std.mem.indexOfScalar(Category, categories(locale), cat(locale, 1_000_000)) != null);
    }
}

test "locale tags" {
    for ([_][]const u8{ "en", "de-AT", "pt_BR", "zh-Hant-TW", "sr-Latn", "es-419", "ast" }) |tag| try testing.expect(isValidLocale(tag));
    for ([_][]const u8{ "", "e", "1x", "de-", "-de", "de--AT", "../etc", "de AT", "en-toolongsubtag", "de.yml" }) |tag| try testing.expect(!isValidLocale(tag));
    try testing.expectEqualStrings("de", language("de-AT"));
    try testing.expectEqualStrings("zh-Hant", parent("zh-Hant-TW").?);
    try testing.expectEqualStrings("pt", parent("pt_BR").?);
    try testing.expect(parent("de") == null);
    try testing.expect(sameLocale("pt_br", "pt-BR"));
    try testing.expect(!sameLocale("pt", "pt-BR"));
}

test "POSIX locale detection" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("de-DE", fromPosix("de_DE.UTF-8@euro", &buf).?);
    try testing.expect(fromPosix("C.UTF-8", &buf) == null);
    try testing.expect(fromPosix("POSIX", &buf) == null);
    try testing.expectEqualStrings("fr-CA", systemLocale(null, "", "fr_CA.UTF-8", null, &buf).?);
    try testing.expectEqualStrings("ja-JP", systemLocale("ja_JP.UTF-8", "de_DE", "en_US", null, &buf).?);
    try testing.expectEqualStrings("pt-BR", systemLocale(null, null, "en_US.UTF-8", "pt_BR:pt:en", &buf).?);
    // LANGUAGE is ignored under the C locale.
    try testing.expect(systemLocale(null, null, "C", "de", &buf) == null);
    try testing.expect(systemLocale(null, null, null, null, &buf) == null);
}

test "Accept-Language parsing and negotiation" {
    const prefs = try parseAcceptLanguage(testing.allocator, "fr-CH, fr;q=0.9, en;q=0.8, de;q=0.7, *;q=0.5, xx;q=0, bad tag");
    defer testing.allocator.free(prefs);
    try testing.expectEqual(@as(usize, 5), prefs.len);
    try testing.expectEqualStrings("fr-CH", prefs[0].tag);
    try testing.expectEqual(@as(u16, 900), prefs[1].q);
    try testing.expectEqualStrings("*", prefs[4].tag);

    const reordered = try parseAcceptLanguage(testing.allocator, "en;q=0.5,de");
    defer testing.allocator.free(reordered);
    try testing.expectEqualStrings("de", reordered[0].tag);

    const available = [_][]const u8{ "en", "de", "pt-BR" };
    try testing.expectEqual(@as(?usize, 1), negotiate(&.{"de-CH"}, &available));
    try testing.expectEqual(@as(?usize, 2), negotiate(&.{"pt"}, &available));
    try testing.expectEqual(@as(?usize, 2), negotiate(&.{"pt_br"}, &available));
    try testing.expectEqual(@as(?usize, 0), negotiate(&.{ "ja", "en-GB" }, &available));
    try testing.expectEqual(@as(?usize, 0), negotiate(&.{ "ja", "*" }, &available));
    try testing.expectEqual(@as(?usize, null), negotiate(&.{"ja"}, &available));
    try testing.expectEqual(@as(?u16, 125), parseQ("0.125"));
    try testing.expectEqual(@as(?u16, 1000), parseQ("1.000"));
    try testing.expectEqual(@as(?u16, null), parseQ("1.5"));
}

test "interpolation templates" {
    var t: Template = .{ .source = "%{count} Nachrichten, 100%% sicher, %{bad name} %" };
    const expected = [_]Segment{
        .{ .placeholder = "count" },
        .{ .text = " Nachrichten, 100" },
        .{ .text = "%" },
        .{ .text = " sicher, " },
        .{ .text = "%{bad name} " },
        .{ .text = "%" },
    };
    for (expected) |want| {
        const got = t.next().?;
        try testing.expectEqualDeep(want, got);
    }
    try testing.expect(t.next() == null);
}

fn expectRounded(want: []const u8, text: []const u8, precision: usize) !void {
    const got = (try roundDecimal(testing.allocator, text, precision)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "decimal rounding rounds the written digits half away from zero" {
    try expectRounded("2.68", "2.675", 2);
    try expectRounded("-2.68", "-2.675", 2);
    try expectRounded("7.00", "7", 2);
    try expectRounded("1000", "999.5", 0);
    try expectRounded("10.0", "9.96", 1);
    try expectRounded("0.1", "0.05", 1);
    try expectRounded("1.2", "1.24999", 1);
    try expectRounded("0.00", "-0.001", 2);
    try expectRounded("12", "12.3", 0);
    try testing.expect((try roundDecimal(testing.allocator, "1e5", 2)) == null);
    try testing.expectEqualStrings("1.5", stripInsignificantZeros("1.500"));
    try testing.expectEqualStrings("2", stripInsignificantZeros("2.00"));
    try testing.expectEqualStrings("100", stripInsignificantZeros("100"));
}

fn expectFormatted(want: []const u8, text: []const u8, style: NumberStyle) !void {
    const got = (try formatDecimal(testing.allocator, text, style)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "decimal grouping: standard, Indian, minimum grouping digits" {
    try expectFormatted("1,234,567.891", "1234567.891", .{});
    try expectFormatted("-999", "-999", .{});
    try expectFormatted("1,000", "1000", .{});
    try expectFormatted("1.234.567,5", "1234567.5", localeData("de").number);
    try expectFormatted("1\u{202f}234,5", "1234.5", localeData("fr").number);
    try expectFormatted("12,34,567", "1234567", localeData("hi").number);
    try expectFormatted("1,23,45,67,890.25", "1234567890.25", localeData("en-IN").number);
    try expectFormatted("1,234", "1234", localeData("en-IN").number);
    try expectFormatted("1234", "1234", localeData("es").number);
    try expectFormatted("12.345", "12345", localeData("es").number);
    try expectFormatted("1,234", "1234", localeData("es-MX").number);
    try expectFormatted("1’234.5", "1234.5", localeData("de-CH").number);
    try expectFormatted("1234", "1234", .{ .delimiter = "" });
}

test "locale data: languages, regions and currencies" {
    try testing.expectEqualStrings("%Y-%m-%d", localeData("en").date.default);
    try testing.expectEqualStrings("%Y-%m-%d", localeData("en-US").date.default);
    try testing.expectEqualStrings("%d/%m/%Y", localeData("en-GB").date.default);
    try testing.expectEqualStrings("GBP", localeData("en-GB").currency);
    try testing.expectEqualStrings("KES", localeData("en-KE").currency);
    try testing.expectEqualStrings("KES", localeData("sw_KE").currency);
    try testing.expectEqualStrings("TZS", localeData("sw").currency);
    try testing.expectEqualStrings("CHF", localeData("de-CH").currency);
    try testing.expectEqualStrings("EUR", localeData("pt-PT").currency);
    try testing.expectEqualStrings("BRL", localeData("pt").currency);
    try testing.expectEqualStrings("Januar", localeData("de-AT").names.months[0]);
    try testing.expectEqualStrings("週一", localeData("zh-Hant-TW").names.abbr_days[1]);
    try testing.expectEqualStrings("周一", localeData("zh-CN").names.abbr_days[1]);
    // An unknown language falls back to English.
    try testing.expectEqualStrings("January", localeData("xx").names.months[0]);
    try testing.expectEqualStrings("USD", localeData("xx").currency);
    try testing.expectEqual(@as(u8, 0), currency("jpy").?.digits);
    try testing.expectEqualStrings("CA$", currency("CAD").?.symbol);
    try testing.expect(currency("XYZ") == null);
    // Every built-in locale's formats only name conversions strftime knows.
    for (localizedLanguages()) |lang| {
        const data = localeData(lang);
        for ([_][]const u8{ data.date.default, data.date.short, data.date.long, data.time.default, data.time.short, data.time.long }) |f| {
            try testing.expect(f.len > 0);
        }
        try testing.expect(currency(data.currency) != null);
    }
}

test "currency spacing" {
    const a = testing.allocator;
    try testing.expectEqualStrings("%u%n", try spaceCurrency(a, "%u%n", "$"));
    try testing.expectEqualStrings("%u%n", try spaceCurrency(a, "%u%n", "CA$"));
    try testing.expectEqualStrings("%u%n", try spaceCurrency(a, "%u%n", "￥"));
    try testing.expectEqualStrings("%n %u", try spaceCurrency(a, "%n %u", "kr"));
    const ksh = try spaceCurrency(a, "%u%n", "Ksh");
    defer a.free(ksh);
    try testing.expectEqualStrings("%u\u{a0}%n", ksh);
    const kr = try spaceCurrency(a, "%n%u", "kr.");
    defer a.free(kr);
    try testing.expectEqualStrings("%n\u{a0}%u", kr);
    try testing.expectEqualStrings("%n%u", try spaceCurrency(a, "%n%u", "€"));
}

test "pattern substitution" {
    const got = try applyPattern(testing.allocator, "%n %u (%x)", "1,00", "€");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("1,00 € (%x)", got);
    const turkish = try applyPattern(testing.allocator, localeData("tr").percent_format, "50", "");
    defer testing.allocator.free(turkish);
    try testing.expectEqualStrings("%50", turkish);
}

fn expectLocalized(want: []const u8, locale: []const u8, format: []const u8, f: times.Fields) !void {
    const got = try localizeFormat(testing.allocator, format, localeData(locale).names, f);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "localized strftime formats" {
    // Thursday, 5 March 2026, 14:07.
    const f = times.fieldsOf(times.localSeconds(2026, 3, 5, 14, 7, 0));
    try expectLocalized("Donnerstag, %-d. März %Y", "de", "%A, %-d. %B %Y", f);
    try expectLocalized("%d mars %Y", "fr", "%d %B %Y", f);
    try expectLocalized("%-d марта", "ru", "%-d %B", f);
    try expectLocalized("март %Y", "ru", "%B %Y", f);
    try expectLocalized("MÄRZ", "de", "%^B", f);
    try expectLocalized("МАРТ ЧЕТВЕРГ", "ru", "%^B %^A", f);
    try expectLocalized("ŚRODA", "pl", "%^A", times.fieldsOf(times.localSeconds(2026, 3, 4, 0, 0, 0)));
    try testing.expectEqual(@as(u21, 'Ł'), toUpper('ł'));
    try testing.expectEqual(@as(u21, 'Ž'), toUpper('ž'));
    try testing.expectEqual(@as(u21, 'Σ'), toUpper('ς'));
    try testing.expectEqual(@as(u21, 'Ґ'), toUpper('ґ'));
    try testing.expectEqual(@as(u21, 'ß'), toUpper('ß'));
    try expectLocalized("  Do", "de", "%4a", f);
    try expectLocalized("%H:%M PM pm", "en", "%H:%M %p %P", f);
    try expectLocalized("午後", "ja", "%p", f);
    try expectLocalized("%%{x} 100%%", "en", "%%{x} 100%%", f);
    try expectLocalized("jeu. mars %e %H:%M:%S %Y", "fr", "%c", f);
    try expectLocalized("%Y年%-m月%-d日(木)", "ja", localeData("ja").date.long, f);
    // A word containing `%` is escaped for strftime.
    var names = localeData("en").names;
    names.months[2] = "100%";
    const got = try localizeFormat(testing.allocator, "%B", names, f);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("100%%", got);
    // Dangling `%` and unknown conversions pass through.
    try expectLocalized("%Q %", "en", "%Q %", f);
}
