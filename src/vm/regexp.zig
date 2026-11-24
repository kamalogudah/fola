//! Regular expressions with ordered backtracking and capture positions.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

/// A compiled-on-demand regular expression, the backing for Fola's `Regexp`.
/// Holds only the pattern source; each match parses it into a backtracking
/// NFA in a scratch arena, so a `Regexp` is a plain value that is free to
/// copy and never needs freeing.
pub const Regexp = struct {
    pattern: []const u8,

    /// Wrap `pattern` (Ruby regexp syntax, without the surrounding slashes). The
    /// slice is borrowed, not copied, and must outlive the `Regexp`. An invalid
    /// pattern is not reported here; it simply never matches.
    pub fn init(pattern: []const u8) Regexp {
        return .{ .pattern = pattern };
    }
    /// The pattern text, as `Regexp#source` returns it.
    pub fn source(self: Regexp) []const u8 {
        return self.pattern;
    }

    /// The leftmost match of the whole pattern in `input` (capture group 0), or
    /// null when nothing matches.
    pub fn match(self: Regexp, input: []const u8) ?[]const u8 {
        const data = self.matchData(input) orelse return null;
        return data.get(0);
    }

    /// The leftmost match in `input` with every capture group's position, or null
    /// when nothing matches. Equivalent to `matchFrom(input, 0)`.
    pub fn matchData(self: Regexp, input: []const u8) ?MatchData {
        return self.matchFrom(input, 0);
    }

    /// The leftmost match that starts at or after byte `offset` of `input`, with
    /// capture positions relative to the start of `input` (so anchors and
    /// lookbehind still see the text before `offset`). Returns null when nothing
    /// matches, when `offset` is past the end, when the pattern is invalid, or
    /// when matching exceeds the backtracking budget at every start position.
    pub fn matchFrom(self: Regexp, input: []const u8, offset: usize) ?MatchData {
        if (offset > input.len) return null;
        // `walk` recurses about once per input byte (`.*` over a long string),
        // which overflows the native stack on a large input; match such an
        // input on a thread with a stack big enough for it.
        if (can_spawn and input.len - offset > deep_input_bytes) {
            var job = DeepMatch{ .regexp = self, .input = input, .offset = offset };
            if (std.Thread.spawn(.{ .stack_size = deep_stack_size }, DeepMatch.run, .{&job})) |thread| {
                thread.join();
                return job.result;
            } else |_| {}
        }
        return self.matchFromHere(input, offset);
    }

    /// The input length from which `matchFrom` matches on a larger stack.
    const can_spawn = !builtin.single_threaded and builtin.os.tag != .wasi;
    const deep_input_bytes = 1024;
    const deep_stack_size = 1024 * 1024 * 1024;

    const DeepMatch = struct {
        regexp: Regexp,
        input: []const u8,
        offset: usize,
        result: ?MatchData = null,

        fn run(job: *DeepMatch) void {
            job.result = job.regexp.matchFromHere(job.input, job.offset);
        }
    };

    fn matchFromHere(self: Regexp, input: []const u8, offset: usize) ?MatchData {
        // Most patterns and inputs fit in this buffer, which saves a pair of
        // mmap/munmap syscalls per match.
        var fallback = std.heap.stackFallback(32 * 1024, std.heap.page_allocator);
        var arena = std.heap.ArenaAllocator.init(fallback.get());
        defer arena.deinit();
        const allocator = arena.allocator();
        var parser = Parser{ .allocator = allocator, .pattern = self.pattern };
        const nfa = parser.compile() catch return null;
        // `walk` clears every entry it sets before returning, so this needs
        // zeroing only once, not before each start position.
        const visiting = allocator.alloc(bool, nfa.states.len * (input.len + 1)) catch return null;
        @memset(visiting, false);
        // A failed `walk` leaves `data` as it found it, so only the start of
        // the match changes from one start position to the next.
        var data = MatchData{ .input = input, .count = parser.capture_count, .names = parser.names };
        for (offset..input.len + 1) |start| {
            data.spans[0] = .{ .start = start, .end = start };
            var budget: usize = 100_000;
            if (walk(nfa.states, nfa.start, nfa.accept, input, start, &data, visiting, &budget, null)) return data;
        }
        return null;
    }

    /// Whether the pattern parses (`Regexp.new` raises `RegexpError` if not).
    pub fn isValid(self: Regexp) bool {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var parser = Parser{ .allocator = arena.allocator(), .pattern = self.pattern };
        _ = parser.compile() catch return false;
        return true;
    }

    /// Whether the pattern matches anywhere in `input` (`Regexp#match?`).
    pub fn matches(self: Regexp, input: []const u8) bool {
        return self.match(input) != null;
    }
};

