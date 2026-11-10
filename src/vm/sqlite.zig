//! SQLite binding backing the `SQLite3::Database` and `SQLite3::Statement`
//! builtin classes.
//!
//! The C library is loaded at runtime (`dlopen`) rather than linked, so
//! building Fola never needs SQLite's headers or a link-time library; a
//! host without `libsqlite3` only fails when a script opens a database.
//! The symbols are declared here by hand against SQLite's stable C ABI.
//! Dispatch, value conversion, and the Ruby exception mapping live in
//! `eval.zig` (mirrors `socket.zig`'s split).

const std = @import("std");
const builtin = @import("builtin");

/// Opaque `sqlite3 *` and `sqlite3_stmt *`.
pub const RawDb = opaque {};
/// Opaque `sqlite3_stmt *`.
pub const RawStmt = opaque {};

/// `SQLITE_TRANSIENT`: SQLite copies bound text/blobs before returning. It
/// is the address -1, which isn't aligned for a function, hence `align(1)`.
const transient: ?*align(1) const fn (?*anyopaque) callconv(.c) void = @ptrFromInt(std.math.maxInt(usize));

const open_readonly: c_int = 0x01;
const open_readwrite: c_int = 0x02;
const open_create: c_int = 0x04;
const open_uri: c_int = 0x40;

/// `SQLITE_OK`.
pub const ok: c_int = 0;
/// `SQLITE_ROW`: `sqlite3_step` produced a row.
pub const row: c_int = 100;
/// `SQLITE_DONE`: `sqlite3_step` finished the statement.
pub const done: c_int = 101;

/// The `sqlite3_*` entry points Fola uses, resolved once from the library.
pub const Api = struct {
    libversion: *const fn () callconv(.c) [*:0]const u8,
    open_v2: *const fn ([*:0]const u8, *?*RawDb, c_int, ?[*:0]const u8) callconv(.c) c_int,
    close_v2: *const fn (?*RawDb) callconv(.c) c_int,
    errmsg: *const fn (?*RawDb) callconv(.c) [*:0]const u8,
    errcode: *const fn (?*RawDb) callconv(.c) c_int,
    errstr: *const fn (c_int) callconv(.c) [*:0]const u8,
    changes: *const fn (*RawDb) callconv(.c) c_int,
    last_insert_rowid: *const fn (*RawDb) callconv(.c) i64,
    get_autocommit: *const fn (*RawDb) callconv(.c) c_int,
    prepare_v2: *const fn (*RawDb, [*]const u8, c_int, *?*RawStmt, ?*[*]const u8) callconv(.c) c_int,
    step: *const fn (*RawStmt) callconv(.c) c_int,
    reset: *const fn (*RawStmt) callconv(.c) c_int,
    clear_bindings: *const fn (*RawStmt) callconv(.c) c_int,
    finalize: *const fn (*RawStmt) callconv(.c) c_int,
    column_count: *const fn (*RawStmt) callconv(.c) c_int,
    column_name: *const fn (*RawStmt, c_int) callconv(.c) ?[*:0]const u8,
    column_type: *const fn (*RawStmt, c_int) callconv(.c) c_int,
    column_int64: *const fn (*RawStmt, c_int) callconv(.c) i64,
    column_double: *const fn (*RawStmt, c_int) callconv(.c) f64,
    column_text: *const fn (*RawStmt, c_int) callconv(.c) ?[*]const u8,
    column_blob: *const fn (*RawStmt, c_int) callconv(.c) ?[*]const u8,
    column_bytes: *const fn (*RawStmt, c_int) callconv(.c) c_int,
    bind_parameter_count: *const fn (*RawStmt) callconv(.c) c_int,
    bind_parameter_index: *const fn (*RawStmt, [*:0]const u8) callconv(.c) c_int,
    bind_null: *const fn (*RawStmt, c_int) callconv(.c) c_int,
    bind_int64: *const fn (*RawStmt, c_int, i64) callconv(.c) c_int,
    bind_double: *const fn (*RawStmt, c_int, f64) callconv(.c) c_int,
    bind_text: *const fn (*RawStmt, c_int, [*]const u8, c_int, ?*align(1) const fn (?*anyopaque) callconv(.c) void) callconv(.c) c_int,
    bind_blob: *const fn (*RawStmt, c_int, ?*const anyopaque, c_int, ?*align(1) const fn (?*anyopaque) callconv(.c) void) callconv(.c) c_int,
};

