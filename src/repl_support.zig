//! Presentation and discovery for the interactive shell; never evaluates input.
const std = @import("std");
const fola = @import("fola");
const Value = fola.value.Value;
const Environment = fola.env.Environment;

const commands = [_][]const u8{ "help", "inspect", "load", "require", "puts", "print", "p", "exit", "quit" };
const constants = [_][]const u8{ "String", "Array", "Hash", "Integer", "Float", "Object", "Class", "Module", "NilClass", "TrueClass", "FalseClass" };
const keywords = [_][]const u8{ "def", "end", "class", "module", "if", "else", "elsif", "unless", "while", "until", "do", "return", "yield", "begin", "rescue", "ensure", "raise", "true", "false", "nil", "self", "then", "case", "when", "for", "in", "break", "next", "and", "or", "not" };

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Returned strings borrow the environment or static tables; list storage is owned.
pub fn completions(allocator: std.mem.Allocator, env: *Environment, before: []const u8, prefix: []const u8) !std.ArrayList([]const u8) {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(allocator);
    const context = std.mem.trim(u8, before, " \t");
    if (std.mem.endsWith(u8, context, ".")) {
        var start = context.len - 1;
        while (start > 0 and (std.ascii.isAlphanumeric(context[start - 1]) or context[start - 1] == '_')) : (start -= 1) {}
        const receiver_name = context[start .. context.len - 1];
        if (env.get(receiver_name) orelse env.getConstant(receiver_name)) |receiver| {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const methods = try fola.eval.evalMethodsList(receiver, arena.allocator());
            for (methods.array.items) |method| try names.put(allocator, method.symbol, {});
        }
    } else {
        inline for (.{ commands, constants, keywords }) |group| for (group) |name| {
            try names.put(allocator, name, {});
        };
        var vars = env.vars.keyIterator();
        while (vars.next()) |name| try names.put(allocator, name.*, {});
        var funcs = env.functions.keyIterator();
        while (funcs.next()) |name| try names.put(allocator, name.*, {});
        var consts = env.constants.keyIterator();
        while (consts.next()) |name| try names.put(allocator, name.*, {});
    }
    var result: std.ArrayList([]const u8) = .empty;
    errdefer result.deinit(allocator);
    var it = names.keyIterator();
    while (it.next()) |name| if (std.mem.startsWith(u8, name.*, prefix)) {
        try result.append(allocator, name.*);
    };
    std.mem.sort([]const u8, result.items, {}, less);
    return result;
}

pub fn help(writer: *std.Io.Writer, env: *Environment, topic: []const u8, allocator: std.mem.Allocator) !void {
    if (topic.len == 0) return writer.writeAll(
        "REPL commands:\n  help [Type or variable]  Show available methods\n  inspect expression      Inspect a value and its fields\n  load \"file.fola\"        Evaluate a file (each time)\n  exit                    Leave the shell\nTab completes variables, constants and methods; receiver.Tab lists methods.\n",
    );
    var empty_array: fola.value.Array = .empty;
    var empty_hash: fola.value.Hash = .{};
    const sample: ?Value = if (std.mem.eql(u8, topic, "String")) .{ .string = "" } else if (std.mem.eql(u8, topic, "Array")) .{ .array = &empty_array } else if (std.mem.eql(u8, topic, "Hash")) .{ .hash = &empty_hash } else env.get(topic) orelse env.getConstant(topic);
    if (sample) |value| {
        // Method discovery only examines the tag for native collections.
        const methods = try fola.eval.evalMethodsList(value, allocator);
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(allocator);
        for (methods.array.items) |method| try names.append(allocator, method.symbol);
        if (value == .class) {
            var cls: ?*fola.value.Class = value.class;
            while (cls) |c| : (cls = c.superclass) {
                var it = c.methods.keyIterator();
                while (it.next()) |name| try names.append(allocator, name.*);
            }
        }
        std.mem.sort([]const u8, names.items, {}, less);
        try writer.print("{s} methods:\n", .{topic});
        for (names.items) |name| try writer.print("  {s}\n", .{name});
    } else try writer.print("No help for '{s}'. Use help for REPL commands.\n", .{topic});
}

/// A small tolerant lexer: incomplete strings and expressions remain editable.
pub fn highlight(writer: *std.Io.Writer, source: []const u8) !void {
    var i: usize = 0;
    while (i < source.len) {
        const start = i;
        const c = source[i];
        i += 1;
        var color: []const u8 = "";
        if (c == '#') {
            while (i < source.len and source[i] != '\n') : (i += 1) {}
            color = "\x1b[90m";
        } else if (c == '"' or c == '\'') {
            while (i < source.len) {
                const next = source[i];
                i += 1;
                if (next == '\\' and i < source.len) i += 1 else if (next == c) break;
            }
            color = "\x1b[32m";
        } else if (std.ascii.isDigit(c)) {
            while (i < source.len and (std.ascii.isAlphanumeric(source[i]) or source[i] == '_' or source[i] == '.')) : (i += 1) {}
            color = "\x1b[36m";
        } else if (std.ascii.isAlphabetic(c) or c == '_') {
            while (i < source.len and (std.ascii.isAlphanumeric(source[i]) or source[i] == '_' or source[i] == '?' or source[i] == '!')) : (i += 1) {}
            if (std.ascii.isUpper(c)) color = "\x1b[33m";
            for (keywords) |kw| if (std.mem.eql(u8, source[start..i], kw)) {
                color = "\x1b[35m";
                break;
            };
        }
        try writer.writeAll(color);
        try writer.writeAll(source[start..i]);
        if (color.len != 0) try writer.writeAll("\x1b[0m");
    }
}