/// A half-open byte range `[start, end)` of the matched input.
pub const Span = struct { start: usize, end: usize };
/// The most capture groups a pattern may define; group 0 (the whole match)
/// is not counted.
pub const max_captures = 32;
/// The result of a successful match, backing Fola's `MatchData`. Borrows the
/// input; `spans[i]` is null for a group that did not participate.
pub const MatchData = struct {
    input: []const u8,
    count: usize = 0,
    spans: [max_captures + 1]?Span = @splat(null),
    names: [max_captures + 1]?[]const u8 = @splat(null),

    /// The text of capture group `index` (0 is the whole match), or null when the
    /// group does not exist or did not participate (`MatchData#[]`).
    pub fn get(self: MatchData, index: usize) ?[]const u8 {
        if (index > self.count) return null;
        const span = self.spans[index] orelse return null;
        return self.input[span.start..span.end];
    }
    /// The text of the named group `(?<name>...)`, or null when no group has that
    /// name or it did not participate.
    pub fn named(self: MatchData, name: []const u8) ?[]const u8 {
        for (self.names[1 .. self.count + 1], 1..) |entry, i| {
            if (entry) |candidate| if (std.mem.eql(u8, candidate, name)) return self.get(i);
        }
        return null;
    }
    /// Byte offset where group `index` starts, or null (`MatchData#begin`).
    pub fn begin(self: MatchData, index: usize) ?usize {
        return if (index <= self.count and self.spans[index] != null) self.spans[index].?.start else null;
    }
    /// Byte offset just past the end of group `index`, or null (`MatchData#end`).
    pub fn end(self: MatchData, index: usize) ?usize {
        return if (index <= self.count and self.spans[index] != null) self.spans[index].?.end else null;
    }
};

const Kind = enum { epsilon, literal, any, class, begin, end, end_before_newline, word_boundary, non_word_boundary, accept, capture_start, capture_end, backref, lookahead, lookbehind };
const State = struct {
    kind: Kind,
    out1: ?usize = null,
    out2: ?usize = null,
    byte: u8 = 0,
    /// The bytes a `.class` state accepts. A bit set keeps `State` small;
    /// patterns compile on every match, so its size matters.
    bytes: std.StaticBitSet(256) = .initEmpty(),
    slot: usize = 0,
    assertion_start: usize = 0,
    assertion_end: usize = 0,
};
const Fragment = struct { start: usize, end: usize };
const Nfa = struct { states: []const State, start: usize, accept: usize };
const ParseError = error{ InvalidPattern, OutOfMemory };

