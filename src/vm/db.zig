//! The SQL side of `Fola::DB` (`require 'fola/db'`): naming conventions
//! (a model class's table name), identifier quoting, rewriting named bind
//! parameters into positional ones, and assembling a relation's `SELECT`.
//!
//! Values never go into the SQL text: every condition here carries `?`
//! placeholders, and `eval.zig` binds the values alongside, in order.
//! Only identifiers (quoted with `quoteIdent`), validated integers
//! (`LIMIT`/`OFFSET`), and the raw SQL fragments a program writes itself
//! (`where("age > ?", 18)`, `order("name DESC")`) end up in the statement.
//!
//! Everything here is pure and unit-tested below; `eval.zig` builds the
//! `Fola::DB::Model` and `Fola::DB::Relation` behavior on top of it.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// `"BlogPost"` → `"blog_post"`, `"HTTPRequest"` → `"http_request"`.
pub fn snakeCase(allocator: Allocator, name: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (name, 0..) |c, i| {
        if (std.ascii.isUpper(c)) {
            const prev_lower = i > 0 and (std.ascii.isLower(name[i - 1]) or std.ascii.isDigit(name[i - 1]));
            const next_lower = i + 1 < name.len and std.ascii.isLower(name[i + 1]);
            const prev_upper = i > 0 and std.ascii.isUpper(name[i - 1]);
            if (i > 0 and (prev_lower or (prev_upper and next_lower))) try out.append(allocator, '_');
            try out.append(allocator, std.ascii.toLower(c));
        } else try out.append(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}

const irregular_plurals = [_][2][]const u8{
    .{ "person", "people" },
    .{ "man", "men" },
    .{ "woman", "women" },
    .{ "child", "children" },
    .{ "mouse", "mice" },
    .{ "goose", "geese" },
    .{ "foot", "feet" },
    .{ "tooth", "teeth" },
    .{ "ox", "oxen" },
};

const uncountable = [_][]const u8{ "equipment", "information", "rice", "money", "species", "series", "fish", "sheep", "deer", "news", "data" };

/// The English plural of a lowercase word, following the common rules
/// (and a few irregular and uncountable words).
pub fn pluralize(allocator: Allocator, word: []const u8) Allocator.Error![]u8 {
    for (uncountable) |w| if (std.mem.eql(u8, word, w)) return allocator.dupe(u8, word);
    for (irregular_plurals) |pair| {
        if (std.mem.endsWith(u8, word, pair[0])) {
            const stem = word[0 .. word.len - pair[0].len];
            // Only a whole word or the last part of a snake_case name.
            if (stem.len == 0 or stem[stem.len - 1] == '_') return std.mem.concat(allocator, u8, &.{ stem, pair[1] });
        }
    }
    if (word.len == 0) return allocator.dupe(u8, word);
    const last = word[word.len - 1];
    const before: u8 = if (word.len >= 2) word[word.len - 2] else 0;
    if (last == 'y' and before != 0 and !isVowel(before)) return std.mem.concat(allocator, u8, &.{ word[0 .. word.len - 1], "ies" });
    if (std.mem.endsWith(u8, word, "fe")) return std.mem.concat(allocator, u8, &.{ word[0 .. word.len - 2], "ves" });
    if (last == 'f' and before != 'f') return std.mem.concat(allocator, u8, &.{ word[0 .. word.len - 1], "ves" });
    if (last == 's' or last == 'x' or last == 'z' or std.mem.endsWith(u8, word, "ch") or std.mem.endsWith(u8, word, "sh"))
        return std.mem.concat(allocator, u8, &.{ word, "es" });
    return std.mem.concat(allocator, u8, &.{ word, "s" });
}

fn isVowel(c: u8) bool {
    return std.mem.indexOfScalar(u8, "aeiou", c) != null;
}

/// The table a model class maps to by default: its name without any
/// namespace, snake_cased and pluralized (`Admin::BlogPost` → `blog_posts`).
pub fn tableName(allocator: Allocator, class_name: []const u8) Allocator.Error![]u8 {
    const base = if (std.mem.lastIndexOf(u8, class_name, "::")) |i| class_name[i + 2 ..] else class_name;
    const snake = try snakeCase(allocator, base);
    defer allocator.free(snake);
    return pluralize(allocator, snake);
}

/// `name` as an SQL identifier: `"name"`, with any `"` doubled.
pub fn quoteIdent(allocator: Allocator, name: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendIdent(&out, allocator, name);
    return out.toOwnedSlice(allocator);
}

fn appendIdent(out: *std.ArrayList(u8), allocator: Allocator, name: []const u8) Allocator.Error!void {
    try out.append(allocator, '"');
    for (name) |c| {
        if (c == '"') try out.append(allocator, '"');
        try out.append(allocator, c);
    }
    try out.append(allocator, '"');
}

/// A scan of an SQL fragment that skips string literals and quoted
/// identifiers, so placeholders inside them aren't counted or rewritten.
const Scanner = struct {
    sql: []const u8,
    i: usize = 0,

    /// Advance past one quoted section starting at `i`, if there is one.
    fn skipQuoted(self: *Scanner) bool {
        const c = self.sql[self.i];
        const close: u8 = switch (c) {
            '\'', '"', '`' => c,
            '[' => ']',
            else => return false,
        };
        self.i += 1;
        while (self.i < self.sql.len) : (self.i += 1) {
            if (self.sql[self.i] != close) continue;
            // A doubled quote is an escaped one.
            if (close != ']' and self.i + 1 < self.sql.len and self.sql[self.i + 1] == close) {
                self.i += 1;
                continue;
            }
            self.i += 1;
            return true;
        }
        return true;
    }
};

/// How many `?` placeholders `sql` holds outside quotes.
pub fn countPlaceholders(sql: []const u8) usize {
    var s: Scanner = .{ .sql = sql };
    var count: usize = 0;
    while (s.i < sql.len) {
        if (s.skipQuoted()) continue;
        if (sql[s.i] == '?') count += 1;
        s.i += 1;
    }
    return count;
}

/// `sql` with its `i`th `?` (outside quotes) repeated `counts[i]` times,
/// comma-separated, so `where("id IN (?)", [1, 2])` binds each element;
/// a count of 0 becomes `NULL`, which matches nothing. `counts` has one
/// entry per placeholder.
pub fn expandPlaceholders(allocator: Allocator, sql: []const u8, counts: []const usize) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var s: Scanner = .{ .sql = sql };
    var index: usize = 0;
    while (s.i < sql.len) {
        const start = s.i;
        if (s.skipQuoted()) {
            try out.appendSlice(allocator, sql[start..s.i]);
            continue;
        }
        if (sql[s.i] == '?' and index < counts.len) {
            const count = counts[index];
            index += 1;
            if (count == 0) try out.appendSlice(allocator, "NULL");
            for (0..count) |k| try out.appendSlice(allocator, if (k == 0) "?" else ", ?");
        } else try out.append(allocator, sql[s.i]);
        s.i += 1;
    }
    return out.toOwnedSlice(allocator);
}

pub const Named = struct {
    /// `sql` with each `:name` replaced by `?`.
    sql: []u8,
    /// The names in the order their placeholders appear.
    names: [][]const u8,

    pub fn deinit(self: Named, allocator: Allocator) void {
        allocator.free(self.sql);
        allocator.free(self.names);
    }
};

/// Rewrite the `:name` parameters in `sql` (outside quotes, and not a
/// `::` cast) into positional `?`s, so `where("age > :min", min: 18)` can
/// bind by position. The names are slices of `sql`.
pub fn rewriteNamed(allocator: Allocator, sql: []const u8) Allocator.Error!Named {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(allocator);
    var s: Scanner = .{ .sql = sql };
    while (s.i < sql.len) {
        const start = s.i;
        if (s.skipQuoted()) {
            try out.appendSlice(allocator, sql[start..s.i]);
            continue;
        }
        const c = sql[s.i];
        if (c == ':' and s.i + 1 < sql.len and sql[s.i + 1] == ':') {
            try out.appendSlice(allocator, "::");
            s.i += 2;
            continue;
        }
        if (c == ':' and s.i + 1 < sql.len and isIdentStart(sql[s.i + 1])) {
            var end = s.i + 2;
            while (end < sql.len and isIdentChar(sql[end])) end += 1;
            try names.append(allocator, sql[s.i + 1 .. end]);
            try out.append(allocator, '?');
            s.i = end;
            continue;
        }
        try out.append(allocator, c);
        s.i += 1;
    }
    const owned_names = try names.toOwnedSlice(allocator);
    errdefer allocator.free(owned_names);
    return .{ .sql = try out.toOwnedSlice(allocator), .names = owned_names };
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The comparison a `where(column: value)` pair turns into.
pub const Condition = union(enum) {
    /// `"col" = ?`
    equal,
    /// `"col" IS NULL`
    null,
    /// `"col" IN (?, ?, ...)` with this many values (none matches nothing).
    in: usize,
    /// `"col" >= ? AND "col" <= ?` (or `< ?` when the end is excluded), or
    /// just one side for an endless range.
    range: struct { has_end: bool, exclusive: bool },
};

/// The SQL for `column` under `condition`, with `?` for each value.
pub fn condition(allocator: Allocator, column: []const u8, cond: Condition, negate: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    switch (cond) {
        .equal => {
            try appendIdent(&out, allocator, column);
            try out.appendSlice(allocator, if (negate) " != ?" else " = ?");
        },
        .null => {
            try appendIdent(&out, allocator, column);
            try out.appendSlice(allocator, if (negate) " IS NOT NULL" else " IS NULL");
        },
        .in => |count| {
            if (count == 0) {
                try out.appendSlice(allocator, if (negate) "1=1" else "1=0");
            } else {
                try appendIdent(&out, allocator, column);
                try out.appendSlice(allocator, if (negate) " NOT IN (" else " IN (");
                for (0..count) |i| try out.appendSlice(allocator, if (i == 0) "?" else ", ?");
                try out.append(allocator, ')');
            }
        },
        .range => |r| {
            if (negate) try out.appendSlice(allocator, "NOT (");
            try appendIdent(&out, allocator, column);
            try out.appendSlice(allocator, " >= ?");
            if (r.has_end) {
                try out.appendSlice(allocator, " AND ");
                try appendIdent(&out, allocator, column);
                try out.appendSlice(allocator, if (r.exclusive) " < ?" else " <= ?");
            }
            if (negate) try out.append(allocator, ')');
        },
    }
    return out.toOwnedSlice(allocator);
}

/// `"col" ASC` or `"col" DESC`.
pub fn orderTerm(allocator: Allocator, column: []const u8, descending: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendIdent(&out, allocator, column);
    try out.appendSlice(allocator, if (descending) " DESC" else " ASC");
    return out.toOwnedSlice(allocator);
}

/// What a relation selects.
pub const Projection = union(enum) {
    /// `SELECT *`
    all,
    /// `SELECT COUNT(*)`
    count,
    /// `SELECT "col"` (for `pluck`, `ids`, and subqueries)
    column: []const u8,
    /// `SELECT "a", "b"` (for `pluck` with several columns)
    columns: []const []const u8,
    /// `SELECT 1` (for `exists?`)
    one,
};

/// The parts of a relation.
pub const Query = struct {
    table: []const u8,
    /// Conditions, ANDed together, each parenthesized.
    wheres: []const []const u8 = &.{},
    /// `ORDER BY` terms, in order.
    orders: []const []const u8 = &.{},
    limit: ?i64 = null,
    offset: ?i64 = null,
};

/// `SELECT <projection> FROM "<table>" WHERE ... ORDER BY ... LIMIT ... OFFSET ...`.
/// A `COUNT(*)` of a limited or offset relation counts the rows that slice
/// holds, the way `count` on a loaded relation would.
pub fn select(allocator: Allocator, q: Query, projection: Projection) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const sliced = q.limit != null or q.offset != null;
    if (projection == .count and sliced) {
        try out.appendSlice(allocator, "SELECT COUNT(*) FROM (");
        try appendSelect(&out, allocator, q, .one);
        try out.appendSlice(allocator, ")");
    } else try appendSelect(&out, allocator, q, projection);
    return out.toOwnedSlice(allocator);
}

fn appendSelect(out: *std.ArrayList(u8), allocator: Allocator, q: Query, projection: Projection) Allocator.Error!void {
    try out.appendSlice(allocator, "SELECT ");
    switch (projection) {
        .all => try out.append(allocator, '*'),
        .count => try out.appendSlice(allocator, "COUNT(*)"),
        .column => |c| try appendIdent(out, allocator, c),
        .columns => |cs| for (cs, 0..) |c, i| {
            if (i > 0) try out.appendSlice(allocator, ", ");
            try appendIdent(out, allocator, c);
        },
        .one => try out.append(allocator, '1'),
    }
    try out.appendSlice(allocator, " FROM ");
    try appendIdent(out, allocator, q.table);
    try appendWhere(out, allocator, q.wheres);
    if (projection != .count) {
        for (q.orders, 0..) |term, i| {
            try out.appendSlice(allocator, if (i == 0) " ORDER BY " else ", ");
            try out.appendSlice(allocator, term);
        }
        // SQLite needs a LIMIT for an OFFSET; -1 is "no limit".
        if (q.limit != null or q.offset != null) try out.print(allocator, " LIMIT {d}", .{q.limit orelse -1});
        if (q.offset) |o| try out.print(allocator, " OFFSET {d}", .{o});
    }
}

fn appendWhere(out: *std.ArrayList(u8), allocator: Allocator, wheres: []const []const u8) Allocator.Error!void {
    for (wheres, 0..) |w, i| {
        try out.appendSlice(allocator, if (i == 0) " WHERE (" else " AND (");
        try out.appendSlice(allocator, w);
        try out.append(allocator, ')');
    }
}

/// `INSERT INTO "<table>" ("a", "b") VALUES (?, ?)`, or `DEFAULT VALUES`
/// when no columns are given.
pub fn insert(allocator: Allocator, table: []const u8, columns: []const []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "INSERT INTO ");
    try appendIdent(&out, allocator, table);
    if (columns.len == 0) {
        try out.appendSlice(allocator, " DEFAULT VALUES");
        return out.toOwnedSlice(allocator);
    }
    try out.appendSlice(allocator, " (");
    for (columns, 0..) |c, i| {
        if (i > 0) try out.appendSlice(allocator, ", ");
        try appendIdent(&out, allocator, c);
    }
    try out.appendSlice(allocator, ") VALUES (");
    for (0..columns.len) |i| try out.appendSlice(allocator, if (i == 0) "?" else ", ?");
    try out.append(allocator, ')');
    return out.toOwnedSlice(allocator);
}

