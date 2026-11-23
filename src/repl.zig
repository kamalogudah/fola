//! Interactive shell. Prism decides whether a submission needs another line;
//! the same runtime environment is used for every completed submission.
const std = @import("std");
const fola = @import("fola");
const prism = fola.prism;
const ast = fola.ast;
const translator = fola.translator;
const eval = fola.eval;
const Environment = fola.env.Environment;
const support = @import("repl_support.zig");
const editing = @import("repl_readline.zig");

extern "c" fn readline(prompt: [*:0]const u8) ?[*:0]u8;
extern "c" fn add_history(line: [*:0]const u8) void;
extern "c" fn read_history(path: [*:0]const u8) c_int;
extern "c" fn write_history(path: [*:0]const u8) c_int;
extern "c" fn stifle_history(max: c_int) void;
extern "c" fn isatty(fd: c_int) c_int;
extern "c" fn free(ptr: ?*anyopaque) void;

pub fn run(init: std.process.Init, allocator: std.mem.Allocator, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    var tree = ast.Ast.init(allocator);
    defer tree.deinit();
    var env = Environment.init(allocator, null);
    defer env.deinit();
    env.io = init.io;
    env.environ = init.environ_map;
    env.home_dir = init.environ_map.get("HOME");
    env.tmp_dir = init.environ_map.get("TMPDIR");
    env.time_zone = init.environ_map.get("TZ");
    env.active_path = "(repl)";
    env.script_path = "(repl)";
    env.debugger_hook = eval.debuggerRepl;
    fola.loader.install(&env);

    const interactive = isatty(0) != 0;
    const term = init.environ_map.get("TERM") orelse "dumb";
    if (interactive) editing.install(&env, isatty(1) != 0 and !std.mem.eql(u8, term, "dumb") and init.environ_map.get("NO_COLOR") == null);
    defer if (interactive) editing.uninstall();
    const history_path = if (init.environ_map.get("FOLA_HISTFILE")) |path|
        try allocator.dupeZ(u8, path)
    else if (init.environ_map.get("HOME")) |home|
        try std.fmt.allocPrintSentinel(allocator, "{s}/.fola_history", .{home}, 0)
    else
        null;
    defer if (history_path) |path| allocator.free(path);
    if (interactive) stifle_history(1000);
    if (interactive and history_path != null) _ = read_history(history_path.?);
    defer if (interactive and history_path != null) {
        _ = write_history(history_path.?);
    };

    var input_buffer: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &input_buffer);
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(allocator);

    while (true) {
        const line: []const u8 = if (interactive) blk: {
            try stdout.flush();
            const raw = readline(if (pending.items.len == 0) "fola> " else "...> ") orelse break;
            defer free(raw);
            break :blk try allocator.dupe(u8, std.mem.span(raw));
        } else blk: {
            const next = input.interface.takeDelimiter('\n') catch |err| {
                if (err == error.EndOfStream) break;
                return err;
            } orelse break;
            break :blk try allocator.dupe(u8, next);
        };
        defer allocator.free(line);
        if (pending.items.len == 0 and std.mem.trim(u8, line, " \t\r").len == 0) continue;
        // Store physical lines so multiline submissions can be recalled in
        // order after restarting. Save before evaluation: `exit` terminates
        // the process directly, bypassing Zig defers.
        if (interactive and std.mem.trim(u8, line, " \t\r").len != 0) {
            const entry = try allocator.dupeZ(u8, line);
            defer allocator.free(entry);
            add_history(entry);
            if (history_path) |path| {
                if (write_history(path) != 0) {
                    try stderr.print("Warning: could not save history to {s}\n", .{path});
                    try stderr.flush();
                }
            }
        }
        try pending.appendSlice(allocator, line);
        try pending.append(allocator, '\n');

        const status = try evaluate(allocator, &tree, &env, pending.items, stdout, stderr);
        if (status == .incomplete) continue;
        pending.clearRetainingCapacity();
        try stdout.flush();
        try stderr.flush();
    }
    if (pending.items.len != 0) {
        _ = try evaluateFinal(allocator, &tree, &env, pending.items, stdout, stderr);
    }
    try stdout.flush();
    try stderr.flush();
}