const Parser = struct {
    allocator: Allocator,
    pattern: []const u8,
    pos: usize = 0,
    states: std.ArrayList(State) = .empty,
    capture_count: usize = 0,
    names: [max_captures + 1]?[]const u8 = @splat(null),

    fn state(self: *Parser, value: State) ParseError!usize {
        const index = self.states.items.len;
        try self.states.append(self.allocator, value);
        return index;
    }

    fn epsilon(self: *Parser) ParseError!Fragment {
        const index = try self.state(.{ .kind = .epsilon });
        return .{ .start = index, .end = index };
    }

    fn join(self: *Parser, left: Fragment, right: Fragment) Fragment {
        self.states.items[left.end].out1 = right.start;
        return .{ .start = left.start, .end = right.end };
    }

    fn compile(self: *Parser) ParseError!Nfa {
        const fragment = try self.alternation();
        if (self.pos != self.pattern.len) return error.InvalidPattern;
        const accept = try self.state(.{ .kind = .accept });
        self.states.items[fragment.end].out1 = accept;
        return .{ .states = self.states.items, .start = fragment.start, .accept = accept };
    }

    fn alternation(self: *Parser) ParseError!Fragment {
        var left = try self.sequence();
        while (self.peek() == '|') {
            self.pos += 1;
            const right = try self.sequence();
            const split = try self.state(.{ .kind = .epsilon, .out1 = left.start, .out2 = right.start });
            const end = try self.state(.{ .kind = .epsilon });
            self.states.items[left.end].out1 = end;
            self.states.items[right.end].out1 = end;
            left = .{ .start = split, .end = end };
        }
        return left;
    }

    fn sequence(self: *Parser) ParseError!Fragment {
        var result: ?Fragment = null;
        while (self.peek()) |c| {
            if (c == ')' or c == '|') break;
            const part = try self.quantified();
            result = if (result) |left| self.join(left, part) else part;
        }
        return result orelse try self.epsilon();
    }

    fn quantified(self: *Parser) ParseError!Fragment {
        const first_state = self.states.items.len;
        var part = try self.atom();
        const last_state = self.states.items.len;
        if (self.peek()) |c| {
            if (c == '*') {
                self.pos += 1;
                part = try self.star(part);
            } else if (c == '+') {
                self.pos += 1;
                part = try self.plus(part);
            } else if (c == '?') {
                self.pos += 1;
                part = try self.optional(part);
            } else if (c == '{') {
                if (self.counted()) |bounds| {
                    part = try self.repeat(part, first_state, last_state, bounds.min, bounds.max);
                }
            }
        }
        if (self.peek()) |c| {
            if (c == '*' or c == '+' or c == '?') return error.InvalidPattern;
        }
        return part;
    }

    /// The largest count `{n,m}` accepts, which bounds how many copies of
    /// the repeated atom the NFA holds.
    const max_repeat = 1000;

    /// Parse `{n}`, `{n,}`, `{,m}` or `{n,m}` at `pos`, consuming it.
    /// Anything else (`{`, `{a}`) is left alone, to be matched literally as
    /// Ruby does.
    fn counted(self: *Parser) ?struct { min: usize, max: ?usize } {
        const rest = self.pattern[self.pos..];
        const close = std.mem.indexOfScalar(u8, rest, '}') orelse return null;
        const body = rest[1..close];
        const comma = std.mem.indexOfScalar(u8, body, ',');
        const min_text = if (comma) |i| body[0..i] else body;
        const max_text: ?[]const u8 = if (comma) |i| body[i + 1 ..] else null;
        if (min_text.len == 0 and (max_text == null or max_text.?.len == 0)) return null;
        const min = if (min_text.len == 0) 0 else std.fmt.parseUnsigned(usize, min_text, 10) catch return null;
        const max: ?usize = if (max_text) |text|
            (if (text.len == 0) null else std.fmt.parseUnsigned(usize, text, 10) catch return null)
        else
            min;
        if (min > max_repeat or (max != null and (max.? < min or max.? > max_repeat))) return null;
        self.pos += close + 1;
        return .{ .min = min, .max = max };
    }

    fn star(self: *Parser, part: Fragment) ParseError!Fragment {
        const split = try self.state(.{ .kind = .epsilon, .out1 = part.start });
        const end = try self.state(.{ .kind = .epsilon });
        self.states.items[split].out2 = end;
        self.states.items[part.end].out1 = split;
        return .{ .start = split, .end = end };
    }

    fn plus(self: *Parser, part: Fragment) ParseError!Fragment {
        const split = try self.state(.{ .kind = .epsilon, .out1 = part.start });
        const end = try self.state(.{ .kind = .epsilon });
        self.states.items[split].out2 = end;
        self.states.items[part.end].out1 = split;
        return .{ .start = part.start, .end = end };
    }

    fn optional(self: *Parser, part: Fragment) ParseError!Fragment {
        const split = try self.state(.{ .kind = .epsilon, .out1 = part.start });
        const end = try self.state(.{ .kind = .epsilon });
        self.states.items[split].out2 = end;
        self.states.items[part.end].out1 = end;
        return .{ .start = split, .end = end };
    }

    /// A fresh copy of the fragment built from states `first..last`, with
    /// its internal links moved to the copy. An atom's states are contiguous
    /// and link only among themselves, so a shifted copy is self-contained.
    fn clone(self: *Parser, part: Fragment, first: usize, last: usize) ParseError!Fragment {
        const offset = self.states.items.len - first;
        for (first..last) |i| {
            var copy = self.states.items[i];
            inline for (.{ "out1", "out2" }) |field| {
                if (@field(copy, field)) |target| {
                    if (target >= first and target < last) @field(copy, field) = target + offset;
                }
            }
            if (copy.kind == .lookahead or copy.kind == .lookbehind) {
                copy.assertion_start += offset;
                copy.assertion_end += offset;
            }
            try self.states.append(self.allocator, copy);
        }
        return .{ .start = part.start + offset, .end = part.end + offset };
    }

    /// `part{min,max}`: `min` required copies, then `max - min` optional
    /// ones, or a `*` loop when unbounded.
    fn repeat(self: *Parser, part: Fragment, first: usize, last: usize, min: usize, max: ?usize) ParseError!Fragment {
        var result: ?Fragment = null;
        var used_original = false;
        var copies: usize = 0;
        const total = max orelse min + 1;
        while (copies < total) : (copies += 1) {
            var copy = if (used_original) try self.clone(part, first, last) else part;
            used_original = true;
            if (copies >= min) copy = if (max == null) try self.star(copy) else try self.optional(copy);
            result = if (result) |left| self.join(left, copy) else copy;
        }
        return result orelse try self.epsilon();
    }

    fn atom(self: *Parser) ParseError!Fragment {
        const c = self.peek() orelse return error.InvalidPattern;
        self.pos += 1;
        if (c == '(') {
            var capture = true;
            var assertion: ?Kind = null;
            var name: ?[]const u8 = null;
            if (self.peek() == '?') {
                self.pos += 1;
                if (self.peek() == ':') {
                    self.pos += 1;
                    capture = false;
                } else if (self.peek() == '=') {
                    self.pos += 1;
                    assertion = .lookahead;
                    capture = false;
                } else if (self.peek() == '<') {
                    self.pos += 1;
                    if (self.peek() == '=') {
                        self.pos += 1;
                        assertion = .lookbehind;
                        capture = false;
                    } else {
                        const name_start = self.pos;
                        while (self.peek()) |ch| {
                            if (ch == '>') break;
                            self.pos += 1;
                        }
                        if (self.peek() != '>' or self.pos == name_start) return error.InvalidPattern;
                        name = self.pattern[name_start..self.pos];
                        self.pos += 1;
                    }
                } else return error.InvalidPattern;
            }
            var slot: usize = 0;
            if (capture) {
                if (self.capture_count == max_captures) return error.InvalidPattern;
                self.capture_count += 1;
                slot = self.capture_count;
                self.names[slot] = name;
            }
            const part = try self.alternation();
            if (self.peek() != ')') return error.InvalidPattern;
            self.pos += 1;
            if (assertion) |kind| {
                const accept = try self.state(.{ .kind = .accept });
                self.states.items[part.end].out1 = accept;
                const start = try self.state(.{ .kind = kind, .assertion_start = part.start, .assertion_end = accept });
                const end = try self.state(.{ .kind = .epsilon });
                self.states.items[start].out1 = end;
                return .{ .start = start, .end = end };
            }
            if (!capture) return part;
            const start = try self.state(.{ .kind = .capture_start, .slot = slot, .out1 = part.start });
            const end = try self.state(.{ .kind = .capture_end, .slot = slot });
            self.states.items[part.end].out1 = end;
            return .{ .start = start, .end = end };
        }
        if (c == ')' or c == '*' or c == '+' or c == '?') return error.InvalidPattern;
        var value: State = .{ .kind = .literal, .byte = c };
        switch (c) {
            '.' => value.kind = .any,
            '^' => value.kind = .begin,
            '$' => value.kind = .end,
            '[' => value = try self.characterClass(),
            '\\' => {
                const escaped = self.peek() orelse return error.InvalidPattern;
                self.pos += 1;
                if (shorthand(escaped)) |class| {
                    value = class;
                } else if (escaped == 'p' or escaped == 'P') {
                    if (self.peek() != '{') return error.InvalidPattern;
                    self.pos += 1;
                    const name_start = self.pos;
                    while (self.peek()) |ch| {
                        if (ch == '}') break;
                        self.pos += 1;
                    }
                    if (self.peek() != '}') return error.InvalidPattern;
                    var name = self.pattern[name_start..self.pos];
                    self.pos += 1;
                    var negate = escaped == 'P';
                    if (name.len > 0 and name[0] == '^') {
                        negate = !negate;
                        name = name[1..];
                    }
                    // A script property (`\p{Han}`) this engine has no tables for
                    // stands for the bytes of multibyte characters.
                    var set = namedClass(name) orelse blk: {
                        var high: std.StaticBitSet(256) = .initEmpty();
                        high.setRangeValue(.{ .start = 128, .end = 256 }, true);
                        break :blk high;
                    };
                    if (negate) set.toggleAll();
                    value = .{ .kind = .class, .bytes = set };
                } else if (escaped == 'A') {
                    value.kind = .begin;
                } else if (escaped == 'z') {
                    value.kind = .end;
                } else if (escaped == 'Z') {
                    value.kind = .end_before_newline;
                } else if (escaped == 'b') {
                    value.kind = .word_boundary;
                } else if (escaped == 'B') {
                    value.kind = .non_word_boundary;
                } else if (escaped >= '1' and escaped <= '9') {
                    const slot = escaped - '0';
                    if (slot > self.capture_count) return error.InvalidPattern;
                    value = .{ .kind = .backref, .slot = slot };
                } else if (escaped == 'k' and self.peek() == '<') {
                    self.pos += 1;
                    const start_name = self.pos;
                    while (self.peek()) |ch| {
                        if (ch == '>') break;
                        self.pos += 1;
                    }
                    if (self.peek() != '>' or self.pos == start_name) return error.InvalidPattern;
                    const name = self.pattern[start_name..self.pos];
                    self.pos += 1;
                    var slot: usize = 1;
                    while (slot <= self.capture_count) : (slot += 1) {
                        if (self.names[slot]) |candidate| {
                            if (std.mem.eql(u8, candidate, name)) break;
                        }
                    }
                    if (slot > self.capture_count) return error.InvalidPattern;
                    value = .{ .kind = .backref, .slot = slot };
                } else value.byte = escaped;
            },
            else => {},
        }
        const start = try self.state(value);
        const end = try self.state(.{ .kind = .epsilon });
        self.states.items[start].out1 = end;
        return .{ .start = start, .end = end };
    }

    fn characterClass(self: *Parser) ParseError!State {
        var value: State = .{ .kind = .class };
        const negated = self.peek() == '^';
        if (negated) self.pos += 1;
        var count: usize = 0;
        while (self.peek()) |c| {
            if (c == ']' and count > 0) {
                self.pos += 1;
                if (negated) {
                    value.bytes.toggleAll();
                }
                return value;
            }
            self.pos += 1;
            var first = c;
            if (c == '[' and self.peek() == ':') {
                const close = std.mem.indexOfPos(u8, self.pattern, self.pos + 1, ":]");
                if (close) |end| {
                    var name = self.pattern[self.pos + 1 .. end];
                    var negate = false;
                    if (name.len > 0 and name[0] == '^') {
                        negate = true;
                        name = name[1..];
                    }
                    var set = namedClass(name) orelse return error.InvalidPattern;
                    if (negate) set.toggleAll();
                    value.bytes.setUnion(set);
                    self.pos = end + 2;
                    // A class can't start a range: `[[:alpha:]-z]`.
                    if (self.peek() == '-' and self.pos + 1 < self.pattern.len and self.pattern[self.pos + 1] != ']') return error.InvalidPattern;
                    count += 1;
                    continue;
                }
            }
            if (c == '\\') {
                first = self.peek() orelse return error.InvalidPattern;
                self.pos += 1;
                if (shorthand(first)) |class| {
                    value.bytes.setUnion(class.bytes);
                    count += 1;
                    continue;
                }
            }
            if (self.peek() == '-' and self.pos + 1 < self.pattern.len and self.pattern[self.pos + 1] != ']') {
                self.pos += 1;
                var last = self.peek().?;
                self.pos += 1;
                if (last == '\\') {
                    last = self.peek() orelse return error.InvalidPattern;
                    self.pos += 1;
                }
                if (last < first) return error.InvalidPattern;
                value.bytes.setRangeValue(.{ .start = first, .end = @as(usize, last) + 1 }, true);
            } else value.bytes.set(first);
            count += 1;
        }
        return error.InvalidPattern;
    }

    fn peek(self: *Parser) ?u8 {
        return if (self.pos < self.pattern.len) self.pattern[self.pos] else null;
    }
};

