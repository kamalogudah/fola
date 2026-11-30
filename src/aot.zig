//! Small, deliberately explicit Zig backend for the first AOT subset.
const std = @import("std");
const fola = @import("fola");
const ast = fola.ast;

pub fn build(init: std.process.Init, allocator: std.mem.Allocator, path: []const u8, source: []const u8, output: ?[]const u8, target: ?[]const u8, release: bool, emit_zig: ?[]const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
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
    var locals = std.StringHashMap(void).init(allocator);
    defer locals.deinit();
    for (statements) |statement| try emitStatement(&generated.writer, statement, stderr, path, &locals);
    try generated.writer.writeAll("}\n");

    const out = output orelse defaultOutput(allocator, path) catch return error.OutOfMemory;
    defer if (output == null) allocator.free(out);
    const zig_path = emit_zig orelse try std.fmt.allocPrint(allocator, "{s}.aot.zig", .{out});
    defer if (emit_zig == null) allocator.free(zig_path);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(zig_path)) |dir| try cwd.createDirPath(init.io, dir);
    if (std.fs.path.dirname(out)) |dir| try cwd.createDirPath(init.io, dir);
    cwd.writeFile(init.io, .{ .sub_path = zig_path, .data = generated.written() }) catch |err| {
        try stderr.print("fola build: can't write generated Zig source '{s}': {s}\n", .{ zig_path, @errorName(err) });
        try stderr.flush();
        return error.CompilationFailed;
    };
    const keep_source = emit_zig != null;
    defer if (!keep_source) cwd.deleteFile(init.io, zig_path) catch {};
    const optimize: []const u8 = if (release) "ReleaseFast" else "Debug";
    const staging = try std.fmt.allocPrint(allocator, "{s}.aot-tmp", .{out});
    defer allocator.free(staging);
    cwd.deleteFile(init.io, staging) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    defer cwd.deleteFile(init.io, staging) catch {};
    const emit = try std.fmt.allocPrint(allocator, "-femit-bin={s}", .{staging});
    defer allocator.free(emit);
    const zig = init.environ_map.get("FOLA_ZIG") orelse "zig";
    const argv = if (target) |triple|
        try allocator.dupe([]const u8, &.{ zig, "build-exe", zig_path, "-target", triple, "-O", optimize, emit })
    else
        try allocator.dupe([]const u8, &.{ zig, "build-exe", zig_path, "-O", optimize, emit });
    defer allocator.free(argv);
    const result = std.process.run(allocator, init.io, .{ .argv = argv }) catch |err| {
        try stderr.print("fola build: cannot run Zig compiler '{s}': {s}. Install Zig or set FOLA_ZIG to its executable.\n", .{ zig, @errorName(err) });
        try stderr.flush();
        return error.CompilationFailed;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        try stderr.print("fola build: Zig compilation failed (exit {s}):\n{s}{s}", .{ @tagName(result.term), result.stdout, result.stderr });
        try stderr.flush();
        return error.CompilationFailed;
    }
    // Install only after the compiler has succeeded. A failed compile never
    // touches an existing destination or leaves a partial executable there.
    cwd.deleteFile(init.io, out) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try cwd.rename(staging, cwd, out, init.io);
    try stdout.print("Built {s} (AOT via Zig)\n", .{out});
    try stdout.flush();
}

