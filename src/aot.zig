//! Small, deliberately explicit Zig backend for the first AOT subset.
const std = @import("std");
const fola = @import("fola");
const ast = fola.ast;
const aot_loader = fola.aot_loader;

pub fn build(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    lib_paths: []const []const u8,
    output: ?[]const u8,
    target: ?[]const u8,
    release: bool,
    emit_zig: ?[]const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    var load_result = try aot_loader.load(allocator, path, .{
        .io = init.io,
        .lib_paths = lib_paths,
        .home_dir = init.environ_map.get("HOME"),
        .entry_source = source,
    });
    defer load_result.deinit(allocator);

    const unit: *const aot_loader.CompilationUnit = switch (load_result) {
        .err => |*diag| {
            try diag.write(stderr);
            try stderr.flush();
            return error.CompilationFailed;
        },
        .ok => |*u| u,
    };

    var generated: std.Io.Writer.Allocating = .init(allocator);
    defer generated.deinit();
    try emitCompilationUnit(&generated.writer, allocator, unit, stderr);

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

const EmitContext = struct {
    allocator: std.mem.Allocator,
    stderr: *std.Io.Writer,
    path: []const u8,
    locals: std.StringHashMap(void),
    unit: *const aot_loader.CompilationUnit,
    used_init: bool = false,
    used_loaded: bool = false,
};

fn emitCompilationUnit(
    w: *std.Io.Writer,
    allocator: std.mem.Allocator,
    unit: *const aot_loader.CompilationUnit,
    stderr: *std.Io.Writer,
) !void {
    const count = unit.sources.items.len;
    try w.writeAll("const std = @import(\"std\");\n\n");

    for (unit.sources.items) |src| {
        const statements = switch (src.parsed.root) {
            .program => |n| n.statements,
            else => return diagnostic(stderr, src.display_path, 1, "unsupported program root"),
        };

        var body: std.Io.Writer.Allocating = .init(allocator);
        defer body.deinit();
        var ctx = EmitContext{
            .allocator = allocator,
            .stderr = stderr,
            .path = src.display_path,
            .locals = std.StringHashMap(void).init(allocator),
            .unit = unit,
        };
        defer ctx.locals.deinit();
        for (statements) |statement| {
            try emitStatement(&body.writer, &ctx, statement);
        }

        try w.print("// source[{d}]: ", .{src.id});
        try writeCommentText(w, src.display_path);
        try w.writeByte('\n');

        try w.print("fn __aot_run_{d}(__aot_init: std.process.Init, __aot_loaded: *[{d}]bool) anyerror!void {{\n", .{ src.id, count });
        if (!ctx.used_init) try w.writeAll("    _ = __aot_init;\n");
        if (!ctx.used_loaded) try w.writeAll("    _ = __aot_loaded;\n");
        try w.writeAll(body.written());
        try w.writeAll("}\n\n");

        // Matches Fola's `$LOADED_FEATURES` semantics: a file is recorded as
        // loaded before its body runs, so repeated or circular `require` calls
        // are no-ops returning `false`.
        try w.print("fn __aot_load_{d}(__aot_init: std.process.Init, __aot_loaded: *[{d}]bool) anyerror!bool {{\n", .{ src.id, count });
        try w.print("    if (__aot_loaded[{d}]) return false;\n", .{src.id});
        try w.print("    __aot_loaded[{d}] = true;\n", .{src.id});
        try w.print("    try __aot_run_{d}(__aot_init, __aot_loaded);\n", .{src.id});
        try w.writeAll("    return true;\n}\n\n");
    }

    try w.writeAll("pub fn main(init: std.process.Init) !void {\n");
    try w.print("    var __aot_loaded = [_]bool{{false}} ** {d};\n", .{count});
    try w.writeAll("    try __aot_run_0(init, &__aot_loaded);\n}\n");
}

fn emitStatement(w: *std.Io.Writer, ctx: *EmitContext, node: ast.Node) anyerror!void {
    switch (node) {
        .call => |c| {
            if (ctx.unit.edgeForCall(c)) |edge| {
                ctx.used_init = true;
                ctx.used_loaded = true;
                try w.print("    _ = try __aot_load_{d}(__aot_init, __aot_loaded);\n", .{edge.to});
                return;
            }
            if (c.receiver != null or c.block != null or c.args.len != 1 or !(std.mem.eql(u8, c.method, "puts") or std.mem.eql(u8, c.method, "print"))) return diagnostic(ctx.stderr, ctx.path, c.loc.line, "AOT supports puts/print with one integer expression, boolean expression, or string literal");
            ctx.used_init = true;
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
                try w.writeAll("};\n        try std.Io.File.stdout().writeStreamingAll(__aot_init.io, text[0..]);\n    }\n");
                return;
            }
            if (isBooleanExpr(c.args[0], ctx.unit)) {
                try w.writeAll("        const text: []const u8 = if (");
                try emitExpr(w, ctx, c.args[0]);
                try w.writeAll(if (std.mem.eql(u8, c.method, "puts")) ") \"true\\n\" else \"false\\n\";\n" else ") \"true\" else \"false\";\n");
                try w.writeAll("        try std.Io.File.stdout().writeStreamingAll(__aot_init.io, text);\n    }\n");
                return;
            }
            if (!isIntegerExpr(c.args[0])) return diagnostic(ctx.stderr, ctx.path, c.loc.line, "AOT output supports integer expressions, boolean expressions, and string literals");
            try w.writeAll("        var buf: [128]u8 = undefined;\n        const text = try std.fmt.bufPrint(&buf, ");
            try w.writeAll(if (std.mem.eql(u8, c.method, "puts")) "\"{d}\\n\", .{" else "\"{d}\", .{");
            try emitExpr(w, ctx, c.args[0]);
            try w.writeAll("});\n        try std.Io.File.stdout().writeStreamingAll(__aot_init.io, text);\n    }\n");
        },
        .statements => |s| for (s.statements) |child| try emitStatement(w, ctx, child),
        .local_variable_write => |n| {
            const exists = ctx.locals.contains(n.name);
            if (!exists) try ctx.locals.put(n.name, {});
            try w.writeAll(if (exists) "    " else "    var ");
            try writeIdent(w, n.name);
            try w.writeAll(if (exists) " = " else ": i64 = ");
            try emitExpr(w, ctx, n.value);
            try w.writeAll(";\n");
            if (!exists) {
                try w.writeAll("    _ = &");
                try writeIdent(w, n.name);
                try w.writeAll(";\n");
            }
        },
        .assignment => |n| {
            if (n.target != .local_variable_read) return diagnostic(ctx.stderr, ctx.path, n.loc.line, "AOT assignment target must be a local variable");
            try w.writeAll("    ");
            try writeIdent(w, n.target.local_variable_read.name);
            try w.writeAll(" = ");
            try emitExpr(w, ctx, n.value);
            try w.writeAll(";\n");
        },
        .if_node => |n| {
            if (n.elsif_branches.len != 0) return diagnostic(ctx.stderr, ctx.path, n.loc.line, "AOT does not support elsif yet");
            if (!isBooleanExpr(n.condition, ctx.unit)) return diagnostic(ctx.stderr, ctx.path, n.loc.line, "AOT branch condition must be a boolean expression");
            if (n.condition == .true_literal) return emitStatement(w, ctx, n.then_branch);
            if (n.condition == .false_literal) {
                if (n.else_branch) |branch| return emitStatement(w, ctx, branch);
                return;
            }
            try w.writeAll("    if (");
            try emitExpr(w, ctx, n.condition);
            try w.writeAll(") {\n");
            try emitStatement(w, ctx, n.then_branch);
            if (n.else_branch) |branch| {
                try w.writeAll("    } else {\n");
                try emitStatement(w, ctx, branch);
            }
            try w.writeAll("    }\n");
        },
        .while_node => |n| {
            if (n.do_while) return diagnostic(ctx.stderr, ctx.path, n.loc.line, "AOT does not support post-test loops yet");
            if (!isBooleanExpr(n.condition, ctx.unit)) return diagnostic(ctx.stderr, ctx.path, n.loc.line, "AOT loop condition must be a boolean expression");
            if (n.condition == .false_literal) return;
            try w.writeAll("    while (");
            try emitExpr(w, ctx, n.condition);
            try w.writeAll(") {\n");
            try emitStatement(w, ctx, n.body);
            try w.writeAll("    }\n");
        },
        .no_op => {},
        else => return diagnostic(ctx.stderr, ctx.path, nodeLoc(node), "unsupported AOT statement (supported output: integer and string literals)"),
    }
}