/// Where `dlopen` looks for the library, in order.
const library_names: []const [:0]const u8 = if (builtin.os.tag.isDarwin())
    &.{ "libsqlite3.dylib", "/usr/lib/libsqlite3.dylib", "/opt/homebrew/opt/sqlite/lib/libsqlite3.dylib" }
else
    &.{ "libsqlite3.so.0", "libsqlite3.so" };

/// Why libsqlite3 couldn't be used: it isn't installed, or it lacks an entry
/// point Fola needs (too old a version).
pub const LoadError = error{ LibraryNotFound, MissingSymbol };

var loaded: ?Api = null;
var load_failure: ?LoadError = null;

/// The SQLite entry points, loading the library on first use. The library
/// stays loaded for the life of the process.
pub fn api() LoadError!*const Api {
    if (loaded) |*a| return a;
    if (load_failure) |err| return err;
    const result = load() catch |err| {
        load_failure = err;
        return err;
    };
    loaded = result;
    return &loaded.?;
}

fn load() LoadError!Api {
    if (builtin.os.tag == .wasi) return error.LibraryNotFound;
    var lib = for (library_names) |name| {
        break std.DynLib.openZ(name) catch continue;
    } else return error.LibraryNotFound;
    var result: Api = undefined;
    inline for (@typeInfo(Api).@"struct".fields) |field| {
        @field(result, field.name) = lib.lookup(field.type, "sqlite3_" ++ field.name) orelse {
            lib.close();
            return error.MissingSymbol;
        };
    }
    return result;
}

/// A failed SQLite call; the code and message are on the connection
/// (`Database.lastError`).
pub const Error = error{ Sqlite, OutOfMemory };

/// An SQLite result code and its message.
pub const Failure = struct { code: c_int, message: []const u8 };

/// How `Database.open` opens a file.
pub const OpenOptions = struct { readonly: bool = false };

/// An open SQLite connection (`SQLite3::Database`).
pub const Database = struct {
    api: *const Api,
    handle: *RawDb,

    /// Open (creating unless `readonly`) the database at `path`; `":memory:"`
    /// is a private in-memory database.
    pub fn open(a: *const Api, allocator: std.mem.Allocator, path: []const u8, options: OpenOptions) (Error || error{CantOpen})!Database {
        const path_z = try allocator.dupeZ(u8, path);
        defer allocator.free(path_z);
        var handle: ?*RawDb = null;
        const flags = open_uri | if (options.readonly) open_readonly else open_readwrite | open_create;
        const rc = a.open_v2(path_z, &handle, flags, null);
        if (rc != ok) {
            // SQLite hands back a handle (carrying the message) even on
            // failure; it must still be closed.
            _ = a.close_v2(handle);
            return error.CantOpen;
        }
        return .{ .api = a, .handle = handle.? };
    }

    /// Close the connection. The handle must not be used afterwards.
    pub fn close(db: Database) void {
        _ = db.api.close_v2(db.handle);
    }

    /// The most recent failure on this connection.
    pub fn lastError(db: Database) Failure {
        return .{ .code = db.api.errcode(db.handle), .message = std.mem.span(db.api.errmsg(db.handle)) };
    }

    /// Compile the first statement in `sql`; `null` when `sql` holds no
    /// statement (only whitespace or comments). `rest` receives the
    /// unconsumed remainder.
    pub fn prepare(db: Database, sql: []const u8, rest: ?*[]const u8) Error!?Statement {
        var raw: ?*RawStmt = null;
        var tail: [*]const u8 = sql.ptr;
        const len = std.math.cast(c_int, sql.len) orelse return error.Sqlite;
        if (db.api.prepare_v2(db.handle, sql.ptr, len, &raw, &tail) != ok) return error.Sqlite;
        if (rest) |r| r.* = sql[@intFromPtr(tail) - @intFromPtr(sql.ptr) ..];
        const stmt = raw orelse return null;
        return .{ .db = db, .handle = stmt };
    }

    /// Run every statement in `sql`, discarding any rows.
    pub fn execBatch(db: Database, sql: []const u8) Error!void {
        var rest = sql;
        while (rest.len > 0) {
            var stmt = (try db.prepare(rest, &rest)) orelse break;
            defer stmt.finalize();
            while (try stmt.step()) {}
        }
    }

    /// Rows changed by the most recent INSERT, UPDATE or DELETE.
    pub fn changes(db: Database) i64 {
        return db.api.changes(db.handle);
    }

    /// The rowid of the most recent successful INSERT on this connection.
    pub fn lastInsertRowId(db: Database) i64 {
        return db.api.last_insert_rowid(db.handle);
    }

    /// Whether an explicit transaction (`BEGIN`) is open.
    pub fn inTransaction(db: Database) bool {
        return db.api.get_autocommit(db.handle) == 0;
    }
};