const shorthand_letters = "dDwWsShH";
/// The byte sets of `\d`, `\D`, `\w`, ... in `shorthand_letters` order,
/// computed once at compile time rather than on every match.
const shorthand_sets = blk: {
    @setEvalBranchQuota(100_000);
    var sets: [shorthand_letters.len]std.StaticBitSet(256) = undefined;
    for (shorthand_letters, &sets) |c, *set| {
        set.* = .initEmpty();
        for (0..256) |i| {
            const b: u8 = @intCast(i);
            const matches = switch (std.ascii.toLower(c)) {
                'd' => std.ascii.isDigit(b),
                'w' => std.ascii.isAlphanumeric(b) or b == '_',
                's' => std.ascii.isWhitespace(b),
                'h' => std.ascii.isHex(b),
                else => unreachable,
            };
            set.setValue(i, if (std.ascii.isUpper(c)) !matches else matches);
        }
    }
    break :blk sets;
};

fn shorthand(c: u8) ?State {
    const index = std.mem.indexOfScalar(u8, shorthand_letters, c) orelse return null;
    return .{ .kind = .class, .bytes = shorthand_sets[index] };
}

/// The bytes of a POSIX bracket class (`[:alpha:]`) or a Unicode property
/// (`\p{Alpha}`), by name; `null` for a name this engine doesn't know. Bytes
/// 128 and up (the pieces of multibyte characters) count as letters.
fn namedClass(raw: []const u8) ?std.StaticBitSet(256) {
    var buf: [16]u8 = undefined;
    var len: usize = 0;
    for (raw) |ch| {
        if (ch == ' ' or ch == '_' or ch == '-') continue;
        if (len == buf.len) return null;
        buf[len] = std.ascii.toLower(ch);
        len += 1;
    }
    const name = buf[0..len];
    const Named = enum { alnum, alpha, blank, cntrl, digit, graph, lower, print, punct, space, upper, xdigit, ascii, word, any };
    const table = [_]struct { []const u8, Named }{
        .{ "alnum", .alnum },     .{ "alpha", .alpha },   .{ "l", .alpha },        .{ "letter", .alpha },
        .{ "blank", .blank },     .{ "cntrl", .cntrl },   .{ "cc", .cntrl },       .{ "digit", .digit },
        .{ "nd", .digit },        .{ "graph", .graph },   .{ "lower", .lower },    .{ "ll", .lower },
        .{ "print", .print },     .{ "punct", .punct },   .{ "p", .punct },        .{ "space", .space },
        .{ "upper", .upper },     .{ "lu", .upper },      .{ "xdigit", .xdigit },  .{ "ascii", .ascii },
        .{ "word", .word },       .{ "any", .any },
    };
    var kind: ?Named = null;
    for (table) |entry| {
        if (std.mem.eql(u8, entry[0], name)) kind = entry[1];
    }
    const chosen = kind orelse return null;
    var set: std.StaticBitSet(256) = .initEmpty();
    for (0..256) |i| {
        const b: u8 = @intCast(i);
        const high = b >= 128;
        const matches = switch (chosen) {
            .alnum => std.ascii.isAlphanumeric(b) or high,
            .alpha => std.ascii.isAlphabetic(b) or high,
            .blank => b == ' ' or b == '\t',
            .cntrl => std.ascii.isControl(b),
            .digit => std.ascii.isDigit(b),
            .graph => (std.ascii.isPrint(b) and b != ' ') or high,
            .lower => std.ascii.isLower(b),
            .print => std.ascii.isPrint(b) or high,
            .punct => std.ascii.isPrint(b) and !std.ascii.isAlphanumeric(b) and b != ' ',
            .space => std.ascii.isWhitespace(b),
            .upper => std.ascii.isUpper(b),
            .xdigit => std.ascii.isHex(b),
            .ascii => !high,
            .word => std.ascii.isAlphanumeric(b) or b == '_' or high,
            .any => true,
        };
        set.setValue(i, matches);
    }
    return set;
}

