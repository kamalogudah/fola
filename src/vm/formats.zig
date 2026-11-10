//! Small, allocation-backed YAML, CSV and INI codecs for the runtime.
const std = @import("std");
const value = @import("value");
const array = @import("array.zig");
const hash = @import("hash.zig");
const json = @import("json.zig");
const Allocator = std.mem.Allocator;
const Value = value.Value;

/// `InvalidFormat`: the input isn't valid YAML, CSV or INI. `UnsupportedValue`:
/// a value with no YAML or CSV form. The evaluator raises `ArgumentError` for
/// both.
pub const Error = error{ OutOfMemory, InvalidFormat, UnsupportedValue, WriteFailed };

fn put(table: *value.Hash, allocator: Allocator, key: []const u8, item: Value) Error!void {
    _ = hash.set(table, allocator, .{ .string = key }, item) catch return error.OutOfMemory;
}

fn append(list: *value.Array, allocator: Allocator, item: Value) Error!void {
    list.append(allocator, item) catch return error.OutOfMemory;
}

fn trimmed(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r");
}

/// RFC 4180-style records: quoted fields may contain commas, quotes and newlines.
pub fn parseCsv(allocator: Allocator, source: []const u8) Error!Value {
    const rows = array.create(allocator) catch return error.OutOfMemory;
    if (source.len == 0) return .{ .array = rows };
    var row = array.create(allocator) catch return error.OutOfMemory;
    var field: std.Io.Writer.Allocating = .init(allocator);
    defer field.deinit();
    var quoted = false;
    var closed = false;
    var started = false;
    var i: usize = 0;
    while (i < source.len) : (i += 1) {
        const c = source[i];
        if (quoted) {
            if (c == '"') {
                if (i + 1 < source.len and source[i + 1] == '"') {
                    field.writer.writeByte('"') catch return error.OutOfMemory;
                    i += 1;
                } else {
                    quoted = false;
                    closed = true;
                }
            } else field.writer.writeByte(c) catch return error.OutOfMemory;
            continue;
        }
        if (c == '"' and !started and !closed) {
            quoted = true;
            started = true;
        } else if (c == ',') {
            try append(row, allocator, .{ .string = allocator.dupe(u8, field.written()) catch return error.OutOfMemory });
            field.clearRetainingCapacity();
            started = false;
            closed = false;
        } else if (c == '\n' or c == '\r') {
            if (c == '\r' and i + 1 < source.len and source[i + 1] == '\n') i += 1;
            if (started or closed or row.items.len != 0)
                try append(row, allocator, .{ .string = allocator.dupe(u8, field.written()) catch return error.OutOfMemory });
            try append(rows, allocator, .{ .array = row });
            row = array.create(allocator) catch return error.OutOfMemory;
            field.clearRetainingCapacity();
            started = false;
            closed = false;
        } else {
            if (closed or c == '"') return error.InvalidFormat;
            field.writer.writeByte(c) catch return error.OutOfMemory;
            started = true;
        }
    }
    if (quoted) return error.InvalidFormat;
    if (started or closed or row.items.len > 0) {
        try append(row, allocator, .{ .string = allocator.dupe(u8, field.written()) catch return error.OutOfMemory });
        try append(rows, allocator, .{ .array = row });
    }
    return .{ .array = rows };
}