const Status = enum { complete, incomplete };

fn evaluate(allocator: std.mem.Allocator, tree: *ast.Ast, env: *Environment, source: []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !Status {
    return evaluateSource(allocator, tree, env, source, stdout, stderr, false);
}

fn evaluateFinal(allocator: std.mem.Allocator, tree: *ast.Ast, env: *Environment, source: []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !Status {
    return evaluateSource(allocator, tree, env, source, stdout, stderr, true);
}

fn evaluateSource(allocator: std.mem.Allocator, tree: *ast.Ast, env: *Environment, source: []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer, final: bool) !Status {
    const trimmed = std.mem.trim(u8, source, " \t\r\n");
    if (std.mem.eql(u8, trimmed, "help") or std.mem.startsWith(u8, trimmed, "help ")) {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        try support.help(stdout, env, std.mem.trim(u8, trimmed[4..], " \t"), scratch.allocator());
        return .complete;
    }
    const expression = if (std.mem.startsWith(u8, trimmed, "inspect ")) trimmed[8..] else source;
    // Prism parses each submission independently. Seed its local table with
    // existing bindings so a later `x` remains a local read, not a call.
    var parse_source: std.ArrayList(u8) = .empty;
    defer parse_source.deinit(allocator);
    var previous_locals: usize = 0;
    var keys = env.vars.keyIterator();
    while (keys.next()) |name| {
        try parse_source.appendSlice(allocator, name.*);
        try parse_source.appendSlice(allocator, " = nil\n");
        previous_locals += 1;
    }
    try parse_source.appendSlice(allocator, expression);
    const owned_source = try parse_source.toOwnedSlice(allocator);
    // AST locations and literal slices can refer to source after parsing.
    const arena = prism.pm_arena_new();
    defer prism.pm_arena_free(arena);
    var report = try prism.parseChecked(arena, owned_source, allocator);
    defer report.deinit(allocator);
    if (!report.success()) {
        defer allocator.free(owned_source);
        if (!final and canContinue(report, owned_source)) return .incomplete;
        for (report.errors) |diag| try stderr.print("(repl): {s}\n", .{diag.message});
        return .complete;
    }

    var trans = translator.Translator.init(allocator, tree, owned_source);
    defer trans.deinit();
    trans.file_path = "(repl)";
    const root = translator.translate(&trans, report.root);
    if (trans.hasErrors()) {
        for (trans.errors.items) |diag| try stderr.print("(repl):{d}:{d}: {s}\n", .{ diag.line, diag.column, diag.message });
        return .complete;
    }
    if (root != .program) return .complete;
    for (root.program.statements[previous_locals..]) |statement| {
        const result = eval.eval(statement, env, allocator, stdout) catch |err| {
            defer env.pending_exception = .{ .nil = {} };
            if (err == error.ThreadKilled) return .complete;
            if (err == error.RaisedException and env.pending_exception == .object) {
                const object = env.pending_exception.object;
                const message: fola.value.Value = object.ivars.get("@message") orelse .{ .string = "unhandled exception" };
                try stderr.print("{s}: {s}\n", .{ object.class.name, if (message == .string) message.string else "unhandled exception" });
            } else try stderr.print("{s}\n", .{@errorName(err)});
            return .complete;
        };
        try stdout.writeAll("=> ");
        try support.pretty(stdout, result, allocator);
        try stdout.writeAll("\n");
    }
    return .complete;
}

fn canContinue(report: prism.ParseReport, source: []const u8) bool {
    if (!report.continuable) return false;
    // The bundled Prism version treats some malformed operator expressions
    // as continuable (e.g. `1 + * 2`). A missing operand before an existing
    // token cannot be repaired by appending another line.
    for (report.errors) |diag| {
        if (std.mem.startsWith(u8, diag.id, "expect_expression_after_") and
            diag.location.start < std.mem.trimEnd(u8, source, " \t\r\n").len)
            return false;
    }
    return true;
}

test "REPL evaluates expressions and keeps local bindings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tree = ast.Ast.init(allocator);
    defer tree.deinit();
    var env = Environment.init(allocator, null);
    defer env.deinit();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var errors: std.Io.Writer.Allocating = .init(allocator);
    defer errors.deinit();

    try std.testing.expectEqual(Status.complete, try evaluate(allocator, &tree, &env, "x = 5\n", &output.writer, &errors.writer));
    try std.testing.expectEqual(Status.complete, try evaluate(allocator, &tree, &env, "x + 3\n", &output.writer, &errors.writer));
    try std.testing.expectEqualStrings("=> 5\n=> 8\n", output.written());
    try std.testing.expectEqualStrings("", errors.written());
}

test "REPL waits for a complete method and recovers from syntax errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tree = ast.Ast.init(allocator);
    defer tree.deinit();
    var env = Environment.init(allocator, null);
    defer env.deinit();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var errors: std.Io.Writer.Allocating = .init(allocator);
    defer errors.deinit();

    try std.testing.expectEqual(Status.incomplete, try evaluate(allocator, &tree, &env, "def twice(x)\n", &output.writer, &errors.writer));
    try std.testing.expectEqual(Status.incomplete, try evaluate(allocator, &tree, &env, "def twice(x)\n  x * 2\n", &output.writer, &errors.writer));
    try std.testing.expectEqual(Status.complete, try evaluate(allocator, &tree, &env, "def twice(x)\n  x * 2\nend\n", &output.writer, &errors.writer));
    try std.testing.expectEqual(Status.complete, try evaluate(allocator, &tree, &env, "twice(7)\n", &output.writer, &errors.writer));
    try std.testing.expectEqual(Status.complete, try evaluate(allocator, &tree, &env, "1 + * 2\n", &output.writer, &errors.writer));
    try std.testing.expectEqual(Status.complete, try evaluate(allocator, &tree, &env, "4\n", &output.writer, &errors.writer));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "=> 14\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, output.written(), "=> 4\n"));
    try std.testing.expect(errors.written().len != 0);
}

