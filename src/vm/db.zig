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

/// SQL with named parameters rewritten to positional ones.
pub const Named = struct {
    /// `sql` with each `:name` replaced by `?`.
    sql: []u8,
    /// The names in the order their placeholders appear.
    names: [][]const u8,

    /// Free the rewritten SQL and the name list.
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
// Inflections for associations and error messages
//------------------------------------------------------------------------------

/// The English singular of a lowercase plural, undoing `pluralize`:
/// `"categories"` → `"category"`, `"people"` → `"person"`.
pub fn singularize(allocator: Allocator, word: []const u8) Allocator.Error![]u8 {
    for (uncountable) |w| if (std.mem.endsWith(u8, word, w) and wholeWordSuffix(word, w)) return allocator.dupe(u8, word);
    for (irregular_plurals) |pair| {
        if (std.mem.endsWith(u8, word, pair[1]) and wholeWordSuffix(word, pair[1])) {
            return std.mem.concat(allocator, u8, &.{ word[0 .. word.len - pair[1].len], pair[0] });
        }
    }
    const stem = struct {
        fn cut(w: []const u8, n: usize) []const u8 {
            return w[0 .. w.len - n];
        }
    }.cut;
    if (word.len > 3 and std.mem.endsWith(u8, word, "ies")) return std.mem.concat(allocator, u8, &.{ stem(word, 3), "y" });
    if (word.len > 3 and std.mem.endsWith(u8, word, "ves")) {
        const before = word[word.len - 4];
        // `halves` → `half`, `wives` → `wife`
        return std.mem.concat(allocator, u8, &.{ stem(word, 3), if (before == 'l' or before == 'r') "f" else "fe" });
    }
    // `-ses` is ambiguous (`houses`, `statuses`); these few drop the `es`.
    inline for (.{ "xes", "ches", "shes", "sses", "zes", "statuses", "aliases", "buses" }) |suffix| {
        if (std.mem.endsWith(u8, word, suffix)) return allocator.dupe(u8, stem(word, 2));
    }
    if (std.mem.endsWith(u8, word, "ss") or std.mem.endsWith(u8, word, "us")) return allocator.dupe(u8, word);
    if (word.len > 1 and word[word.len - 1] == 's') return allocator.dupe(u8, stem(word, 1));
    return allocator.dupe(u8, word);
}

/// Whether `suffix` is all of `word` or its last snake_case part.
fn wholeWordSuffix(word: []const u8, suffix: []const u8) bool {
    const rest = word.len - suffix.len;
    return rest == 0 or word[rest - 1] == '_';
}

/// `"blog_post"` → `"BlogPost"`.
pub fn camelize(allocator: Allocator, snake: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var upper = true;
    for (snake) |c| {
        if (c == '_') {
            upper = true;
            continue;
        }
        try out.append(allocator, if (upper) std.ascii.toUpper(c) else c);
        upper = false;
    }
    return out.toOwnedSlice(allocator);
}

/// The model class an association name points to by default:
/// `:blog_posts` → `"BlogPost"`, `:author` → `"Author"`.
pub fn classify(allocator: Allocator, name: []const u8) Allocator.Error![]u8 {
    const single = try singularize(allocator, name);
    defer allocator.free(single);
    return camelize(allocator, single);
}

/// An attribute name for a person to read: `"first_name"` → `"First
/// name"`, `"author_id"` → `"Author"`.
pub fn humanize(allocator: Allocator, attribute: []const u8) Allocator.Error![]u8 {
    const base = if (attribute.len > 3 and std.mem.endsWith(u8, attribute, "_id")) attribute[0 .. attribute.len - 3] else attribute;
    const out = try allocator.alloc(u8, base.len);
    for (base, out, 0..) |c, *o, i| o.* = if (c == '_') ' ' else if (i == 0) std.ascii.toUpper(c) else c;
    return out;
}

/// The column a model's rows are referred to by from other tables:
/// `"Admin::BlogPost"` → `"blog_post_id"`.
pub fn foreignKey(allocator: Allocator, class_name: []const u8) Allocator.Error![]u8 {
    const base = if (std.mem.lastIndexOf(u8, class_name, "::")) |i| class_name[i + 2 ..] else class_name;
    const snake = try snakeCase(allocator, base);
    defer allocator.free(snake);
    return std.mem.concat(allocator, u8, &.{ snake, "_id" });
}

/// The join table of a many-to-many association between two tables:
/// both names in alphabetical order, joined by `_` (`posts_tags`).
pub fn joinTableName(allocator: Allocator, a: []const u8, b: []const u8) Allocator.Error![]u8 {
    const first, const second = if (std.mem.order(u8, a, b) == .gt) .{ b, a } else .{ a, b };
    return std.mem.concat(allocator, u8, &.{ first, "_", second });
}

/// `"pk" IN (SELECT "target_key" FROM "join" WHERE "owner_key" = ?)`: the
/// rows of a many-to-many association for one owner.
pub fn joinCondition(allocator: Allocator, pk: []const u8, join_table: []const u8, target_key: []const u8, owner_key: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendIdent(&out, allocator, pk);
    try out.appendSlice(allocator, " IN (SELECT ");
    try appendIdent(&out, allocator, target_key);
    try out.appendSlice(allocator, " FROM ");
    try appendIdent(&out, allocator, join_table);
    try out.appendSlice(allocator, " WHERE ");
    try appendIdent(&out, allocator, owner_key);
    try out.appendSlice(allocator, " = ?)");
    return out.toOwnedSlice(allocator);
}

//------------------------------------------------------------------------------
// Schema statements for migrations
//
// DDL can't bind parameters, so a column's `DEFAULT` goes into the text as
// a literal; `Literal` renders only numbers, booleans, NULL, and quoted
// strings (with `'` doubled), never raw SQL.
//------------------------------------------------------------------------------

/// A column default that can be written into DDL safely.
pub const Literal = union(enum) {
    null,
    integer: i64,
    float: f64,
    boolean: bool,
    text: []const u8,
};

fn appendLiteral(out: *std.ArrayList(u8), allocator: Allocator, lit: Literal) Allocator.Error!void {
    switch (lit) {
        .null => try out.appendSlice(allocator, "NULL"),
        .integer => |i| try out.print(allocator, "{d}", .{i}),
        .float => |f| if (std.math.isFinite(f)) try out.print(allocator, "{d}", .{f}) else try out.appendSlice(allocator, "NULL"),
        .boolean => |b| try out.append(allocator, if (b) '1' else '0'),
        .text => |s| {
            try out.append(allocator, '\'');
            for (s) |c| {
                if (c == '\'') try out.append(allocator, '\'');
                try out.append(allocator, c);
            }
            try out.append(allocator, '\'');
        },
    }
}

/// The SQL type for a migration column type (`:string`, `:integer`, ...),
/// or null for a type migrations don't know.
pub fn columnType(allocator: Allocator, name: []const u8, limit: ?i64, precision: ?i64, scale: ?i64) Allocator.Error!?[]u8 {
    const Simple = struct { []const u8, []const u8 };
    const simple = [_]Simple{
        .{ "text", "TEXT" },         .{ "integer", "INTEGER" },   .{ "bigint", "BIGINT" },
        .{ "float", "FLOAT" },       .{ "boolean", "BOOLEAN" },   .{ "date", "DATE" },
        .{ "datetime", "DATETIME" }, .{ "timestamp", "DATETIME" }, .{ "time", "TIME" },
        .{ "binary", "BLOB" },       .{ "blob", "BLOB" },         .{ "json", "TEXT" },
    };
    for (simple) |entry| if (std.mem.eql(u8, name, entry[0])) return try allocator.dupe(u8, entry[1]);
    if (std.mem.eql(u8, name, "string")) {
        if (limit) |n| return try std.fmt.allocPrint(allocator, "VARCHAR({d})", .{n});
        return try allocator.dupe(u8, "VARCHAR");
    }
    if (std.mem.eql(u8, name, "decimal") or std.mem.eql(u8, name, "numeric")) {
        if (precision) |p| {
            if (scale) |s| return try std.fmt.allocPrint(allocator, "DECIMAL({d}, {d})", .{ p, s });
            return try std.fmt.allocPrint(allocator, "DECIMAL({d})", .{p});
        }
        return try allocator.dupe(u8, "DECIMAL");
    }
    return null;
}

/// One column of a `create_table` or `add_column` statement.
pub const ColumnDef = struct {
    name: []const u8,
    /// From `columnType`.
    sql_type: []const u8,
    primary_key: bool = false,
    autoincrement: bool = false,
    nullable: bool = true,
    default: ?Literal = null,
    /// `REFERENCES "table" ("column")`
    references: ?struct { table: []const u8, column: []const u8 } = null,
};

fn appendColumn(out: *std.ArrayList(u8), allocator: Allocator, c: ColumnDef) Allocator.Error!void {
    try appendIdent(out, allocator, c.name);
    try out.append(allocator, ' ');
    try out.appendSlice(allocator, c.sql_type);
    if (c.primary_key) {
        try out.appendSlice(allocator, " PRIMARY KEY");
        if (c.autoincrement) try out.appendSlice(allocator, " AUTOINCREMENT");
    }
    if (!c.nullable) try out.appendSlice(allocator, " NOT NULL");
    if (c.default) |d| {
        try out.appendSlice(allocator, " DEFAULT ");
        try appendLiteral(out, allocator, d);
    }
    if (c.references) |r| {
        try out.appendSlice(allocator, " REFERENCES ");
        try appendIdent(out, allocator, r.table);
        try out.appendSlice(allocator, " (");
        try appendIdent(out, allocator, r.column);
        try out.append(allocator, ')');
    }
}

/// `CREATE TABLE [IF NOT EXISTS] "<table>" (<columns>)`.
pub fn createTable(allocator: Allocator, table: []const u8, columns: []const ColumnDef, if_not_exists: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, if (if_not_exists) "CREATE TABLE IF NOT EXISTS " else "CREATE TABLE ");
    try appendIdent(&out, allocator, table);
    try out.appendSlice(allocator, " (");
    for (columns, 0..) |c, i| {
        if (i > 0) try out.appendSlice(allocator, ", ");
        try appendColumn(&out, allocator, c);
    }
    try out.append(allocator, ')');
    return out.toOwnedSlice(allocator);
}