/// `UPDATE "<table>" SET "a" = ?, "b" = ? WHERE ...`.
pub fn update(allocator: Allocator, table: []const u8, columns: []const []const u8, wheres: []const []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "UPDATE ");
    try appendIdent(&out, allocator, table);
    for (columns, 0..) |c, i| {
        try out.appendSlice(allocator, if (i == 0) " SET " else ", ");
        try appendIdent(&out, allocator, c);
        try out.appendSlice(allocator, " = ?");
    }
    try appendWhere(&out, allocator, wheres);
    return out.toOwnedSlice(allocator);
}

/// `DELETE FROM "<table>" WHERE ...`.
pub fn delete(allocator: Allocator, table: []const u8, wheres: []const []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "DELETE FROM ");
    try appendIdent(&out, allocator, table);
    try appendWhere(&out, allocator, wheres);
    return out.toOwnedSlice(allocator);
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

fn expectOwned(expected: []const u8, actual: Allocator.Error![]u8) !void {
    const s = try actual;
    defer testing.allocator.free(s);
    try testing.expectEqualStrings(expected, s);
}

test "tableName snake_cases and pluralizes the class name without its namespace" {
    const a = testing.allocator;
    try expectOwned("users", tableName(a, "User"));
    try expectOwned("blog_posts", tableName(a, "BlogPost"));
    try expectOwned("blog_posts", tableName(a, "Admin::BlogPost"));
    try expectOwned("http_requests", tableName(a, "HTTPRequest"));
    try expectOwned("people", tableName(a, "Person"));
    try expectOwned("sales_people", tableName(a, "SalesPerson"));
    try expectOwned("categories", tableName(a, "Category"));
    try expectOwned("days", tableName(a, "Day"));
    try expectOwned("boxes", tableName(a, "Box"));
    try expectOwned("addresses", tableName(a, "Address"));
    try expectOwned("matches", tableName(a, "Match"));
    try expectOwned("wives", tableName(a, "Wife"));
    try expectOwned("news", tableName(a, "News"));
    try expectOwned("v2_items", tableName(a, "V2Item"));
    try expectOwned("humans", tableName(a, "Human"));
}