fn emitStatement(w: *std.Io.Writer, node: ast.Node, stderr: *std.Io.Writer, path: []const u8, locals: *std.StringHashMap(void)) anyerror!void {
    switch (node) {
        .call => |c| {
            if (c.receiver != null or c.block != null or c.args.len != 1 or !(std.mem.eql(u8, c.method, "puts") or std.mem.eql(u8, c.method, "print"))) return diagnostic(stderr, path, c.loc.line, "AOT supports puts/print with one integer expression or string literal");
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
            if (!isIntegerExpr(c.args[0])) return diagnostic(stderr, path, c.loc.line, "AOT output supports integer expressions and string literals");
            try w.writeAll("        var buf: [128]u8 = undefined;\n        const text = try std.fmt.bufPrint(&buf, ");
            try w.writeAll(if (std.mem.eql(u8, c.method, "puts")) "\"{d}\\n\", .{" else "\"{d}\", .{");
            try emitExpr(w, c.args[0], stderr, path);
            try w.writeAll("});\n        try std.Io.File.stdout().writeStreamingAll(init.io, text);\n    }\n");
        },
        .statements => |s| for (s.statements) |child| try emitStatement(w, child, stderr, path, locals),
        .local_variable_write => |n| {
            const exists = locals.contains(n.name);
            if (!exists) try locals.put(n.name, {});
            try w.print("    {s}{s}{s} = ", .{ if (exists) "" else "var ", n.name, if (exists) "" else ": i64" });
            try emitExpr(w, n.value, stderr, path);
            try w.writeAll(";\n");
        },
        .assignment => |n| {
            if (n.target != .local_variable_read) return diagnostic(stderr, path, n.loc.line, "AOT assignment target must be a local variable");
            try w.print("    {s} = ", .{n.target.local_variable_read.name});
            try emitExpr(w, n.value, stderr, path);
            try w.writeAll(";\n");
        },
        .if_node => |n| {
            if (n.elsif_branches.len != 0) return diagnostic(stderr, path, n.loc.line, "AOT does not support elsif yet");
            if (!isBooleanExpr(n.condition)) return diagnostic(stderr, path, n.loc.line, "AOT branch condition must be a boolean comparison");
            if (n.condition == .true_literal) return emitStatement(w, n.then_branch, stderr, path, locals);
            if (n.condition == .false_literal) {
                if (n.else_branch) |branch| return emitStatement(w, branch, stderr, path, locals);
                return;
            }
            try w.writeAll("    if ("); try emitExpr(w, n.condition, stderr, path); try w.writeAll(") {\n");
            try emitStatement(w, n.then_branch, stderr, path, locals);
            if (n.else_branch) |branch| { try w.writeAll("    } else {\n"); try emitStatement(w, branch, stderr, path, locals); }
            try w.writeAll("    }\n");
        },
        .while_node => |n| {
            if (n.do_while) return diagnostic(stderr, path, n.loc.line, "AOT does not support post-test loops yet");
            if (!isBooleanExpr(n.condition)) return diagnostic(stderr, path, n.loc.line, "AOT loop condition must be a boolean comparison");
            if (n.condition == .false_literal) return;
            try w.writeAll("    while ("); try emitExpr(w, n.condition, stderr, path); try w.writeAll(") {\n");
            try emitStatement(w, n.body, stderr, path, locals); try w.writeAll("    }\n");
        },
        .no_op => {},
        else => return diagnostic(stderr, path, nodeLoc(node), "unsupported AOT statement (supported output: integer and string literals)"),
    }
}

fn emitExpr(w: *std.Io.Writer, node: ast.Node, stderr: *std.Io.Writer, path: []const u8) anyerror!void {
    if (constantInteger(node)) |value| {
        try w.print("{d}", .{value});
        return;
    }
    switch (node) {
        .integer_literal => |n| try w.print("{d}", .{n.value}),
        .binary => |n| {
            if (n.op == .div) {
                try w.writeAll("(blk: { const __aot_lhs: i64 = ");
                try emitExpr(w, n.left, stderr, path);
                try w.writeAll("; const __aot_rhs: i64 = ");
                try emitExpr(w, n.right, stderr, path);
                try w.writeAll("; if (__aot_rhs == 0) { const __aot_error = [_]u8{");
                const message = try std.fmt.allocPrint(std.heap.page_allocator, "{s}: divided by 0 (ZeroDivisionError)\n\tfrom {s}:{d}:in `/'\n", .{ path, path, n.loc.line });
                defer std.heap.page_allocator.free(message);
                try emitByteArray(w, message);
                try w.writeAll("}; try std.Io.File.stderr().writeStreamingAll(init.io, __aot_error[0..]); std.process.exit(1); } break :blk (__aot_lhs / __aot_rhs); })");
                return;
            }
            if (n.op == .mod) {
                try w.writeAll("@mod(");
                try emitExpr(w, n.left, stderr, path);
                try w.writeByte(',');
                try emitExpr(w, n.right, stderr, path);
                try w.writeByte(')');
                return;
            }
            const op: []const u8 = switch (n.op) {
                .add => "+",
                .sub => "-",
                .mul => "*",
                .div => "/",
                .eq => "==", .neq => "!=", .lt => "<", .gt => ">", .leq => "<=", .geq => ">=",
                else => return diagnostic(stderr, path, n.loc.line, "unsupported operator in AOT"),
            };
            try w.writeByte('(');
            try emitExpr(w, n.left, stderr, path);
            try w.print(" {s} ", .{op});
            try emitExpr(w, n.right, stderr, path);
            try w.writeByte(')');
        },
        .unary => |n| {
            if (n.op != .neg and n.op != .not) return diagnostic(stderr, path, n.loc.line, "unsupported unary operator in AOT");
            try w.writeAll(if (n.op == .neg) "(-" else "(!");
            try emitExpr(w, n.operand, stderr, path);
            try w.writeByte(')');
        },
        .local_variable_read => |n| try w.writeAll(n.name),
        .true_literal => try w.writeAll("true"),
        .false_literal => try w.writeAll("false"),
        else => return diagnostic(stderr, path, nodeLoc(node), "unsupported AOT expression (MVP supports integer arithmetic and boolean comparisons)"),
    }
}