/// `CSV.generate(rows)`: one line per row of an Array of row Arrays, fields
/// joined by `,`. Fields must be Strings, Symbols or nil (written empty); a
/// field is quoted, with `"` doubled, when it contains a comma, quote or line
/// break.
pub fn generateCsv(allocator: Allocator, data: Value) Error![]const u8 {
    const rows = switch (data) {
        .array => |a| a.items,
        else => return error.UnsupportedValue,
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for (rows) |row| {
        const fields = switch (row) {
            .array => |a| a.items,
            else => return error.UnsupportedValue,
        };
        for (fields, 0..) |field, i| {
            if (i > 0) out.writer.writeByte(',') catch return error.OutOfMemory;
            const s = switch (field) {
                .string, .symbol => |s| s,
                .nil => "",
                else => return error.UnsupportedValue,
            };
            const quote = std.mem.indexOfAny(u8, s, ",\"\r\n") != null or (fields.len == 1 and s.len == 0);
            if (quote) out.writer.writeByte('"') catch return error.OutOfMemory;
            for (s) |c| {
                if (c == '"') out.writer.writeByte('"') catch return error.OutOfMemory;
                out.writer.writeByte(c) catch return error.OutOfMemory;
            }
            if (quote) out.writer.writeByte('"') catch return error.OutOfMemory;
        }
        out.writer.writeByte('\n') catch return error.OutOfMemory;
    }
    return allocator.dupe(u8, out.written()) catch return error.OutOfMemory;
}

/// INI keys outside a section are stored at the top level; named sections
/// become nested hashes. Values remain strings, including numeric-looking ones.
pub fn parseIni(allocator: Allocator, source: []const u8) Error!Value {
    const root = hash.create(allocator) catch return error.OutOfMemory;
    var section = root;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = trimmed(raw);
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            if (line[line.len - 1] != ']') return error.InvalidFormat;
            const name = trimmed(line[1 .. line.len - 1]);
            if (name.len == 0) return error.InvalidFormat;
            const existing = hash.get(root, allocator, .{ .string = name }) catch return error.OutOfMemory;
            if (existing) |item| {
                section = switch (item) {
                    .hash => |table| table,
                    else => return error.InvalidFormat,
                };
            } else {
                section = hash.create(allocator) catch return error.OutOfMemory;
                try put(root, allocator, name, .{ .hash = section });
            }
            continue;
        }
        const at = std.mem.indexOfAny(u8, line, "=:") orelse return error.InvalidFormat;
        const key = trimmed(line[0..at]);
        if (key.len == 0) return error.InvalidFormat;
        try put(section, allocator, key, .{ .string = trimmed(line[at + 1 ..]) });
    }
    return .{ .hash = root };
}

const Line = struct { indent: usize, text: []const u8 };

/// `YAML.parse(text)`: the block-style subset of YAML (mappings,
/// sequences and scalars) as Hashes, Arrays and scalars.
pub fn parseYaml(allocator: Allocator, source: []const u8) Error!Value {
    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(allocator);
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |raw| {
        const no_cr = std.mem.trimEnd(u8, raw, "\r");
        const text = trimmed(no_cr);
        if (text.len == 0 or text[0] == '#' or std.mem.eql(u8, text, "---") or std.mem.eql(u8, text, "...")) continue;
        const indent = no_cr.len - std.mem.trimStart(u8, no_cr, " ").len;
        if (indent < no_cr.len and no_cr[indent] == '\t') return error.InvalidFormat;
        lines.append(allocator, .{ .indent = indent, .text = text }) catch return error.OutOfMemory;
    }
    if (lines.items.len == 0) return .{ .nil = {} };
    if (!std.mem.startsWith(u8, lines.items[0].text, "- ") and
        !std.mem.eql(u8, lines.items[0].text, "-") and
        yamlMapColon(lines.items[0].text) == null)
    {
        if (lines.items.len != 1) return error.InvalidFormat;
        return yamlScalar(allocator, lines.items[0].text);
    }
    var index: usize = 0;
    const result = try yamlBlock(allocator, lines.items, &index, lines.items[0].indent, 0);
    if (index != lines.items.len) return error.InvalidFormat;
    return result;
}

