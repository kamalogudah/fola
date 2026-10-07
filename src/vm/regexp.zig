//! Thompson NFA regular expressions. Groups are structural; capture data is
//! reserved for the separate MatchData implementation.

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
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var parser = Parser{ .allocator = allocator, .pattern = self.pattern };
        const nfa = parser.compile() catch return null;
        const current = allocator.alloc(bool, nfa.states.len) catch return null;
        const next = allocator.alloc(bool, nfa.states.len) catch return null;
        const visited = allocator.alloc(bool, nfa.states.len) catch return null;

        for (0..input.len + 1) |start| {
            @memset(current, false);
            @memset(visited, false);
            addState(nfa.states, current, visited, nfa.start, start, input.len);
            var best: ?usize = null;
            var pos = start;
            while (true) {
                if (current[nfa.accept]) best = pos;
                if (pos == input.len) break;
                @memset(next, false);
                @memset(visited, false);
                for (nfa.states, 0..) |state, index| {
                    if (!current[index]) continue;
                    const matched = switch (state.kind) {
                        .literal => state.byte == input[pos],
                        .any => input[pos] != '\n',
                        .class => state.bytes[input[pos]],
                        else => false,
                    };
                    if (matched) addState(nfa.states, next, visited, state.out1.?, pos + 1, input.len);
                }
                @memcpy(current, next);
                pos += 1;
                if (std.mem.indexOfScalar(bool, current, true) == null) break;
            }
            if (best) |end| return input[start..end];
        }
        return null;
    }

    pub fn matches(self: Regexp, input: []const u8) bool {
        return self.match(input) != null;
    }
};

const Kind = enum { epsilon, literal, any, class, begin, end, accept };
const State = struct {
    kind: Kind,
    out1: ?usize = null,
    out2: ?usize = null,
    byte: u8 = 0,
    bytes: [256]bool = @splat(false),
};
const Fragment = struct { start: usize, end: usize };
const Nfa = struct { states: []const State, start: usize, accept: usize };
const ParseError = error{ InvalidPattern, OutOfMemory };

const Parser = struct {
    allocator: Allocator,
    pattern: []const u8,
    pos: usize = 0,
    states: std.ArrayList(State) = .empty,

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
            const part = try self.alternation();
            if (self.peek() != ')') return error.InvalidPattern;
            self.pos += 1;
            return part;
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
                if (shorthand(escaped)) |class| value = class else value.byte = escaped;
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

fn addState(states: []const State, active: []bool, visited: []bool, index: usize, pos: usize, len: usize) void {
    if (visited[index]) return;
    visited[index] = true;
    const state = states[index];
    switch (state.kind) {
        .epsilon => {
            if (state.out1) |out| addState(states, active, visited, out, pos, len);
            if (state.out2) |out| addState(states, active, visited, out, pos, len);
        },
        .begin => {
            if (pos == 0) addState(states, active, visited, state.out1.?, pos, len);
        },
        .end => {
            if (pos == len) addState(states, active, visited, state.out1.?, pos, len);
        },
        else => active[index] = true,
    }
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