fn isWordByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

/// Whether a word character sits on exactly one side of `pos`.
fn atWordBoundary(input: []const u8, pos: usize) bool {
    const before = pos > 0 and isWordByte(input[pos - 1]);
    const after = pos < input.len and isWordByte(input[pos]);
    return before != after;
}

/// Try to match from state `index` at `pos`, updating `data` in place. On
/// success `data` holds the whole match; on failure it is left exactly as it
/// was, so a caller can try its next alternative without copying `data`
/// first. (Copying the ~1 KiB MatchData at every step used to dominate the
/// cost of a match.)
fn walk(states: []const State, index: usize, accept: usize, input: []const u8, pos: usize, data: *MatchData, visiting: []bool, budget: *usize, required_end: ?usize) bool {
    if (budget.* == 0) return false;
    budget.* -= 1;
    const key = index * (input.len + 1) + pos;
    if (visiting[key]) return false;
    visiting[key] = true;
    defer visiting[key] = false;
    if (index == accept) {
        if (required_end) |end| if (pos != end) return false;
        data.spans[0].?.end = pos;
        return true;
    }
    const state = &states[index];
    var next_pos = pos;
    switch (state.kind) {
        .epsilon => {
            if (state.out1) |out| {
                if (walk(states, out, accept, input, pos, data, visiting, budget, required_end)) return true;
            }
            if (state.out2) |out| return walk(states, out, accept, input, pos, data, visiting, budget, required_end);
            return false;
        },
        .begin => if (pos != 0) return false,
        .end => if (pos != input.len) return false,
        .end_before_newline => if (pos != input.len and !(pos + 1 == input.len and input[pos] == '\n')) return false,
        .word_boundary => if (!atWordBoundary(input, pos)) return false,
        .non_word_boundary => if (atWordBoundary(input, pos)) return false,
        .literal => {
            if (pos == input.len or input[pos] != state.byte) return false;
            next_pos += 1;
        },
        .any => {
            if (pos == input.len or input[pos] == '\n') return false;
            next_pos += 1;
        },
        .class => {
            if (pos == input.len or !state.bytes.isSet(input[pos])) return false;
            next_pos += 1;
        },
        .capture_start, .capture_end => {
            const saved = data.spans[state.slot];
            if (state.kind == .capture_start) {
                data.spans[state.slot] = .{ .start = pos, .end = pos };
            } else if (data.spans[state.slot]) |*span| span.end = pos;
            if (walk(states, state.out1 orelse return false, accept, input, pos, data, visiting, budget, required_end)) return true;
            data.spans[state.slot] = saved;
            return false;
        },
        .backref => {
            const span = data.spans[state.slot] orelse return false;
            const captured = input[span.start..span.end];
            if (!std.mem.startsWith(u8, input[pos..], captured)) return false;
            next_pos += captured.len;
        },
        .lookahead, .lookbehind => {
            // Rare enough that a full copy to restore from is fine.
            const saved = data.*;
            const found = if (state.kind == .lookahead)
                walk(states, state.assertion_start, state.assertion_end, input, pos, data, visiting, budget, null)
            else for (0..pos + 1) |start| {
                if (walk(states, state.assertion_start, state.assertion_end, input, start, data, visiting, budget, pos)) break true;
            } else false;
            if (!found) return false;
            data.spans[0] = saved.spans[0];
            if (walk(states, state.out1 orelse return false, accept, input, pos, data, visiting, budget, required_end)) return true;
            data.* = saved;
            return false;
        },
        .accept => return false,
    }
    return walk(states, state.out1 orelse return false, accept, input, next_pos, data, visiting, budget, required_end);
}