fn yamlBlock(allocator: Allocator, lines: []const Line, index: *usize, indent: usize, depth: usize) Error!Value {
    if (depth > 100) return error.InvalidFormat;
    const sequence = std.mem.startsWith(u8, lines[index.*].text, "- ") or std.mem.eql(u8, lines[index.*].text, "-");
    const list = if (sequence) array.create(allocator) catch return error.OutOfMemory else null;
    const table = if (!sequence) hash.create(allocator) catch return error.OutOfMemory else null;
    while (index.* < lines.len and lines[index.*].indent == indent) {
        const text = lines[index.*].text;
        if (sequence) {
            if (!(std.mem.startsWith(u8, text, "- ") or std.mem.eql(u8, text, "-"))) return error.InvalidFormat;
            const rest = if (text.len == 1) "" else trimmed(text[2..]);
            index.* += 1;
            const item = if (rest.len == 0)
                try yamlChild(allocator, lines, index, indent, depth)
            else if (yamlMapColon(rest) != null)
                try yamlSequenceMap(allocator, lines, index, indent, depth, rest)
            else
                try yamlScalar(allocator, rest);
            try append(list.?, allocator, item);
        } else {
            const at = yamlMapColon(text) orelse return error.InvalidFormat;
            if (at + 1 < text.len and text[at + 1] != ' ') return error.InvalidFormat;
            const raw_key = trimmed(text[0..at]);
            const key = if (raw_key.len > 0 and (raw_key[0] == '"' or raw_key[0] == '\'')) blk: {
                const parsed = try yamlScalar(allocator, raw_key);
                break :blk switch (parsed) {
                    .string => |s| s,
                    else => return error.InvalidFormat,
                };
            } else raw_key;
            if (key.len == 0) return error.InvalidFormat;
            const rest = trimmed(text[at + 1 ..]);
            index.* += 1;
            const item = if (rest.len != 0) try yamlScalar(allocator, rest) else try yamlChild(allocator, lines, index, indent, depth);
            try put(table.?, allocator, key, item);
        }
    }
    return if (sequence) .{ .array = list.? } else .{ .hash = table.? };
}

fn yamlSequenceMap(allocator: Allocator, lines: []const Line, index: *usize, indent: usize, depth: usize, first: []const u8) Error!Value {
    var group: std.ArrayList(Line) = .empty;
    defer group.deinit(allocator);
    group.append(allocator, .{ .indent = indent + 2, .text = first }) catch return error.OutOfMemory;
    while (index.* < lines.len and lines[index.*].indent > indent) : (index.* += 1) {
        group.append(allocator, lines[index.*]) catch return error.OutOfMemory;
    }
    var local: usize = 0;
    const result = try yamlBlock(allocator, group.items, &local, indent + 2, depth + 1);
    if (local != group.items.len) return error.InvalidFormat;
    return result;
}

fn yamlMapColon(text: []const u8) ?usize {
    var quote: u8 = 0;
    var escaped = false;
    for (text, 0..) |c, i| {
        if (quote != 0) {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\' and quote == '"') {
                escaped = true;
                continue;
            }
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == ':' and (i + 1 == text.len or text[i + 1] == ' ')) return i;
    }
    return null;
}

fn yamlChild(allocator: Allocator, lines: []const Line, index: *usize, indent: usize, depth: usize) Error!Value {
    if (index.* < lines.len and lines[index.*].indent > indent)
        return yamlBlock(allocator, lines, index, lines[index.*].indent, depth + 1);
    return .{ .nil = {} };
}

fn yamlScalar(allocator: Allocator, raw: []const u8) Error!Value {
    if (raw.len > 0 and (raw[0] == '[' or raw[0] == '{')) {
        var pos: usize = 0;
        const result = try yamlFlow(allocator, raw, &pos, 0);
        const rest = trimmed(raw[pos..]);
        if (rest.len != 0 and rest[0] != '#') return error.InvalidFormat;
        return result;
    }
    if (std.mem.eql(u8, raw, "null") or std.mem.eql(u8, raw, "~")) return .{ .nil = {} };
    if (std.mem.eql(u8, raw, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, raw, "false")) return .{ .boolean = false };
    if (raw[0] == '"') {
        var failure: json.Failure = .{};
        return json.parse(allocator, raw, .{}, &failure) catch return error.InvalidFormat;
    }
    if (raw[0] == '\'') {
        if (raw.len < 2 or raw[raw.len - 1] != '\'') return error.InvalidFormat;
        const body = raw[1 .. raw.len - 1];
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var i: usize = 0;
        while (i < body.len) : (i += 1) {
            if (body[i] == '\'') {
                if (i + 1 >= body.len or body[i + 1] != '\'') return error.InvalidFormat;
                i += 1;
            }
            out.writer.writeByte(body[i]) catch return error.OutOfMemory;
        }
        return .{ .string = allocator.dupe(u8, out.written()) catch return error.OutOfMemory };
    }
    if (std.fmt.parseInt(i64, raw, 10)) |n| return .{ .integer = n } else |_| {}
    if (std.mem.indexOfAny(u8, raw, ".eE") != null) {
        if (std.fmt.parseFloat(f64, raw)) |n| return .{ .float = n } else |_| {}
    }
    const comment = std.mem.indexOf(u8, raw, " #") orelse raw.len;
    return .{ .string = trimmed(raw[0..comment]) };
}