/// `DROP TABLE [IF EXISTS] "<table>"`.
pub fn dropTable(allocator: Allocator, table: []const u8, if_exists: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, if (if_exists) "DROP TABLE IF EXISTS " else "DROP TABLE ");
    try appendIdent(&out, allocator, table);
    return out.toOwnedSlice(allocator);
}

/// `ALTER TABLE "<table>" ADD COLUMN <column>`.
pub fn addColumn(allocator: Allocator, table: []const u8, column: ColumnDef) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "ALTER TABLE ");
    try appendIdent(&out, allocator, table);
    try out.appendSlice(allocator, " ADD COLUMN ");
    try appendColumn(&out, allocator, column);
    return out.toOwnedSlice(allocator);
}

/// `ALTER TABLE "<table>" DROP COLUMN "<column>"`.
pub fn removeColumn(allocator: Allocator, table: []const u8, column: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "ALTER TABLE ");
    try appendIdent(&out, allocator, table);
    try out.appendSlice(allocator, " DROP COLUMN ");
    try appendIdent(&out, allocator, column);
    return out.toOwnedSlice(allocator);
}

/// `ALTER TABLE "<table>" RENAME COLUMN "<from>" TO "<to>"`.
pub fn renameColumn(allocator: Allocator, table: []const u8, from: []const u8, to: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "ALTER TABLE ");
    try appendIdent(&out, allocator, table);
    try out.appendSlice(allocator, " RENAME COLUMN ");
    try appendIdent(&out, allocator, from);
    try out.appendSlice(allocator, " TO ");
    try appendIdent(&out, allocator, to);
    return out.toOwnedSlice(allocator);
}