/// Fold only literal-only operations with defined, non-overflowing results.
/// In particular, a zero divisor and signed overflow stay in generated code,
/// where the existing AOT runtime checks and documented parity boundary apply.
fn constantInteger(node: ast.Node) ?i64 {
    return switch (node) {
        .integer_literal => |n| n.value,
        .unary => |n| if (n.op == .neg) if (constantInteger(n.operand)) |v| std.math.sub(i64, 0, v) catch null else null else null,
        .binary => |n| blk: {
            const lhs = constantInteger(n.left) orelse break :blk null;
            const rhs = constantInteger(n.right) orelse break :blk null;
            break :blk switch (n.op) {
                .add => std.math.add(i64, lhs, rhs) catch null,
                .sub => std.math.sub(i64, lhs, rhs) catch null,
                .mul => std.math.mul(i64, lhs, rhs) catch null,
                else => null,
            };
        },
        else => null,
    };
}

fn emitByteArray(w: *std.Io.Writer, bytes: []const u8) !void {
    for (bytes, 0..) |byte, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("{d}", .{byte});
    }
}

fn isIntegerExpr(node: ast.Node) bool {
    return switch (node) {
        .integer_literal, .local_variable_read => true,
        .binary => |n| isIntegerExpr(n.left) and isIntegerExpr(n.right) and n.op != .eq and n.op != .neq and n.op != .lt and n.op != .gt and n.op != .leq and n.op != .geq,
        .unary => |n| n.op == .neg and isIntegerExpr(n.operand),
        else => false,
    };
}

fn isBooleanExpr(node: ast.Node) bool {
    return switch (node) {
        .true_literal, .false_literal => true,
        .binary => |n| switch (n.op) {
            .eq, .neq, .lt, .gt, .leq, .geq => isIntegerExpr(n.left) and isIntegerExpr(n.right),
            else => false,
        },
        .unary => |n| n.op == .not and isBooleanExpr(n.operand),
        else => false,
    };
}

fn nodeLoc(node: ast.Node) usize {
    return switch (node) {
        .program => |n| n.loc.line,
        .statements => |n| n.loc.line,
        .integer_literal => |n| n.loc.line,
        .binary => |n| n.loc.line,
        .call => |n| n.loc.line,
        else => 1,
    };
}

fn diagnostic(stderr: *std.Io.Writer, path: []const u8, line: usize, message: []const u8) error{ CompilationFailed, WriteFailed } {
    stderr.print("{s}:{d}: AOT: {s}\n", .{ path, line, message }) catch {};
    stderr.flush() catch {};
    return error.CompilationFailed;
}

fn defaultOutput(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const ext = std.fs.path.extension(path);
    return allocator.dupe(u8, if (ext.len == 0) path else path[0 .. path.len - ext.len]);
}