/// A flow collection on one line (`[a, "b", ~]`, `{one: x, other: [1, 2]}`)
/// or one of its items, starting at `pos.*`; `pos.*` ends past it.
fn yamlFlow(allocator: Allocator, text: []const u8, pos: *usize, depth: usize) Error!Value {
    if (depth > 100) return error.InvalidFormat;
    yamlFlowSpaces(text, pos);
    if (pos.* >= text.len) return error.InvalidFormat;
    switch (text[pos.*]) {
        '[' => {
            pos.* += 1;
            const list = array.create(allocator) catch return error.OutOfMemory;
            while (true) {
                yamlFlowSpaces(text, pos);
                if (pos.* >= text.len) return error.InvalidFormat;
                if (text[pos.*] == ']') break;
                try append(list, allocator, try yamlFlow(allocator, text, pos, depth + 1));
                if (!try yamlFlowNext(text, pos, ']')) break;
            }
            pos.* += 1;
            return .{ .array = list };
        },
        '{' => {
            pos.* += 1;
            const table = hash.create(allocator) catch return error.OutOfMemory;
            while (true) {
                yamlFlowSpaces(text, pos);
                if (pos.* >= text.len) return error.InvalidFormat;
                if (text[pos.*] == '}') break;
                const key = switch (try yamlFlowAtom(allocator, text, pos, true)) {
                    .string => |k| k,
                    else => return error.InvalidFormat,
                };
                if (key.len == 0) return error.InvalidFormat;
                yamlFlowSpaces(text, pos);
                const item: Value = if (pos.* < text.len and text[pos.*] == ':') blk: {
                    pos.* += 1;
                    yamlFlowSpaces(text, pos);
                    if (pos.* < text.len and (text[pos.*] == ',' or text[pos.*] == '}')) break :blk .{ .nil = {} };
                    break :blk try yamlFlow(allocator, text, pos, depth + 1);
                } else .{ .nil = {} };
                try put(table, allocator, key, item);
                if (!try yamlFlowNext(text, pos, '}')) break;
            }
            pos.* += 1;
            return .{ .hash = table };
        },
        else => return yamlFlowAtom(allocator, text, pos, false),
    }
}

fn yamlFlowSpaces(text: []const u8, pos: *usize) void {
    while (pos.* < text.len and (text[pos.*] == ' ' or text[pos.*] == '\t')) pos.* += 1;
}

/// After a flow item: past a `,` (true, more may follow), or at `close`
/// (false); anything else is malformed.
fn yamlFlowNext(text: []const u8, pos: *usize, close: u8) Error!bool {
    yamlFlowSpaces(text, pos);
    if (pos.* >= text.len) return error.InvalidFormat;
    if (text[pos.*] == ',') {
        pos.* += 1;
        return true;
    }
    if (text[pos.*] == close) return false;
    return error.InvalidFormat;
}

/// A quoted or plain scalar inside a flow collection. A plain one ends at
/// `,`, `]` or `}`, and, as a mapping key, at a `:` followed by a space or
/// the end of the entry.
fn yamlFlowAtom(allocator: Allocator, text: []const u8, pos: *usize, key: bool) Error!Value {
    const start = pos.*;
    if (text[start] == '"' or text[start] == '\'') {
        const quote = text[start];
        var i = start + 1;
        while (i < text.len) : (i += 1) {
            if (quote == '"' and text[i] == '\\') {
                i += 1;
                continue;
            }
            if (text[i] != quote) continue;
            // `''` is an escaped quote inside a single-quoted scalar.
            if (quote == '\'' and i + 1 < text.len and text[i + 1] == '\'') {
                i += 1;
                continue;
            }
            break;
        }
        if (i >= text.len) return error.InvalidFormat;
        pos.* = i + 1;
        return yamlScalar(allocator, text[start..pos.*]);
    }
    var i = start;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == ',' or c == ']' or c == '}') break;
        if (key and c == ':' and (i + 1 == text.len or text[i + 1] == ' ' or text[i + 1] == ',' or text[i + 1] == '}')) break;
    }
    pos.* = i;
    const plain = trimmed(text[start..i]);
    if (plain.len == 0) return .{ .nil = {} };
    // Keys stay text, as block mapping keys do.
    if (key) return .{ .string = plain };
    return yamlScalar(allocator, plain);
}