pub fn pretty(writer: *std.Io.Writer, value: Value, allocator: std.mem.Allocator) !void {
    try render(writer, value, allocator, 0, false);
}

fn indent(writer: *std.Io.Writer, depth: usize) !void {
    for (0..depth * 2) |_| try writer.writeByte(' ');
}

fn render(writer: *std.Io.Writer, value: Value, allocator: std.mem.Allocator, depth: usize, compact: bool) error{ OutOfMemory, WriteFailed }!void {
    if (depth >= 8) return writer.writeAll("...");
    if (!compact and (value == .array or value == .hash or value == .object)) {
        var flat: std.Io.Writer.Allocating = .init(allocator);
        defer flat.deinit();
        try render(&flat.writer, value, allocator, depth, true);
        if (flat.written().len + depth * 2 <= 76) return writer.writeAll(flat.written());
    }
    switch (value) {
        .string => |s| {
            try writer.writeByte('"');
            for (s) |c| switch (c) {
                '"' => try writer.writeAll("\\\""),
                '\\' => try writer.writeAll("\\\\"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                0...8, 11, 12, 14...31, 127 => try writer.print("\\x{x:0>2}", .{c}),
                else => try writer.writeByte(c),
            };
            try writer.writeByte('"');
        },
        .array, .hash, .object => {
            const count = switch (value) {
                .array => |a| a.items.len,
                .hash => |h| h.entries.count(),
                .object => |o| o.ivars.count(),
                else => unreachable,
            };
            if (value == .object) try writer.print("#<{s}", .{value.object.class.name}) else try writer.writeByte(if (value == .array) '[' else '{');
            var index: usize = 0;
            var hash_it = if (value == .hash) value.hash.entries.iterator() else undefined;
            var obj_it = if (value == .object) value.object.ivars.iterator() else undefined;
            while (index < count) : (index += 1) {
                if (index > 0) try writer.writeAll(if (compact) ", " else ",");
                if (!compact) {
                    try writer.writeByte('\n');
                    try indent(writer, depth + 1);
                }
                if (value == .array) {
                    try render(writer, value.array.items[index], allocator, depth + 1, compact);
                } else if (value == .hash) {
                    const entry = hash_it.next().?;
                    try render(writer, fola.hash.decodeKey(entry.key_ptr.*), allocator, depth + 1, compact);
                    try writer.writeAll(" => ");
                    try render(writer, entry.value_ptr.*, allocator, depth + 1, compact);
                } else {
                    const entry = obj_it.next().?;
                    if (compact and index == 0) try writer.writeByte(' ');
                    try writer.print("{s}=", .{entry.key_ptr.*});
                    try render(writer, entry.value_ptr.*, allocator, depth + 1, compact);
                }
            }
            if (!compact and count > 0) {
                try writer.writeByte('\n');
                try indent(writer, depth);
            }
            try writer.writeByte(switch (value) {
                .array => ']',
                .hash => '}',
                else => '>',
            });
        },
        else => try fola.eval.writeInspectValue(writer, value, allocator),
    }
}

test "REPL highlighting tolerates incomplete strings and resets colors" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try highlight(&output.writer, "if String == 42 # comment");
    try std.testing.expectEqualStrings("\x1b[35mif\x1b[0m \x1b[33mString\x1b[0m == \x1b[36m42\x1b[0m \x1b[90m# comment\x1b[0m", output.written());
    output.clearRetainingCapacity();
    try highlight(&output.writer, "\"unfinished");
    try std.testing.expectEqualStrings("\x1b[32m\"unfinished\x1b[0m", output.written());
}

test "REPL completion discovers bindings and receiver methods without evaluation" {
    const allocator = std.testing.allocator;
    var env = Environment.init(allocator, null);
    defer env.deinit();
    try env.set("greeting", .{ .string = "hello" });
    try env.setConstant("GREETING", .{ .integer = 1 });
    var vars = try completions(allocator, &env, "", "gree");
    defer vars.deinit(allocator);
    try std.testing.expectEqualStrings("greeting", vars.items[0]);
    var consts = try completions(allocator, &env, "", "GREE");
    defer consts.deinit(allocator);
    try std.testing.expectEqualStrings("GREETING", consts.items[0]);
    var methods = try completions(allocator, &env, "greeting.", "upcase");
    defer methods.deinit(allocator);
    try std.testing.expect(methods.items.len > 0);
    try std.testing.expectEqualStrings("upcase", methods.items[0]);
    var unknown = try completions(allocator, &env, "side_effect().", "");
    defer unknown.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), unknown.items.len);
}

test "REPL pretty printing escapes strings, wraps collections and bounds cycles" {
    const allocator = std.testing.allocator;
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try pretty(&output.writer, .{ .string = "a\n\"\\\x1b" }, allocator);
    try std.testing.expectEqualStrings("\"a\\n\\\"\\\\\\x1b\"", output.written());
    output.clearRetainingCapacity();
    var list: fola.value.Array = .empty;
    defer list.deinit(allocator);
    for (0..30) |_| try list.append(allocator, .{ .integer = 123 });
    try pretty(&output.writer, .{ .array = &list }, allocator);
    try std.testing.expect(std.mem.startsWith(u8, output.written(), "[\n  123,"));
    output.clearRetainingCapacity();
    list.clearRetainingCapacity();
    try list.append(allocator, .{ .array = &list });
    try pretty(&output.writer, .{ .array = &list }, allocator);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "...") != null);
}