/// `ALTER TABLE "<from>" RENAME TO "<to>"`.
pub fn renameTable(allocator: Allocator, from: []const u8, to: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "ALTER TABLE ");
    try appendIdent(&out, allocator, from);
    try out.appendSlice(allocator, " RENAME TO ");
    try appendIdent(&out, allocator, to);
    return out.toOwnedSlice(allocator);
}

/// The default name of an index: `index_users_on_email_and_name`.
pub fn indexName(allocator: Allocator, table: []const u8, columns: []const []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "index_{s}_on_", .{table});
    for (columns, 0..) |c, i| {
        if (i > 0) try out.appendSlice(allocator, "_and_");
        try out.appendSlice(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}

/// `CREATE [UNIQUE] INDEX [IF NOT EXISTS] "<name>" ON "<table>" ("a", "b")`.
pub fn createIndex(allocator: Allocator, name: []const u8, table: []const u8, columns: []const []const u8, unique: bool, if_not_exists: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, if (unique) "CREATE UNIQUE INDEX " else "CREATE INDEX ");
    if (if_not_exists) try out.appendSlice(allocator, "IF NOT EXISTS ");
    try appendIdent(&out, allocator, name);
    try out.appendSlice(allocator, " ON ");
    try appendIdent(&out, allocator, table);
    try out.appendSlice(allocator, " (");
    for (columns, 0..) |c, i| {
        if (i > 0) try out.appendSlice(allocator, ", ");
        try appendIdent(&out, allocator, c);
    }
    try out.append(allocator, ')');
    return out.toOwnedSlice(allocator);
}

/// `DROP INDEX [IF EXISTS] "<name>"`.
pub fn dropIndex(allocator: Allocator, name: []const u8, if_exists: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, if (if_exists) "DROP INDEX IF EXISTS " else "DROP INDEX ");
    try appendIdent(&out, allocator, name);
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

test "singularize undoes pluralize" {
    const a = testing.allocator;
    for ([_][]const u8{ "user", "category", "day", "box", "address", "match", "wife", "half", "person", "sales_person", "news", "status", "blog_post", "tag", "child" }) |word| {
        const plural = try pluralize(a, word);
        defer a.free(plural);
        try expectOwned(word, singularize(a, plural));
    }
}

