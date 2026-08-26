const std = @import("std");
const fola = @import("fola");

const prism = fola.prism;
const ast = fola.ast;
const translator = fola.translator;
const env_mod = fola.env;
const eval_mod = fola.eval;

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout = &stdout_file_writer.interface;

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file_writer: std.Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const stderr = &stderr_file_writer.interface;

    const args = try init.minimal.args.toSlice(gpa);

    if (args.len < 2) {
        try stderr.print(
            "Usage: fola <command> [args...]\n" ++
                "Commands:\n" ++
                "  run <file>       Parse and run a Fola source file\n" ++
                "  parse <file>     Parse a Fola source file and print the AST\n" ++
                "  --version        Show version information\n",
            .{},
        );
        try stderr.flush();
        return error.InvalidUsage;
    }

    const command = args[1];

    if (std.mem.eql(u8, command, "--version")) {
        try stdout.print("Fola compiler (using Prism {s})\n", .{prism.version()});
        try stdout.flush();
        return;
    }

    if (std.mem.eql(u8, command, "parse") or std.mem.eql(u8, command, "run")) {
        if (args.len < 3) {
            try stderr.print("Error: {s} requires a file path\n", .{command});
            try stderr.flush();
            return error.InvalidUsage;
        }

        const file_path = args[2];
        const cwd: std.Io.Dir = .cwd();
        const source = cwd.readFileAlloc(io, file_path, gpa, .limited(10 * 1024 * 1024)) catch |err| {
            try stderr.print("Error reading '{s}': {s}\n", .{ file_path, @errorName(err) });
            try stderr.flush();
            return err;
        };
        defer gpa.free(source);

        // Parse with Prism
        const prism_arena = prism.pm_arena_new();
        defer prism.pm_arena_free(prism_arena);

        const root = prism.parse(prism_arena, source);

        // Translate to Fola AST
        var fola_ast_obj = ast.Ast.init(gpa);
        defer fola_ast_obj.deinit();

        var trans = translator.Translator.init(gpa, &fola_ast_obj, source);
        defer trans.deinit();
        const fola_ast = translator.translate(&trans, root);

        if (trans.hasErrors()) {
            for (trans.errors.items) |diag| {
                try stderr.print("{s}:{d}:{d}: {s}\n", .{ file_path, diag.line, diag.column, diag.message });
            }
            try stderr.flush();
        }

        if (std.mem.eql(u8, command, "parse")) {
            try stdout.print("--- Fola AST ---\n", .{});
            try ast.print(fola_ast, stdout, 0);
            try stdout.flush();
            return;
        }

        // Evaluate the translated AST.
        var env = env_mod.Environment.init(gpa, null);
        defer env.deinit();

        _ = eval_mod.eval(fola_ast, &env, gpa, stdout) catch |err| {
            try stdout.flush();
            switch (err) {
                error.RaisedException => {
                    const message = switch (env.pending_exception) {
                        .object => |o| if (o.ivars.get("@message")) |m| switch (m) {
                            .string => |s| s,
                            else => o.class.name,
                        } else o.class.name,
                        else => "unhandled exception",
                    };
                    try stderr.print("{s}: {s}\n", .{ file_path, message });
                },
                error.Thrown => try stderr.print("{s}: uncaught throw\n", .{file_path}),
                else => try stderr.print("{s}: {s}\n", .{ file_path, evalErrorMessage(err) }),
            }
            try stderr.flush();
            return err;
        };
        try stdout.flush();
        return;
    }

    try stderr.print("Unknown command: {s}\n", .{command});
    try stderr.flush();
    return error.InvalidUsage;
}

fn evalErrorMessage(err: eval_mod.EvalError) []const u8 {
    return switch (err) {
        error.TypeMismatch => "type mismatch",
        error.DivisionByZero => "division by zero",
        error.UndefinedVariable => "undefined local variable",
        error.UndefinedConstant => "undefined constant",
        error.UnknownMethod => "undefined method",
        error.ArgumentError => "wrong number of arguments",
        error.IndexError => "index out of bounds",
        error.KeyError => "key not found",
        error.NoBlockGiven => "no block given (yield)",
        error.UnsupportedNode => "unsupported syntax",
        error.OutOfMemory => "out of memory",
        error.WriteFailed => "write failed",
        error.Return => "unexpected return",
        error.RaisedException => "unhandled exception",
        error.Thrown => "uncaught throw",
    };
}

//------------------------------------------------------------------------------
// Tests
//------------------------------------------------------------------------------

test "CLI argument parsing placeholder" {
    // Real CLI tests would use std.process.Child; kept minimal for now.
    try std.testing.expect(true);
}

test "fuzz example" {
    try std.testing.fuzz({}, testOne, .{});
}

fn testOne(context: void, smith: *std.testing.Smith) !void {
    _ = context;
    const gpa = std.testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    while (!smith.eos()) switch (smith.value(enum { add_data, dup_data })) {
        .add_data => {
            const slice = try list.addManyAsSlice(gpa, smith.value(u4));
            smith.bytes(slice);
        },
        .dup_data => {
            if (list.items.len == 0) continue;
            if (list.items.len > std.math.maxInt(u32)) return error.SkipZigTest;
            const len = smith.valueRangeAtMost(u32, 1, @min(32, list.items.len));
            const off = smith.valueRangeAtMost(u32, 0, @intCast(list.items.len - len));
            try list.appendSlice(gpa, list.items[off..][0..len]);
            try std.testing.expectEqualSlices(
                u8,
                list.items[off..][0..len],
                list.items[list.items.len - len ..],
            );
        },
    };
}
