//! Regular expressions with ordered backtracking and capture positions.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Regexp = struct {
    pattern: []const u8,

    pub fn init(pattern: []const u8) Regexp {
        return .{ .pattern = pattern };
    }
    pub fn source(self: Regexp) []const u8 {
        return self.pattern;
    }

    pub fn match(self: Regexp, input: []const u8) ?[]const u8 {
        const data = self.matchData(input) orelse return null;
        return data.get(0);
    }

    pub fn matchData(self: Regexp, input: []const u8) ?MatchData {
        return self.matchFrom(input, 0);
    }

    pub fn matchFrom(self: Regexp, input: []const u8, offset: usize) ?MatchData {
        if (offset > input.len) return null;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var parser = Parser{ .allocator = allocator, .pattern = self.pattern };
        const nfa = parser.compile() catch return null;
        const visiting = allocator.alloc(bool, nfa.states.len * (input.len + 1)) catch return null;
        for (offset..input.len + 1) |start| {
            @memset(visiting, false);
            var data = MatchData{ .input = input, .count = parser.capture_count, .names = parser.names };
            data.spans[0] = .{ .start = start, .end = start };
            var budget: usize = 100_000;
            if (walk(nfa.states, nfa.start, nfa.accept, input, start, data, visiting, &budget, null)) |matched| {
                return matched.data;
            }
        }
        return null;
    }

    pub fn matches(self: Regexp, input: []const u8) bool {
        return self.match(input) != null;
    }
};

pub const Span = struct { start: usize, end: usize };
pub const max_captures = 32;
pub const MatchData = struct {
    input: []const u8,
    count: usize = 0,
    spans: [max_captures + 1]?Span = @splat(null),
    names: [max_captures + 1]?[]const u8 = @splat(null),

    pub fn get(self: MatchData, index: usize) ?[]const u8 {
        if (index > self.count) return null;
        const span = self.spans[index] orelse return null;
        return self.input[span.start..span.end];
    }
    pub fn named(self: MatchData, name: []const u8) ?[]const u8 {
        for (self.names[1 .. self.count + 1], 1..) |entry, i| {
            if (entry) |candidate| if (std.mem.eql(u8, candidate, name)) return self.get(i);
        }
        return null;
    }
    pub fn begin(self: MatchData, index: usize) ?usize {
        return if (index <= self.count and self.spans[index] != null) self.spans[index].?.start else null;
    }
    pub fn end(self: MatchData, index: usize) ?usize {
        return if (index <= self.count and self.spans[index] != null) self.spans[index].?.end else null;
    }
};

const Kind = enum { epsilon, literal, any, class, begin, end, accept, capture_start, capture_end, backref, lookahead, lookbehind };
const State = struct {
    kind: Kind,
    out1: ?usize = null,
    out2: ?usize = null,
    byte: u8 = 0,
    bytes: [256]bool = @splat(false),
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
        var part = try self.atom();
        if (self.peek()) |c| {
            if (c == '*' or c == '+' or c == '?') {
                self.pos += 1;
                const split = try self.state(.{ .kind = .epsilon, .out1 = part.start });
                const end = try self.state(.{ .kind = .epsilon });
                self.states.items[split].out2 = end;
                if (c == '*') {
                    self.states.items[part.end].out1 = split;
                    part = .{ .start = split, .end = end };
                } else if (c == '+') {
                    self.states.items[part.end].out1 = split;
                    part.end = end;
                } else {
                    self.states.items[part.end].out1 = end;
                    part = .{ .start = split, .end = end };
                }
            }
        }
        if (self.peek()) |c| {
            if (c == '*' or c == '+' or c == '?') return error.InvalidPattern;
        }
        return part;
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
                    for (&value.bytes) |*included| included.* = !included.*;
                }
                return value;
            }
            self.pos += 1;
            var first = c;
            if (c == '\\') {
                first = self.peek() orelse return error.InvalidPattern;
                self.pos += 1;
                if (shorthand(first)) |class| {
                    for (class.bytes, 0..) |included, i| {
                        if (included) value.bytes[i] = true;
                    }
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
                for (first..@as(usize, last) + 1) |i| value.bytes[i] = true;
            } else value.bytes[first] = true;
            count += 1;
        }
        return error.InvalidPattern;
    }

    fn peek(self: *Parser) ?u8 {
        return if (self.pos < self.pattern.len) self.pattern[self.pos] else null;
    }
};

fn shorthand(c: u8) ?State {
    if (c != 'd' and c != 'D' and c != 'w' and c != 'W' and c != 's' and c != 'S') return null;
    var value: State = .{ .kind = .class };
    for (0..256) |i| {
        const b: u8 = @intCast(i);
        const matches = switch (std.ascii.toLower(c)) {
            'd' => std.ascii.isDigit(b),
            'w' => std.ascii.isAlphanumeric(b) or b == '_',
            's' => std.ascii.isWhitespace(b),
            else => unreachable,
        };
        value.bytes[i] = if (std.ascii.isUpper(c)) !matches else matches;
    }
    return value;
}

const Result = struct { pos: usize, data: MatchData };

fn walk(states: []const State, index: usize, accept: usize, input: []const u8, pos: usize, original: MatchData, visiting: []bool, budget: *usize, required_end: ?usize) ?Result {
    if (budget.* == 0) return null;
    budget.* -= 1;
    const key = index * (input.len + 1) + pos;
    if (visiting[key]) return null;
    visiting[key] = true;
    defer visiting[key] = false;
    if (index == accept) {
        if (required_end) |end| if (pos != end) return null;
        var data = original;
        data.spans[0].?.end = pos;
        return .{ .pos = pos, .data = data };
    }
    const state = states[index];
    var data = original;
    var next_pos = pos;
    switch (state.kind) {
        .epsilon => {
            if (state.out1) |out| {
                if (walk(states, out, accept, input, pos, data, visiting, budget, required_end)) |result| return result;
            }
            if (state.out2) |out| return walk(states, out, accept, input, pos, data, visiting, budget, required_end);
            return null;
        },
        .begin => if (pos != 0) return null,
        .end => if (pos != input.len) return null,
        .literal => {
            if (pos == input.len or input[pos] != state.byte) return null;
            next_pos += 1;
        },
        .any => {
            if (pos == input.len or input[pos] == '\n') return null;
            next_pos += 1;
        },
        .class => {
            if (pos == input.len or !state.bytes[input[pos]]) return null;
            next_pos += 1;
        },
        .capture_start => data.spans[state.slot] = .{ .start = pos, .end = pos },
        .capture_end => {
            if (data.spans[state.slot]) |*span| span.end = pos;
        },
        .backref => {
            const span = data.spans[state.slot] orelse return null;
            const captured = input[span.start..span.end];
            if (!std.mem.startsWith(u8, input[pos..], captured)) return null;
            next_pos += captured.len;
        },
        .lookahead => {
            const result = walk(states, state.assertion_start, state.assertion_end, input, pos, data, visiting, budget, null) orelse return null;
            data = result.data;
            data.spans[0] = original.spans[0];
        },
        .lookbehind => {
            var found: ?Result = null;
            for (0..pos + 1) |start| {
                if (walk(states, state.assertion_start, state.assertion_end, input, start, data, visiting, budget, pos)) |result| {
                    found = result;
                    break;
                }
            }
            data = (found orelse return null).data;
            data.spans[0] = original.spans[0];
        },
        .accept => return null,
    }
    return walk(states, state.out1 orelse return null, accept, input, next_pos, data, visiting, budget, required_end);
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