test "Thompson NFA quantifiers and alternation" {
    try std.testing.expectEqualStrings("aaab", Regexp.init("a*b").match("zaaab!").?);
    try std.testing.expect(Regexp.init("a|b").matches("a"));
    try std.testing.expect(Regexp.init("a|b").matches("b"));
    try std.testing.expectEqualStrings("abab", Regexp.init("(ab)+").match("zabab!").?);
    try std.testing.expectEqualStrings("ab", Regexp.init("ab?").match("ab").?);
    try std.testing.expectEqualStrings("a", Regexp.init("ab?").match("ac").?);
    try std.testing.expectEqualStrings("ac", Regexp.init("a(b|c)").match("ac").?);
    try std.testing.expect(!Regexp.init("a(b|c)").matches("ad"));
}

test "classes, escapes, anchors, and competing paths" {
    try std.testing.expectEqualStrings("hello", Regexp.init("h.llo").match("hello").?);
    try std.testing.expectEqualStrings("hello", Regexp.init("^h.*$").match("hello").?);
    try std.testing.expectEqualStrings("123", Regexp.init("[0-9]+").match("a123b").?);
    try std.testing.expectEqualStrings("abc", Regexp.init("[^0-9]+").match("abc1").?);
    try std.testing.expectEqualStrings("hello world", Regexp.init("(\\w+) (\\w+)").match("hello world!").?);
    try std.testing.expectEqualStrings("aaab", Regexp.init("a*ab").match("aaab").?);
    try std.testing.expectEqualStrings(".", Regexp.init("\\.").match("a.b").?);
    try std.testing.expect(!Regexp.init("^cat$").matches("a cat"));
    try std.testing.expect(!Regexp.init("cat").matches("dog"));
    try std.testing.expect(Regexp.init("").matches(""));
    try std.testing.expect(Regexp.init("a*").matches(""));
    try std.testing.expect(Regexp.init("(a|)*b").matches("b"));
}

