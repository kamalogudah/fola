//! Locale logic behind `I18n` (`require 'fola/i18n'`): CLDR cardinal plural
//! rules, locale tag validation and fallbacks, POSIX locale detection,
//! `Accept-Language` negotiation and `%{name}` interpolation templates.
//! Nothing here touches runtime values; `eval.zig` holds the glue.

const std = @import("std");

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