/// `YAML.generate(data)`: block-style YAML for a Hash, Array or scalar.
pub fn generateYaml(allocator: Allocator, data: Value) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try yamlWrite(&out.writer, data, 0);
    return allocator.dupe(u8, out.written()) catch return error.OutOfMemory;
}

fn yamlWrite(writer: *std.Io.Writer, data: Value, indent: usize) Error!void {
    if (indent > 200) return error.UnsupportedValue;
    switch (data) {
        .array => |list| {
            if (list.items.len == 0) return writer.writeAll("[]\n");
            for (list.items) |item| {
                for (0..indent) |_| try writer.writeByte(' ');
                try writer.writeByte('-');
                if (isContainer(item)) {
                    try writer.writeByte('\n');
                    try yamlWrite(writer, item, indent + 2);
                } else {
                    try writer.writeByte(' ');
                    try yamlAtom(writer, item);
                    try writer.writeByte('\n');
                }
            }
        },
        .hash => |table| {
            if (table.entries.count() == 0) return writer.writeAll("{}\n");
            var it = table.entries.iterator();
            while (it.next()) |entry| {
                const key = hash.decodeKey(entry.key_ptr.*);
                const name = switch (key) {
                    .string, .symbol => |s| s,
                    else => return error.UnsupportedValue,
                };
                for (0..indent) |_| try writer.writeByte(' ');
                try json.writeQuoted(writer, name);
                try writer.writeByte(':');
                const item = entry.value_ptr.*;
                if (isContainer(item)) {
                    try writer.writeByte('\n');
                    try yamlWrite(writer, item, indent + 2);
                } else {
                    try writer.writeByte(' ');
                    try yamlAtom(writer, item);
                    try writer.writeByte('\n');
                }
            }
        },
        else => {
            try yamlAtom(writer, data);
            try writer.writeByte('\n');
        },
    }
}

fn isContainer(item: Value) bool {
    return switch (item) {
        .array => |list| list.items.len != 0,
        .hash => |table| table.entries.count() != 0,
        else => false,
    };
}

fn yamlAtom(writer: *std.Io.Writer, item: Value) Error!void {
    switch (item) {
        .nil => try writer.writeAll("null"),
        .boolean => |b| try writer.writeAll(if (b) "true" else "false"),
        .integer => |n| try writer.print("{d}", .{n}),
        .float => |n| try json.writeRubyFloat(writer, n),
        .string, .symbol => |s| try json.writeQuoted(writer, s),
        .array => try writer.writeAll("[]"),
        .hash => try writer.writeAll("{}"),
        else => return error.UnsupportedValue,
    }
}

test "CSV quoted fields, CRLF, empty fields and round trip" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const parsed = try parseCsv(alloc, "name,note,empty\r\nAda,\"one,\"\"two\"\"\nthree\",\r\n");
    const rows = parsed.array.items;
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("one,\"two\"\nthree", rows[1].array.items[1].string);
    try std.testing.expectEqualStrings("", rows[1].array.items[2].string);
    const generated = try generateCsv(alloc, parsed);
    const again = try parseCsv(alloc, generated);
    try std.testing.expect(parsed.equals(again));
    const blanks = try parseCsv(alloc, "\n\"\"\n");
    try std.testing.expectEqual(@as(usize, 0), blanks.array.items[0].array.items.len);
    try std.testing.expectEqual(@as(usize, 1), blanks.array.items[1].array.items.len);
    try std.testing.expect(blanks.equals(try parseCsv(alloc, try generateCsv(alloc, blanks))));
    try std.testing.expectError(error.InvalidFormat, parseCsv(alloc, "\"unclosed"));
    try std.testing.expectError(error.InvalidFormat, parseCsv(alloc, "\"x\"oops"));
}