test "invalid patterns fail without matching" {
    for ([_][]const u8{ "(", "[a-", "[z-a]", "*a", "a**", "a\\" }) |pattern| {
        try std.testing.expect(Regexp.init(pattern).match("anything") == null);
    }
}

test "captures, named groups, lookaround, and backreferences" {
    const words = Regexp.init("(?<first>\\w+) (\\w+)").matchData("hello world!").?;
    try std.testing.expectEqualStrings("hello", words.get(1).?);
    try std.testing.expectEqualStrings("world", words.get(2).?);
    try std.testing.expectEqualStrings("hello", words.named("first").?);
    try std.testing.expectEqual(@as(usize, 0), words.begin(0).?);
    try std.testing.expectEqual(@as(usize, 11), words.end(0).?);
    try std.testing.expectEqualStrings("foo", Regexp.init("foo(?=bar)").match("foobar").?);
    try std.testing.expectEqualStrings("bar", Regexp.init("(?<=foo)bar").match("foobar").?);
    try std.testing.expectEqualStrings("c", Regexp.init("(?<=a|ab)c").match("abc").?);
    try std.testing.expectEqualStrings("catcat", Regexp.init("(cat)\\1").match("catcat").?);
    try std.testing.expectEqualStrings("catcat", Regexp.init("(?<word>cat)\\k<word>").match("catcat").?);
    try std.testing.expect(Regexp.init("(?<=foo)bar").match("bar") == null);
}

