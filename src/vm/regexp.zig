//! Basic regular expressions. Supports literals, '.', '^', '$', character
//! classes, and the quantifiers '*', '+', and '?'.

const std = @import("std");

pub const Regexp = struct {
    pattern: []const u8,

    pub fn init(pattern: []const u8) Regexp { return .{ .pattern = pattern }; }
    pub fn source(self: Regexp) []const u8 { return self.pattern; }
    pub fn match(self: Regexp, input: []const u8) ?[]const u8 {
        var start: usize = 0;
        const anchored = self.pattern.len > 0 and self.pattern[0] == '^';
        if (anchored) start = 0;
        while (start <= input.len) : (start += 1) {
            if (anchored and start != 0) break;
            if (matchAt(self.pattern, input, start)) |end| return input[start..end];
        }
        return null;
    }
    pub fn matches(self: Regexp, input: []const u8) bool { return self.match(input) != null; }
};

fn atom(pattern: []const u8, pi: *usize, c: u8) bool {
    if (pi.* >= pattern.len) return false;
    const p = pattern[pi.*];
    if (p == '.') { pi.* += 1; return true; }
    if (p == '[') {
        pi.* += 1;
        var ok = false;
        while (pi.* < pattern.len and pattern[pi.*] != ']') : (pi.* += 1) { if (pattern[pi.*] == c) ok = true; }
        if (pi.* < pattern.len) pi.* += 1;
        return ok;
    }
    if (p == '\\' and pi.* + 1 < pattern.len) pi.* += 1;
    const result = pattern[pi.*] == c;
    pi.* += 1;
    return result;
}

fn matchAt(pattern: []const u8, input: []const u8, start: usize) ?usize {
    var pi: usize = if (pattern.len > 0 and pattern[0] == '^') 1 else 0;
    var si = start;
    while (pi < pattern.len) {
        if (pattern[pi] == '$' and pi + 1 == pattern.len) return if (si == input.len) si else null;
        const before = pi;
        const is_atom = pattern[pi] != '*' and pattern[pi] != '+' and pattern[pi] != '?';
        if (!is_atom) return null;
        const min: usize = if (pi + 1 < pattern.len and pattern[pi + 1] == '+') 1 else if (pi + 1 < pattern.len and pattern[pi + 1] == '?') 0 else 1;
        const repeated = pi + 1 < pattern.len and (pattern[pi + 1] == '*' or pattern[pi + 1] == '+' or pattern[pi + 1] == '?');
        var count: usize = 0;
        while (si < input.len) {
            var probe = before;
            if (!atom(pattern, &probe, input[si])) break;
            si += 1; count += 1; pi = probe;
            if (!repeated or (pi < pattern.len and pattern[pi] == '?')) break;
        }
        if (count < min) return null;
        if (repeated and pi < pattern.len) pi += 1;
    }
    return si;
}

test "basic regexp matching" {
    try std.testing.expect(Regexp.init("h.llo").matches("hello"));
    try std.testing.expectEqualStrings("hello", Regexp.init("^h.*$").match("hello").?);
    try std.testing.expect(!Regexp.init("cat").matches("dog"));
}