test "quoteIdent doubles embedded quotes" {
    try expectOwned("\"name\"", quoteIdent(testing.allocator, "name"));
    try expectOwned("\"we\"\"ird\"", quoteIdent(testing.allocator, "we\"ird"));
}

test "countPlaceholders skips quoted text" {
    try testing.expectEqual(@as(usize, 2), countPlaceholders("a = ? AND b = ?"));
    try testing.expectEqual(@as(usize, 1), countPlaceholders("a = '?' AND \"?\" = ? AND c = 'it''s?'"));
    try testing.expectEqual(@as(usize, 0), countPlaceholders("name = 'unterminated ?"));
}

test "expandPlaceholders repeats a placeholder per array element" {
    const a = testing.allocator;
    try expectOwned("id IN (?, ?, ?) AND name = ? AND x = '?'", expandPlaceholders(a, "id IN (?) AND name = ? AND x = '?'", &.{ 3, 1 }));
    try expectOwned("id IN (NULL)", expandPlaceholders(a, "id IN (?)", &.{0}));
}

test "rewriteNamed turns :name into ? outside quotes and casts" {
    const a = testing.allocator;
    const r = try rewriteNamed(a, "age > :min AND name = ':not' AND x::text = :name OR y = :min");
    defer r.deinit(a);
    try testing.expectEqualStrings("age > ? AND name = ':not' AND x::text = ? OR y = ?", r.sql);
    try testing.expectEqual(@as(usize, 3), r.names.len);
    try testing.expectEqualStrings("min", r.names[0]);
    try testing.expectEqualStrings("name", r.names[1]);
    try testing.expectEqualStrings("min", r.names[2]);
}

