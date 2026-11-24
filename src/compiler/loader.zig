//! Source parsing for `Kernel#require`/`Kernel#load`, and `__END__`
//! detection for `DATA`.
//!
//! The evaluator can't import the parser (it sits below it in the build
//! graph), so the embedder hands it `parseSource` through
//! `Environment.source_parser`, typically via `install()`.

const std = @import("std");
const prism = @import("prism.zig");
const translator = @import("translator.zig");
const ast = @import("ast");
const env_mod = @import("../vm/env.zig");

/// Everything a parsed file's AST borrows from: the source text (names are
/// slices of it), Prism's arena, and the Fola AST arena.
const Unit = struct {
    allocator: std.mem.Allocator,
    source: []u8,
    prism_arena: *prism.pm_arena_t,
    fola_ast: ast.Ast,

    fn release(context: *anyopaque) void {
        const unit: *Unit = @ptrCast(@alignCast(context));
        unit.fola_ast.deinit();
        prism.pm_arena_free(unit.prism_arena);
        unit.allocator.free(unit.source);
        unit.allocator.destroy(unit);
    }
};

/// Point `environment`'s `require`/`load` at `parseSource`.
pub fn install(environment: *env_mod.Environment) void {
    environment.source_parser = parseSource;
}

/// Parse and translate `source`, read from `path`. A Prism error or a
/// construct the translator doesn't support yet is reported as a
/// `SyntaxError` message (`path:line: message`) rather than skipped, so a
/// library never loads half-translated.
pub fn parseSource(allocator: std.mem.Allocator, path: []const u8, source: []const u8) error{OutOfMemory}!env_mod.ParseResult {
    return parseWithLocals(allocator, path, source, &.{});
}

/// `parseSource` for code that runs in a scope that already has `locals`
/// (a REPL input, `eval`): a bare name among them is a variable read.
/// The names must outlive the result.
pub fn parseWithLocals(allocator: std.mem.Allocator, path: []const u8, source: []const u8, locals: []const []const u8) error{OutOfMemory}!env_mod.ParseResult {
    const unit = try allocator.create(Unit);
    unit.* = .{
        .allocator = allocator,
        .source = try allocator.dupe(u8, source),
        .prism_arena = prism.pm_arena_new(),
        .fola_ast = ast.Ast.init(allocator),
    };
    var keep = false;
    defer if (!keep) Unit.release(unit);

    const report = try prism.parseCheckedWithLocals(unit.prism_arena, unit.source, allocator, locals);
    defer prism.freeDiagnostics(allocator, report.errors);
    defer prism.freeDiagnostics(allocator, report.warnings);
    if (report.errors.len > 0) {
        const first = report.errors[0];
        return .{ .syntax_error = try std.fmt.allocPrint(allocator, "{s}:{d}: {s}", .{ path, lineOf(unit.source, first.location.start), first.message }) };
    }

    var trans = translator.Translator.init(allocator, &unit.fola_ast, unit.source);
    defer trans.deinit();
    trans.file_path = path;
    const root = translator.translate(&trans, report.root);
    if (trans.hasErrors()) {
        const first = trans.errors.items[0];
        return .{ .syntax_error = try std.fmt.allocPrint(allocator, "{s}:{d}: {s}", .{ path, first.line, first.message }) };
    }

    keep = true;
    return .{ .parsed = .{ .root = root, .context = unit, .release = Unit.release } };
}

/// The 1-based line holding byte `offset` of `source`.
fn lineOf(source: []const u8, offset: u32) usize {
    const end = @min(offset, source.len);
    return std.mem.count(u8, source[0..end], "\n") + 1;
}

/// The byte offset just past the `__END__` line ending the program whose
/// Prism root spans `[0, program_end)`, or `null` without one. A line reads
/// `__END__` exactly (before `\n`, `\r\n`, or the end of input); requiring
/// it to start at or after `program_end` skips one inside a heredoc.
pub fn dataOffset(source: []const u8, program_end: usize) ?usize {
    var line_start: usize = 0;
    while (line_start < source.len) {
        const newline = std.mem.indexOfScalarPos(u8, source, line_start, '\n');
        const line_end = newline orelse source.len;
        var line = source[line_start..line_end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (line_start >= program_end and std.mem.eql(u8, line, "__END__")) {
            return if (newline) |nl| nl + 1 else source.len;
        }
        line_start = (newline orelse return null) + 1;
    }
    return null;
}

/// `dataOffset` for `source` parsed with `root` as its Prism root node.
pub fn dataOffsetOf(source: []const u8, root: *const prism.pm_node_t) ?usize {
    return dataOffset(source, root.location.start + root.location.length);
}

test "dataOffset finds the text after an __END__ line" {
    try std.testing.expectEqual(@as(?usize, 15), dataOffset("puts 1\n__END__\nhi\n", 6));
    try std.testing.expectEqual(@as(?usize, 16), dataOffset("puts 1\n__END__\r\nhi\n", 6));
    try std.testing.expectEqual(@as(?usize, 14), dataOffset("puts 1\n__END__", 6));
    try std.testing.expectEqual(@as(?usize, null), dataOffset("puts 1\n__END__x\n", 6));
    try std.testing.expectEqual(@as(?usize, null), dataOffset("puts 1\n", 6));
    // Inside the program (a heredoc body), `__END__` is just text.
    try std.testing.expectEqual(@as(?usize, null), dataOffset("x = <<~T\n__END__\nT\n", 19));
}