fn emitExpr(w: *std.Io.Writer, ctx: *EmitContext, node: ast.Node) anyerror!void {
    if (constantInteger(node)) |value| {
        try w.print("{d}", .{value});
        return;
    }
    switch (node) {
        .integer_literal => |n| try w.print("{d}", .{n.value}),
        .call => |c| {
            if (ctx.unit.edgeForCall(c)) |edge| {
                ctx.used_init = true;
                ctx.used_loaded = true;
                try w.print("(try __aot_load_{d}(__aot_init, __aot_loaded))", .{edge.to});
                return;
            }
            return diagnostic(ctx.stderr, ctx.path, c.loc.line, "unsupported AOT expression (MVP supports integer arithmetic, boolean comparisons, and static require)");
        },
        .binary => |n| {
            if (n.op == .div) {
                ctx.used_init = true;
                try w.writeAll("(blk: { const __aot_lhs: i64 = ");
                try emitExpr(w, ctx, n.left);
                try w.writeAll("; const __aot_rhs: i64 = ");
                try emitExpr(w, ctx, n.right);
                try w.writeAll("; if (__aot_rhs == 0) { const __aot_error = [_]u8{");
                const message = try std.fmt.allocPrint(ctx.allocator, "{s}: divided by 0 (ZeroDivisionError)\n\tfrom {s}:{d}:in `/'\n", .{ ctx.path, ctx.path, n.loc.line });
                defer ctx.allocator.free(message);
                try emitByteArray(w, message);
                try w.writeAll("}; try std.Io.File.stderr().writeStreamingAll(__aot_init.io, __aot_error[0..]); std.process.exit(1); } break :blk (__aot_lhs / __aot_rhs); })");
                return;
            }
            if (n.op == .mod) {
                try w.writeAll("@mod(");
                try emitExpr(w, ctx, n.left);
                try w.writeByte(',');
                try emitExpr(w, ctx, n.right);
                try w.writeByte(')');
                return;
            }
            const op: []const u8 = switch (n.op) {
                .add => "+",
                .sub => "-",
                .mul => "*",
                .div => "/",
                .eq => "==",
                .neq => "!=",
                .lt => "<",
                .gt => ">",
                .leq => "<=",
                .geq => ">=",
                else => return diagnostic(ctx.stderr, ctx.path, n.loc.line, "unsupported operator in AOT"),
            };
            try w.writeByte('(');
            try emitExpr(w, ctx, n.left);
            try w.print(" {s} ", .{op});
            try emitExpr(w, ctx, n.right);
            try w.writeByte(')');
        },
        .unary => |n| {
            if (n.op != .neg and n.op != .not) return diagnostic(ctx.stderr, ctx.path, n.loc.line, "unsupported unary operator in AOT");
            try w.writeAll(if (n.op == .neg) "(-" else "(!");
            try emitExpr(w, ctx, n.operand);
            try w.writeByte(')');
        },
        .local_variable_read => |n| try writeIdent(w, n.name),
        .true_literal => try w.writeAll("true"),
        .false_literal => try w.writeAll("false"),
        else => return diagnostic(ctx.stderr, ctx.path, nodeLoc(node), "unsupported AOT expression (MVP supports integer arithmetic and boolean comparisons)"),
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

fn writeCommentText(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| {
        if (c == '\n' or c == '\r') {
            try w.writeByte(' ');
        } else {
            try w.writeByte(c);
        }
    }
}

fn writeIdent(w: *std.Io.Writer, name: []const u8) !void {
    try w.print("__aot_v_{s}", .{name});
}

fn isIntegerExpr(node: ast.Node) bool {
    return switch (node) {
        .integer_literal, .local_variable_read => true,
        .binary => |n| isIntegerExpr(n.left) and isIntegerExpr(n.right) and n.op != .eq and n.op != .neq and n.op != .lt and n.op != .gt and n.op != .leq and n.op != .geq,
        .unary => |n| n.op == .neg and isIntegerExpr(n.operand),
        else => false,
    };
}

fn isBooleanExpr(node: ast.Node, unit: *const aot_loader.CompilationUnit) bool {
    return switch (node) {
        .true_literal, .false_literal => true,
        .call => |c| unit.edgeForCall(c) != null,
        .binary => |n| switch (n.op) {
            .eq, .neq, .lt, .gt, .leq, .geq => isIntegerExpr(n.left) and isIntegerExpr(n.right),
            else => false,
        },
        .unary => |n| n.op == .not and isBooleanExpr(n.operand, unit),
        else => false,
    };
}

fn nodeLoc(node: ast.Node) usize {
    const line: usize = switch (node) {
        inline else => |n| n.loc.line,
    };
    return if (line == 0) 1 else line;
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