/// A column value. `text` and `blob` borrow SQLite's buffer, which is only
/// valid until the statement steps, resets, or is finalized.
pub const Column = union(enum) {
    integer: i64,
    float: f64,
    text: []const u8,
    blob: []const u8,
    null,
};

/// A value to bind to a statement parameter. `text` and `blob` are copied.
pub const Bind = union(enum) {
    integer: i64,
    float: f64,
    text: []const u8,
    blob: []const u8,
    null,
};

/// A compiled SQL statement (`SQLite3::Statement`).
pub const Statement = struct {
    db: Database,
    handle: *RawStmt,

    /// Advance to the next row: `true` when one is available, `false` once
    /// the statement has finished.
    pub fn step(stmt: Statement) Error!bool {
        return switch (stmt.db.api.step(stmt.handle)) {
            row => true,
            done => false,
            else => error.Sqlite,
        };
    }

    /// Rewind so the statement can run again; bindings are kept.
    pub fn reset(stmt: Statement) void {
        _ = stmt.db.api.reset(stmt.handle);
    }

    /// Reset every bound parameter to NULL.
    pub fn clearBindings(stmt: Statement) void {
        _ = stmt.db.api.clear_bindings(stmt.handle);
    }

    /// Destroy the statement. It must not be used afterwards.
    pub fn finalize(stmt: Statement) void {
        _ = stmt.db.api.finalize(stmt.handle);
    }

    /// The number of result columns (0 for statements that return no rows).
    pub fn columnCount(stmt: Statement) usize {
        return @intCast(stmt.db.api.column_count(stmt.handle));
    }

    /// The name of result column `index`, valid until the statement is finalized.
    pub fn columnName(stmt: Statement, index: usize) []const u8 {
        const name = stmt.db.api.column_name(stmt.handle, @intCast(index)) orelse return "";
        return std.mem.span(name);
    }

    /// The value of column `index` in the current row, by its SQLite storage
    /// class. Text and blob slices are valid until the next `step`, `reset` or
    /// `finalize`.
    pub fn column(stmt: Statement, index: usize) Column {
        const a = stmt.db.api;
        const i: c_int = @intCast(index);
        return switch (a.column_type(stmt.handle, i)) {
            1 => .{ .integer = a.column_int64(stmt.handle, i) },
            2 => .{ .float = a.column_double(stmt.handle, i) },
            3 => blk: {
                // `column_text` must be called before `column_bytes`.
                const text = a.column_text(stmt.handle, i) orelse break :blk .{ .text = "" };
                break :blk .{ .text = text[0..@intCast(a.column_bytes(stmt.handle, i))] };
            },
            4 => blk: {
                const blob = a.column_blob(stmt.handle, i) orelse break :blk .{ .blob = "" };
                break :blk .{ .blob = blob[0..@intCast(a.column_bytes(stmt.handle, i))] };
            },
            else => .null,
        };
    }

    /// The number of `?`/named parameters the statement takes.
    pub fn parameterCount(stmt: Statement) usize {
        return @intCast(stmt.db.api.bind_parameter_count(stmt.handle));
    }

    /// The 1-based index of the named parameter `name` (`":id"`, `"@id"`,
    /// `"$id"`), or `null` when the statement has no such parameter.
    pub fn parameterIndex(stmt: Statement, allocator: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?usize {
        const name_z = try allocator.dupeZ(u8, name);
        defer allocator.free(name_z);
        const index = stmt.db.api.bind_parameter_index(stmt.handle, name_z);
        return if (index == 0) null else @intCast(index);
    }

    /// Bind `value` to the 1-based parameter `index`.
    pub fn bind(stmt: Statement, index: usize, value: Bind) Error!void {
        const a = stmt.db.api;
        const i = std.math.cast(c_int, index) orelse return error.Sqlite;
        const rc = switch (value) {
            .integer => |v| a.bind_int64(stmt.handle, i, v),
            .float => |v| a.bind_double(stmt.handle, i, v),
            .text => |v| a.bind_text(stmt.handle, i, v.ptr, std.math.cast(c_int, v.len) orelse return error.Sqlite, transient),
            .blob => |v| a.bind_blob(stmt.handle, i, v.ptr, std.math.cast(c_int, v.len) orelse return error.Sqlite, transient),
            .null => a.bind_null(stmt.handle, i),
        };
        if (rc != ok) return error.Sqlite;
    }
};

/// The `SQLite3::` exception class for result `code` (the primary code;
/// extended codes carry it in the low byte), as the sqlite3 gem names them.
pub fn exceptionClass(code: c_int) []const u8 {
    return switch (code & 0xff) {
        1 => "SQLite3::SQLException",
        2 => "SQLite3::InternalException",
        3 => "SQLite3::PermissionException",
        4 => "SQLite3::AbortException",
        5 => "SQLite3::BusyException",
        6 => "SQLite3::LockedException",
        7 => "SQLite3::MemoryException",
        8 => "SQLite3::ReadOnlyException",
        9 => "SQLite3::InterruptException",
        10 => "SQLite3::IOException",
        11 => "SQLite3::CorruptException",
        12 => "SQLite3::NotFoundException",
        13 => "SQLite3::FullException",
        14 => "SQLite3::CantOpenException",
        15 => "SQLite3::ProtocolException",
        16 => "SQLite3::EmptyException",
        17 => "SQLite3::SchemaChangedException",
        18 => "SQLite3::TooBigException",
        19 => "SQLite3::ConstraintException",
        20 => "SQLite3::MismatchException",
        21 => "SQLite3::MisuseException",
        22 => "SQLite3::UnsupportedException",
        23 => "SQLite3::AuthorizationException",
        24 => "SQLite3::FormatException",
        25 => "SQLite3::RangeException",
        26 => "SQLite3::NotADatabaseException",
        else => "SQLite3::Exception",
    };
}

/// Every `SQLite3::` exception class; each is a subclass of
/// `SQLite3::Exception`.
pub const exception_classes = [_][]const u8{
    "SQLite3::SQLException",         "SQLite3::InternalException",      "SQLite3::PermissionException",
    "SQLite3::AbortException",       "SQLite3::BusyException",          "SQLite3::LockedException",
    "SQLite3::MemoryException",      "SQLite3::ReadOnlyException",      "SQLite3::InterruptException",
    "SQLite3::IOException",          "SQLite3::CorruptException",       "SQLite3::NotFoundException",
    "SQLite3::FullException",        "SQLite3::CantOpenException",      "SQLite3::ProtocolException",
    "SQLite3::EmptyException",       "SQLite3::SchemaChangedException", "SQLite3::TooBigException",
    "SQLite3::ConstraintException",  "SQLite3::MismatchException",      "SQLite3::MisuseException",
    "SQLite3::UnsupportedException", "SQLite3::AuthorizationException", "SQLite3::FormatException",
    "SQLite3::RangeException",       "SQLite3::NotADatabaseException",
};

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

const testing = std.testing;

fn testApi() !*const Api {
    return api() catch return error.SkipZigTest;
}

test "exec, prepare, bind, and step over an in-memory database" {
    const a = try testApi();
    const db = try Database.open(a, testing.allocator, ":memory:", .{});
    defer db.close();
    try db.execBatch("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, score REAL, data BLOB); -- schema\n");

    const insert = (try db.prepare("INSERT INTO t (name, score, data) VALUES (?, ?, ?)", null)).?;
    defer insert.finalize();
    try testing.expectEqual(@as(usize, 3), insert.parameterCount());
    try insert.bind(1, .{ .text = "ada" });
    try insert.bind(2, .{ .float = 9.5 });
    try insert.bind(3, .{ .blob = "\x00\x01" });
    try testing.expect(!try insert.step());
    try testing.expectEqual(@as(i64, 1), db.changes());
    try testing.expectEqual(@as(i64, 1), db.lastInsertRowId());
    insert.reset();
    insert.clearBindings();
    try insert.bind(1, .{ .text = "bob" });
    try testing.expect(!try insert.step());

    const select = (try db.prepare("SELECT id, name, score, data FROM t WHERE id = :id", null)).?;
    defer select.finalize();
    const index = (try select.parameterIndex(testing.allocator, ":id")).?;
    try select.bind(index, .{ .integer = 2 });
    try testing.expect(try select.step());
    try testing.expectEqual(@as(usize, 4), select.columnCount());
    try testing.expectEqualStrings("name", select.columnName(1));
    try testing.expectEqual(Column{ .integer = 2 }, select.column(0));
    try testing.expectEqualStrings("bob", select.column(1).text);
    try testing.expectEqual(Column.null, select.column(2));
    try testing.expect(!try select.step());
}

test "a bad statement reports SQLITE_ERROR with SQLite's message" {
    const a = try testApi();
    const db = try Database.open(a, testing.allocator, ":memory:", .{});
    defer db.close();
    try testing.expectError(error.Sqlite, db.prepare("SELEC 1", null));
    const failure = db.lastError();
    try testing.expectEqualStrings("SQLite3::SQLException", exceptionClass(failure.code));
    try testing.expect(std.mem.indexOf(u8, failure.message, "syntax error") != null);
}

test "a constraint violation fails the step" {
    const a = try testApi();
    const db = try Database.open(a, testing.allocator, ":memory:", .{});
    defer db.close();
    try db.execBatch("CREATE TABLE u (k TEXT UNIQUE); INSERT INTO u VALUES ('x');");
    try testing.expectError(error.Sqlite, db.execBatch("INSERT INTO u VALUES ('x')"));
    try testing.expectEqualStrings("SQLite3::ConstraintException", exceptionClass(db.lastError().code));
}

test "opening a missing database read-only fails" {
    const a = try testApi();
    try testing.expectError(error.CantOpen, Database.open(a, testing.allocator, "/nonexistent-dir/fola.db", .{ .readonly = true }));
}

test "prepare returns null for an empty statement and splits the tail" {
    const a = try testApi();
    const db = try Database.open(a, testing.allocator, ":memory:", .{});
    defer db.close();
    try testing.expectEqual(@as(?Statement, null), try db.prepare("  -- nothing\n", null));
    var rest: []const u8 = undefined;
    const stmt = (try db.prepare("SELECT 1; SELECT 2", &rest)).?;
    stmt.finalize();
    try testing.expectEqualStrings(" SELECT 2", rest);
}
