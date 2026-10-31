//! Stable numeric version constraints. Comma-separated predicates are ANDed.
const std = @import("std");
const Version = std.SemanticVersion;

pub fn parse(text: []const u8) !Version {
    var parts = std.mem.splitScalar(u8, text, '.');
    var nums = [_]usize{ 0, 0, 0 };
    var count: usize = 0;
    while (parts.next()) |part| {
        if (count == 3 or part.len == 0 or (part.len > 1 and part[0] == '0')) return error.InvalidVersionConstraint;
        for (part) |c| if (!std.ascii.isDigit(c)) return error.InvalidVersionConstraint;
        nums[count] = std.fmt.parseInt(u32, part, 10) catch return error.InvalidVersionConstraint;
        count += 1;
    }
    return .{ .major = nums[0], .minor = nums[1], .patch = nums[2] };
}

pub fn matches(constraint: []const u8, version: []const u8) !bool {
    const actual = try parse(version);
    var predicates = std.mem.splitScalar(u8, constraint, ',');
    var result = true;
    while (predicates.next()) |raw| {
        const text = std.mem.trim(u8, raw, " \t\r\n");
        if (std.mem.eql(u8, text, "*")) continue;
        var op: []const u8 = "=";
        var number = text;
        for ([_][]const u8{ "~>", ">=", "<=", "=", ">", "<" }) |prefix| {
            if (std.mem.startsWith(u8, text, prefix)) {
                op = prefix;
                number = std.mem.trim(u8, text[prefix.len..], " \t");
                break;
            }
        }
        const wanted = try parse(number);
        const order = actual.order(wanted);
        const ok = if (std.mem.eql(u8, op, "~>")) blk: {
            break :blk order != .lt and actual.major == wanted.major and
                (std.mem.count(u8, number, ".") != 2 or actual.minor == wanted.minor);
        } else if (std.mem.eql(u8, op, ">=")) order != .lt else if (std.mem.eql(u8, op, "<=")) order != .gt else if (std.mem.eql(u8, op, ">")) order == .gt else if (std.mem.eql(u8, op, "<")) order == .lt else order == .eq;
        result = result and ok;
    }
    return result;
}

test "constraints validate every predicate and pessimistic precision" {
    try std.testing.expect(try matches("~> 1.0", "1.9.4"));
    try std.testing.expect(!try matches("~> 1.0", "2.0.0"));
    try std.testing.expect(try matches("~> 1.2.3", "1.2.9"));
    try std.testing.expect(!try matches("~> 1.2.3", "1.3.0"));
    try std.testing.expect(try matches(">= 2.0, < 3", "2.10.0"));
    try std.testing.expect(!try matches("> 2.0, <= 3", "2.0.0"));
    try std.testing.expect(try matches("= 2.0", "2.0.0"));
    for ([_][]const u8{ "", "01.0", "1..2", "^1", "1.2.3.4", "1.0-beta", ">=", "*,", "< 0, nonsense" }) |bad| {
        try std.testing.expectError(error.InvalidVersionConstraint, matches(bad, "1.0.0"));
    }
}