test "YAML scalars, mappings, sequences and round trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try parseYaml(a, "name: 'Ada'\nactive: true\ncount: 2\nitems:\n  - one\n  - 3\nempty: []\n");
    const text = try generateYaml(a, parsed);
    const again = try parseYaml(a, text);
    try std.testing.expect(parsed.equals(again));
    const scalar = try parseYaml(a, try generateYaml(a, .{ .string = "a:b" }));
    try std.testing.expectEqualStrings("a:b", scalar.string);
    const special = hash.create(a) catch unreachable;
    try put(special, a, "a:b", .{ .string = "true" });
    try std.testing.expect((try parseYaml(a, try generateYaml(a, .{ .hash = special }))).equals(.{ .hash = special }));
    const mapped_list = try parseYaml(a, "- name: Ada\n  age: 3\n- name: Bob\n  age: 4\n");
    try std.testing.expectEqual(@as(usize, 2), mapped_list.array.items.len);
    try std.testing.expect(mapped_list.equals(try parseYaml(a, try generateYaml(a, mapped_list))));
    try std.testing.expectError(error.InvalidFormat, parseYaml(a, "x:\n  - one\n y: two\n"));
}

test "YAML flow sequences and mappings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try parseYaml(a, "names: [~, Jan, \"Feb, ok\", 'it''s', 3, 1.5, true]\nempty: []\nmap: {one: x, \"other\": [1, [2]], at: 12:30, none:}\ntrailing: [a, b, ] # comment\n");
    const names = (try hash.get(parsed.hash, a, .{ .string = "names" })).?.array.items;
    try std.testing.expectEqual(@as(usize, 7), names.len);
    try std.testing.expect(names[0] == .nil);
    try std.testing.expectEqualStrings("Jan", names[1].string);
    try std.testing.expectEqualStrings("Feb, ok", names[2].string);
    try std.testing.expectEqualStrings("it's", names[3].string);
    try std.testing.expectEqual(@as(i64, 3), names[4].integer);
    try std.testing.expectEqual(@as(f64, 1.5), names[5].float);
    try std.testing.expect(names[6].boolean);
    try std.testing.expectEqual(@as(usize, 0), (try hash.get(parsed.hash, a, .{ .string = "empty" })).?.array.items.len);
    const map = (try hash.get(parsed.hash, a, .{ .string = "map" })).?.hash;
    try std.testing.expectEqualStrings("x", (try hash.get(map, a, .{ .string = "one" })).?.string);
    try std.testing.expectEqual(@as(usize, 2), (try hash.get(map, a, .{ .string = "other" })).?.array.items.len);
    try std.testing.expectEqualStrings("12:30", (try hash.get(map, a, .{ .string = "at" })).?.string);
    try std.testing.expect((try hash.get(map, a, .{ .string = "none" })).? == .nil);
    try std.testing.expectEqual(@as(usize, 2), (try hash.get(parsed.hash, a, .{ .string = "trailing" })).?.array.items.len);
    // As a sequence item, and round-tripped through generateYaml.
    const items = try parseYaml(a, "- [1, 2]\n- {a: b}\n");
    try std.testing.expect(items.equals(try parseYaml(a, try generateYaml(a, items))));
    for ([_][]const u8{ "x: [a, b\n", "x: {a: b\n", "x: [a] trailing\n", "x: [a b, ]]\n", "x: {: v}\n" }) |bad| {
        try std.testing.expectError(error.InvalidFormat, parseYaml(a, bad));
    }
}

test "INI comments, global keys, sections and values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try parseIni(a, "; comment\ntitle = Demo\n[server]\nport=8080\n[server]\nhost: localhost\n");
    const title = (try hash.get(parsed.hash, a, .{ .string = "title" })).?;
    try std.testing.expectEqualStrings("Demo", title.string);
    const server = (try hash.get(parsed.hash, a, .{ .string = "server" })).?;
    const port = (try hash.get(server.hash, a, .{ .string = "port" })).?;
    try std.testing.expectEqualStrings("8080", port.string);
    const host = (try hash.get(server.hash, a, .{ .string = "host" })).?;
    try std.testing.expectEqualStrings("localhost", host.string);
    try std.testing.expectError(error.InvalidFormat, parseIni(a, "[broken\n"));
}
