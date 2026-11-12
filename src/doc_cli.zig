const std = @import("std");
const fola = @import("fola");
const generator = fola.doc_generator;

pub fn run(a: std.mem.Allocator, io: std.Io, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    var format: generator.Format = .html;
    var output: []const u8 = "doc";
    var title: []const u8 = "Fola documentation";
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(a);
    var i: usize = 0;
    var positional = false;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!positional and std.mem.eql(u8, arg, "--")) {
            positional = true;
            continue;
        }
        if (!positional and (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))) {
            try stdout.writeAll("Usage: fola doc [-o DIR] [--format html|markdown] [--title TITLE] FILE...\nGenerates index.html (default) or index.md and search-index.json in DIR (default: doc).\n");
            try stdout.flush();
            return;
        }
        if (!positional and (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output") or std.mem.eql(u8, arg, "--format") or std.mem.eql(u8, arg, "--title"))) {
            i += 1;
            if (i == args.len) return usage(stderr, "missing option value");
            if (std.mem.eql(u8, arg, "--format")) {
                format = std.meta.stringToEnum(generator.Format, args[i]) orelse return usage(stderr, "format must be html or markdown");
            } else if (std.mem.eql(u8, arg, "--title")) title = args[i] else output = args[i];
        } else if (!positional and std.mem.startsWith(u8, arg, "-")) {
            return usage(stderr, "unknown option");
        } else try files.append(a, arg);
    }
    if (files.items.len == 0) return usage(stderr, "at least one source file is required");
    var documents: std.ArrayList(fola.doc_parser.Document) = .empty;
    defer {
        for (documents.items) |*document| document.deinit();
        documents.deinit(a);
    }
    var entries: std.ArrayList(generator.Entry) = .empty;
    defer entries.deinit(a);
    for (files.items) |path| {
        const source = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(10 * 1024 * 1024)) catch |err| {
            try stderr.print("{s}: {s}\n", .{ path, @errorName(err) });
            try stderr.flush();
            return err;
        };
        defer a.free(source);
        const pa = fola.prism.pm_arena_new();
        defer fola.prism.pm_arena_free(pa);
        var report = try fola.prism.parseChecked(pa, source, a);
        defer report.deinit(a);
        if (!report.success()) {
            for (report.errors) |diag| try stderr.print("{s}: {s}\n", .{ path, diag.message });
            try stderr.flush();
            return error.InvalidSource;
        }
        var tree = fola.ast.Ast.init(a);
        defer tree.deinit();
        var trans = fola.translator.Translator.init(a, &tree, source);
        defer trans.deinit();
        const root = fola.translator.translate(&trans, report.root);
        if (trans.hasErrors()) {
            for (trans.errors.items) |diag| try stderr.print("{s}:{d}:{d}: {s}\n", .{ path, diag.line, diag.column, diag.message });
            try stderr.flush();
            return error.InvalidSource;
        }
        var document = try fola.doc_parser.extract(a, source, root);
        documents.append(a, document) catch |err| {
            document.deinit();
            return err;
        };
        for (document.definitions) |definition| try entries.append(a, .{ .definition = definition, .source = path });
    }
    // Render completely before touching output, so invalid inputs produce no partial site.
    var page: std.Io.Writer.Allocating = .init(a);
    defer page.deinit();
    try generator.generate(&page.writer, entries.items, title, format);
    var index: std.Io.Writer.Allocating = .init(a);
    defer index.deinit();
    try generator.searchIndex(&index.writer, entries.items, format);
    try std.Io.Dir.cwd().createDirPath(io, output);
    var dir = try std.Io.Dir.cwd().openDir(io, output, .{});
    defer dir.close(io);
    const filename = if (format == .html) "index.html" else "index.md";
    try dir.writeFile(io, .{ .sub_path = filename, .data = page.written() });
    try dir.writeFile(io, .{ .sub_path = "search-index.json", .data = index.written() });
    try stdout.print("Generated {s}/{s} ({d} definitions)\n", .{ output, filename, entries.items.len });
    try stdout.flush();
}
fn usage(stderr: *std.Io.Writer, message: []const u8) !void {
    try stderr.print("fola doc: {s}\nUsage: fola doc [-o DIR] [--format html|markdown] [--title TITLE] FILE...\n", .{message});
    try stderr.flush();
    return error.InvalidUsage;
}