test "condition builds equality, null, IN, and range comparisons" {
    const a = testing.allocator;
    try expectOwned("\"name\" = ?", condition(a, "name", .equal, false));
    try expectOwned("\"name\" != ?", condition(a, "name", .equal, true));
    try expectOwned("\"name\" IS NULL", condition(a, "name", .null, false));
    try expectOwned("\"name\" IS NOT NULL", condition(a, "name", .null, true));
    try expectOwned("\"id\" IN (?, ?, ?)", condition(a, "id", .{ .in = 3 }, false));
    try expectOwned("\"id\" NOT IN (?)", condition(a, "id", .{ .in = 1 }, true));
    try expectOwned("1=0", condition(a, "id", .{ .in = 0 }, false));
    try expectOwned("1=1", condition(a, "id", .{ .in = 0 }, true));
    try expectOwned("\"age\" >= ? AND \"age\" <= ?", condition(a, "age", .{ .range = .{ .has_end = true, .exclusive = false } }, false));
    try expectOwned("\"age\" >= ? AND \"age\" < ?", condition(a, "age", .{ .range = .{ .has_end = true, .exclusive = true } }, false));
    try expectOwned("NOT (\"age\" >= ?)", condition(a, "age", .{ .range = .{ .has_end = false, .exclusive = false } }, true));
}