test "REPL distinguishes incomplete expressions from invalid syntax" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tree = ast.Ast.init(allocator);
    defer tree.deinit();
    var env = Environment.init(allocator, null);
    defer env.deinit();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var errors: std.Io.Writer.Allocating = .init(allocator);
    defer errors.deinit();

    for ([_][]const u8{ "[1,\n", "(1 +\n", "1 +\n", "\"hello\n", "if true\n", "{a: 1,\n", "<<TEXT\nhello\n" }) |source| {
        try std.testing.expectEqual(Status.incomplete, try evaluate(allocator, &tree, &env, source, &output.writer, &errors.writer));
    }
    try std.testing.expectEqualStrings("", output.written());
    try std.testing.expectEqualStrings("", errors.written());
    try std.testing.expectEqual(Status.complete, try evaluate(allocator, &tree, &env, "[1,\n2]\n", &output.writer, &errors.writer));
    try std.testing.expectEqualStrings("=> [1, 2]\n", output.written());
    try std.testing.expectEqual(Status.complete, try evaluate(allocator, &tree, &env, "1 + * 2\n", &output.writer, &errors.writer));
    try std.testing.expect(errors.written().len != 0);
}

test "REPL clears an exception before the next submission" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tree = ast.Ast.init(allocator);
    defer tree.deinit();
    var env = Environment.init(allocator, null);
    defer env.deinit();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var errors: std.Io.Writer.Allocating = .init(allocator);
    defer errors.deinit();
    _ = try evaluate(allocator, &tree, &env, "raise \"oops\"\n", &output.writer, &errors.writer);
    try std.testing.expect(env.pending_exception == .nil);
    _ = try evaluate(allocator, &tree, &env, "7\n", &output.writer, &errors.writer);
    try std.testing.expectEqualStrings("=> 7\n", output.written());
    try std.testing.expect(std.mem.indexOf(u8, errors.written(), "oops") != null);
}
