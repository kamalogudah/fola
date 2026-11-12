//! Parser for the type-expression part of Fola annotations.
//! The source grammar around declarations is specified in docs/type-system.md;
//! Prism cannot parse those declarations until a Fola syntax layer is added.
const std = @import("std");
const ast = @import("ast");

pub const Error = error{ InvalidType, OutOfMemory };

/// Parse one complete type expression. The returned tree uses `allocator`;
/// callers normally pass the compilation unit's AST arena allocator. Names
/// borrow from `source`, which must outlive the resulting AST.
pub fn parse(allocator: std.mem.Allocator, source: []const u8) Error!*ast.TypeExpr {
    var parser = Parser{ .allocator = allocator, .source = source };
    const result = try parser.unionType();
    parser.skipSpace();
    if (parser.pos != source.len) return error.InvalidType;
    return result;
}

const Parser = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    pos: usize = 0,

    fn skipSpace(self: *Parser) void {
        while (self.pos < self.source.len and (self.source[self.pos] == ' ' or self.source[self.pos] == '\t')) self.pos += 1;
    }

    fn take(self: *Parser, c: u8) bool {
        self.skipSpace();
        if (self.pos >= self.source.len or self.source[self.pos] != c) return false;
        self.pos += 1;
        return true;
    }

    fn node(self: *Parser, value: ast.TypeExpr) Error!*ast.TypeExpr {
        const out = try self.allocator.create(ast.TypeExpr);
        out.* = value;
        return out;
    }

    fn unionType(self: *Parser) Error!*ast.TypeExpr {
        const first = try self.primary();
        if (!self.take('|')) return first;
        var members: std.ArrayList(*ast.TypeExpr) = .empty;
        defer members.deinit(self.allocator);
        try members.append(self.allocator, first);
        while (true) {
            try members.append(self.allocator, try self.primary());
            if (!self.take('|')) break;
        }
        return self.node(.{ .union_type = try members.toOwnedSlice(self.allocator) });
    }

    fn primary(self: *Parser) Error!*ast.TypeExpr {
        if (self.take('(')) {
            const inner = try self.unionType();
            if (!self.take(')')) return error.InvalidType;
            return inner;
        }

        self.skipSpace();
        const start = self.pos;
        try self.segment();
        while (std.mem.startsWith(u8, self.source[self.pos..], "::")) {
            self.pos += 2;
            try self.segment();
        }
        const name = self.source[start..self.pos];

        var arguments: []const *ast.TypeExpr = &.{};
        if (self.take('[')) {
            var args: std.ArrayList(*ast.TypeExpr) = .empty;
            defer args.deinit(self.allocator);
            try args.append(self.allocator, try self.unionType());
            while (self.take(',')) try args.append(self.allocator, try self.unionType());
            if (!self.take(']')) return error.InvalidType;
            arguments = try args.toOwnedSlice(self.allocator);
        }
        return self.node(.{ .named = .{ .name = name, .arguments = arguments } });
    }

    fn segment(self: *Parser) Error!void {
        if (self.pos >= self.source.len or !isUpper(self.source[self.pos])) return error.InvalidType;
        self.pos += 1;
        while (self.pos < self.source.len and isIdent(self.source[self.pos])) self.pos += 1;
    }
};

fn isUpper(c: u8) bool {
    return c >= 'A' and c <= 'Z';
}

fn isIdent(c: u8) bool {
    return isUpper(c) or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_';
}

test "type syntax: named, qualified, generic, union and nilable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = try parse(arena.allocator(), "Array[User::Account | Nil] | String");
    try std.testing.expectEqual(@as(usize, 2), t.union_type.len);
    const array = t.union_type[0].named;
    try std.testing.expectEqualStrings("Array", array.name);
    try std.testing.expectEqual(@as(usize, 1), array.arguments.len);
    try std.testing.expectEqualStrings("User::Account", array.arguments[0].union_type[0].named.name);
    try std.testing.expectEqualStrings("Nil", array.arguments[0].union_type[1].named.name);
    try std.testing.expectEqualStrings("String", t.union_type[1].named.name);
    const nested = try parse(arena.allocator(), "Hash[String, Array[(Integer | Nil)]]");
    try std.testing.expectEqual(@as(usize, 2), nested.named.arguments.len);
    try std.testing.expectEqual(@as(usize, 2), nested.named.arguments[1].named.arguments[0].union_type.len);
}

test "type syntax rejects incomplete and expression-like forms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "", "array", "Array[]", "Array[String,]", "Integer |", "| Nil", "Array[String", "Integer + String", "User::", "(String | Nil" }) |source| {
        try std.testing.expectError(error.InvalidType, parse(arena.allocator(), source));
    }
}
