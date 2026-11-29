//! Small, deliberately explicit Zig backend for the first AOT subset.
const std = @import("std");
const fola = @import("fola");
const ast = fola.ast;

pub fn build(init: std.process.Init, allocator: std.mem.Allocator, path: []const u8, source: []const u8, output: ?[]const u8, release: bool, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    const parsed = try fola.loader.parseSource(allocator, path, source);
    const root = switch (parsed) {
        .syntax_error => |message| {
            defer allocator.free(message);
            try stderr.print("{s}\n", .{message});
            try stderr.flush();
            return error.CompilationFailed;
        },
        .parsed => |p| p,
    };
    defer root.release(root.context);

    var generated: std.Io.Writer.Allocating = .init(allocator);
    defer generated.deinit();
    try generated.writer.writeAll("const std = @import(\"std\");\npub fn main(init: std.process.Init) !void {\n");
    const statements = switch (root.root) {
        .program => |n| n.statements,
        else => return diagnostic(stderr, path, 1, "unsupported program root"),
    };
    for (statements) |statement| try emitStatement(&generated.writer, statement, stderr, path);
    try generated.writer.writeAll("}\n");

    const out = output orelse defaultOutput(allocator, path) catch return error.OutOfMemory;
    defer if (output == null) allocator.free(out);
    const zig_path = try std.fmt.allocPrint(allocator, "{s}.aot.zig", .{out});
    defer allocator.free(zig_path);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = zig_path, .data = generated.written() });
    const optimize: []const u8 = if (release) "ReleaseFast" else "Debug";
    const emit = try std.fmt.allocPrint(allocator, "-femit-bin={s}", .{out});
    defer allocator.free(emit);
    const result = std.process.run(allocator, init.io, .{ .argv = &.{ "zig", "build-exe", zig_path, "-O", optimize, emit } }) catch |err| {
        try stderr.print("fola build: cannot run Zig: {s}\n", .{@errorName(err)});
        try stderr.flush();
        return error.CompilationFailed;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        try stderr.print("fola build: Zig compilation failed:\n{s}{s}", .{ result.stdout, result.stderr });
        try stderr.flush();
        return error.CompilationFailed;
    }
    try stdout.print("Built {s} (AOT via Zig)\n", .{out});
    try stdout.flush();
}

fn emitStatement(w: *std.Io.Writer, node: ast.Node, stderr: *std.Io.Writer, path: []const u8) anyerror!void {
    switch (node) {
        .call => |c| {
            if (c.receiver != null or c.block != null or c.args.len != 1 or !(std.mem.eql(u8, c.method, "puts") or std.mem.eql(u8, c.method, "print"))) return diagnostic(stderr, path, c.loc.line, "AOT supports puts/print with one integer or string literal");
            try w.writeAll("    {\n");
            if (c.args[0] == .string_literal) {
                try w.writeAll("        const text = [_]u8{");
                for (c.args[0].string_literal.value, 0..) |byte, i| {
                    if (i != 0) try w.writeByte(',');
                    try w.print("{d}", .{byte});
                }
                const value = c.args[0].string_literal.value;
                if (std.mem.eql(u8, c.method, "puts") and (value.len == 0 or value[value.len - 1] != '\n')) {
                    if (value.len != 0) try w.writeByte(',');
                    try w.writeAll("10");
                }
                try w.writeAll("};\n        try std.Io.File.stdout().writeStreamingAll(init.io, text[0..]);\n    }\n");
                return;
            }
            if (c.args[0] != .integer_literal) return diagnostic(stderr, path, c.loc.line, "AOT output currently supports integer and string literals");
            try w.writeAll("        var buf: [128]u8 = undefined;\n        const text = try std.fmt.bufPrint(&buf, ");
            try w.writeAll(if (std.mem.eql(u8, c.method, "puts")) "\"{d}\\n\", .{" else "\"{d}\", .{");
            try emitExpr(w, c.args[0], stderr, path);
            try w.writeAll("});\n        try std.Io.File.stdout().writeStreamingAll(init.io, text);\n    }\n");
        },
        .no_op => {},
        else => return diagnostic(stderr, path, nodeLoc(node), "unsupported AOT statement (supported output: integer and string literals)"),
    }
}

fn emitExpr(w: *std.Io.Writer, node: ast.Node, stderr: *std.Io.Writer, path: []const u8) anyerror!void {
    switch (node) {
        .integer_literal => |n| try w.print("{d}", .{n.value}),
        .binary => |n| {
            const op: []const u8 = switch (n.op) { .add => "+", .sub => "-", .mul => "*", .div => "/", else => return diagnostic(stderr, path, n.loc.line, "unsupported integer operator in AOT") };
            try w.writeByte('(');
            try emitExpr(w, n.left, stderr, path);
            try w.print(" {s} ", .{op});
            try emitExpr(w, n.right, stderr, path);
            try w.writeByte(')');
        },
        .unary => |n| {
            if (n.op != .neg) return diagnostic(stderr, path, n.loc.line, "unsupported unary operator in AOT");
            try w.writeAll("(-");
            try emitExpr(w, n.operand, stderr, path);
            try w.writeByte(')');
        },
        else => return diagnostic(stderr, path, nodeLoc(node), "unsupported AOT expression (MVP supports integer arithmetic)") ,
    }
}

fn nodeLoc(node: ast.Node) usize {
    return switch (node) { .program => |n| n.loc.line, .statements => |n| n.loc.line, .integer_literal => |n| n.loc.line, .binary => |n| n.loc.line, .call => |n| n.loc.line, else => 1 };
}

fn diagnostic(stderr: *std.Io.Writer, path: []const u8, line: usize, message: []const u8) error{CompilationFailed, WriteFailed} {
    stderr.print("{s}:{d}: AOT: {s}\n", .{ path, line, message }) catch {};
    stderr.flush() catch {};
    return error.CompilationFailed;
}

fn defaultOutput(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const ext = std.fs.path.extension(path);
    return allocator.dupe(u8, if (ext.len == 0) path else path[0 .. path.len - ext.len]);
}