test "select assembles WHERE, ORDER BY, LIMIT, and OFFSET" {
    const a = testing.allocator;
    try expectOwned("SELECT * FROM \"users\"", select(a, .{ .table = "users" }, .all));
    const q: Query = .{
        .table = "users",
        .wheres = &.{ "\"name\" = ?", "age > ?" },
        .orders = &.{ "\"name\" ASC", "id DESC" },
        .limit = 10,
        .offset = 20,
    };
    try expectOwned("SELECT * FROM \"users\" WHERE (\"name\" = ?) AND (age > ?) ORDER BY \"name\" ASC, id DESC LIMIT 10 OFFSET 20", select(a, q, .all));
    try expectOwned("SELECT \"email\" FROM \"users\" WHERE (\"name\" = ?) AND (age > ?) ORDER BY \"name\" ASC, id DESC LIMIT 10 OFFSET 20", select(a, q, .{ .column = "email" }));
    try expectOwned("SELECT COUNT(*) FROM (SELECT 1 FROM \"users\" WHERE (\"name\" = ?) AND (age > ?) ORDER BY \"name\" ASC, id DESC LIMIT 10 OFFSET 20)", select(a, q, .count));
    try expectOwned("SELECT \"id\", \"name\" FROM \"users\"", select(a, .{ .table = "users" }, .{ .columns = &.{ "id", "name" } }));
    try expectOwned("SELECT COUNT(*) FROM \"users\" WHERE (x)", select(a, .{ .table = "users", .wheres = &.{"x"}, .orders = &.{"y"} }, .count));
    try expectOwned("SELECT * FROM \"users\" LIMIT -1 OFFSET 5", select(a, .{ .table = "users", .offset = 5 }, .all));
}

test "insert, update, and delete statements" {
    const a = testing.allocator;
    try expectOwned("INSERT INTO \"users\" (\"name\", \"age\") VALUES (?, ?)", insert(a, "users", &.{ "name", "age" }));
    try expectOwned("INSERT INTO \"users\" DEFAULT VALUES", insert(a, "users", &.{}));
    try expectOwned("UPDATE \"users\" SET \"name\" = ?, \"age\" = ? WHERE (\"id\" = ?)", update(a, "users", &.{ "name", "age" }, &.{"\"id\" = ?"}));
    try expectOwned("DELETE FROM \"users\" WHERE (\"id\" = ?)", delete(a, "users", &.{"\"id\" = ?"}));
    try expectOwned("DELETE FROM \"users\"", delete(a, "users", &.{}));
}