test "a failed branch leaves no captures behind" {
    // `walk` updates captures in place, so every failure must undo them.
    try std.testing.expect(Regexp.init("(a)b|ac").matchData("ac").?.get(1) == null);
    try std.testing.expect(Regexp.init("(?=(a))ab|ac").matchData("ac").?.get(1) == null);
    try std.testing.expect(Regexp.init("(?<=(a))b|xc").matchData("xc").?.get(1) == null);
    const nested = Regexp.init("(a+)+b|(a)c").matchData("aac").?;
    try std.testing.expect(nested.get(1) == null);
    try std.testing.expectEqualStrings("a", nested.get(2).?);
    const mail = Regexp.init("(\\w+)@(\\w+)\\.com").matchData("mail me at bob@example.com").?;
    try std.testing.expectEqualStrings("bob", mail.get(1).?);
    try std.testing.expectEqualStrings("example", mail.get(2).?);
}

test "string anchors, word boundaries, and hex digits" {
    try std.testing.expect(Regexp.init("\\Aab\\z").matches("ab"));
    try std.testing.expect(!Regexp.init("\\Aab\\z").matches("xab"));
    try std.testing.expect(!Regexp.init("\\Aab\\z").matches("ab\n"));
    try std.testing.expect(Regexp.init("\\Aab\\Z").matches("ab\n"));
    try std.testing.expect(!Regexp.init("\\Aab\\Z").matches("ab\n\n"));
    try std.testing.expectEqualStrings("cat", Regexp.init("\\bcat\\b").match("a cat!").?);
    try std.testing.expect(!Regexp.init("\\bcat\\b").matches("concatenate"));
    try std.testing.expectEqualStrings("cat", Regexp.init("\\Bcat\\B").match("concatenate").?);
    try std.testing.expectEqualStrings("beef", Regexp.init("\\h+").match("xbeefy").?);
    try std.testing.expectEqualStrings("xy", Regexp.init("\\H+").match("xy12").?);
    // In a class, `\b` is not a boundary; `[\h-]` mixes a shorthand in.
    try std.testing.expectEqualStrings("ab-12", Regexp.init("[\\h-]+").match("ab-12z").?);
}

test "counted repetition" {
    try std.testing.expectEqualStrings("aaa", Regexp.init("a{3}").match("aaaa").?);
    try std.testing.expect(!Regexp.init("\\Aa{3}\\z").matches("aaaa"));
    try std.testing.expectEqualStrings("aaaa", Regexp.init("a{2,}").match("aaaa").?);
    try std.testing.expect(!Regexp.init("a{2,}").matches("a"));
    try std.testing.expectEqualStrings("aaa", Regexp.init("a{1,3}").match("aaaaa").?);
    try std.testing.expectEqualStrings("aa", Regexp.init("a{,2}").match("aaa").?);
    try std.testing.expectEqualStrings("b", Regexp.init("a{0}b").match("ab").?);
    try std.testing.expectEqualStrings("ababab", Regexp.init("(ab){2,3}").match("abababab").?);
    try std.testing.expectEqualStrings("ab", Regexp.init("(ab){2,3}").matchData("abababab").?.get(1).?);
    try std.testing.expectEqualStrings("foofoo", Regexp.init("(?:fo(?=o)o){2}").match("foofoo").?);
    const uuid = "\\A\\h{8}-\\h{4}-4\\h{3}-[89ab]\\h{3}-\\h{12}\\z";
    try std.testing.expect(Regexp.init(uuid).matches("fca3a6ec-d916-4b06-b6cd-0362ffe5cf11"));
    try std.testing.expect(!Regexp.init(uuid).matches("fca3a6ec-d916-5b06-b6cd-0362ffe5cf11"));
    // Not a valid count: matched literally, as in Ruby.
    try std.testing.expectEqualStrings("a{", Regexp.init("a{").match("a{").?);
    try std.testing.expectEqualStrings("a{x}", Regexp.init("a{x}").match("a{x}").?);
    try std.testing.expectEqualStrings("a{2,1}", Regexp.init("a{2,1}").match("a{2,1}").?);
}