test "camelize, classify, humanize, and foreignKey" {
    const a = testing.allocator;
    try expectOwned("BlogPost", camelize(a, "blog_post"));
    try expectOwned("BlogPost", classify(a, "blog_posts"));
    try expectOwned("Author", classify(a, "author"));
    try expectOwned("Person", classify(a, "people"));
    try expectOwned("First name", humanize(a, "first_name"));
    try expectOwned("Author", humanize(a, "author_id"));
    try expectOwned("Email", humanize(a, "email"));
    try expectOwned("blog_post_id", foreignKey(a, "Admin::BlogPost"));
    try expectOwned("user_id", foreignKey(a, "User"));
}

test "joinTableName sorts the two tables and joinCondition selects through it" {
    const a = testing.allocator;
    try expectOwned("posts_tags", joinTableName(a, "tags", "posts"));
    try expectOwned("posts_tags", joinTableName(a, "posts", "tags"));
    try expectOwned("\"id\" IN (SELECT \"tag_id\" FROM \"posts_tags\" WHERE \"post_id\" = ?)", joinCondition(a, "id", "posts_tags", "tag_id", "post_id"));
}

test "columnType maps migration types to SQLite types" {
    const a = testing.allocator;
    try expectOwned("VARCHAR", (try columnType(a, "string", null, null, null)).?);
    try expectOwned("VARCHAR(40)", (try columnType(a, "string", 40, null, null)).?);
    try expectOwned("INTEGER", (try columnType(a, "integer", null, null, null)).?);
    try expectOwned("BOOLEAN", (try columnType(a, "boolean", null, null, null)).?);
    try expectOwned("DATETIME", (try columnType(a, "timestamp", null, null, null)).?);
    try expectOwned("DECIMAL(10, 2)", (try columnType(a, "decimal", null, 10, 2)).?);
    try testing.expect((try columnType(a, "nonsense", null, null, null)) == null);
}

test "createTable renders columns, defaults as literals, and references" {
    const a = testing.allocator;
    const columns = [_]ColumnDef{
        .{ .name = "id", .sql_type = "INTEGER", .primary_key = true, .autoincrement = true, .nullable = false },
        .{ .name = "name", .sql_type = "VARCHAR", .nullable = false },
        .{ .name = "bio", .sql_type = "TEXT", .default = .{ .text = "it's me" } },
        .{ .name = "admin", .sql_type = "BOOLEAN", .default = .{ .boolean = false } },
        .{ .name = "score", .sql_type = "FLOAT", .default = .{ .float = 1.5 } },
        .{ .name = "team_id", .sql_type = "INTEGER", .references = .{ .table = "teams", .column = "id" } },
    };
    try expectOwned(
        "CREATE TABLE \"users\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, \"name\" VARCHAR NOT NULL, \"bio\" TEXT DEFAULT 'it''s me', \"admin\" BOOLEAN DEFAULT 0, \"score\" FLOAT DEFAULT 1.5, \"team_id\" INTEGER REFERENCES \"teams\" (\"id\"))",
        createTable(a, "users", &columns, false),
    );
    try expectOwned("CREATE TABLE IF NOT EXISTS \"t\" (\"x\" INTEGER DEFAULT NULL)", createTable(a, "t", &.{.{ .name = "x", .sql_type = "INTEGER", .default = .null }}, true));
}

test "alter, drop, and index statements" {
    const a = testing.allocator;
    try expectOwned("ALTER TABLE \"users\" ADD COLUMN \"age\" INTEGER DEFAULT 0", addColumn(a, "users", .{ .name = "age", .sql_type = "INTEGER", .default = .{ .integer = 0 } }));
    try expectOwned("ALTER TABLE \"users\" DROP COLUMN \"age\"", removeColumn(a, "users", "age"));
    try expectOwned("ALTER TABLE \"users\" RENAME COLUMN \"a\" TO \"b\"", renameColumn(a, "users", "a", "b"));
    try expectOwned("ALTER TABLE \"users\" RENAME TO \"people\"", renameTable(a, "users", "people"));
    try expectOwned("DROP TABLE \"users\"", dropTable(a, "users", false));
    try expectOwned("DROP TABLE IF EXISTS \"users\"", dropTable(a, "users", true));
    try expectOwned("index_users_on_email_and_name", indexName(a, "users", &.{ "email", "name" }));
    try expectOwned("CREATE UNIQUE INDEX \"i\" ON \"users\" (\"email\")", createIndex(a, "i", "users", &.{"email"}, true, false));
    try expectOwned("CREATE INDEX IF NOT EXISTS \"i\" ON \"users\" (\"a\", \"b\")", createIndex(a, "i", "users", &.{ "a", "b" }, false, true));
    try expectOwned("DROP INDEX IF EXISTS \"i\"", dropIndex(a, "i", true));
}
