//! Output generators share a symbol table across all input files.
const std = @import("std");
const parser = @import("doc_parser.zig");
pub const Entry = struct { definition: parser.Definition, source: []const u8 };
pub const Format = enum { html, markdown };

fn escape(w: *std.Io.Writer, value: []const u8, format: Format) !void {
    for (value) |c| switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        else => {
            if (format == .markdown and std.mem.indexOfScalar(u8, "\\`*_{}[]()#+.!|~-", c) != null) try w.writeByte('\\');
            try w.writeByte(c);
        },
    };
}
fn anchor(w: *std.Io.Writer, index: usize) !void {
    try w.print("symbol-{d}", .{index});
}
fn scope(name: []const u8) []const u8 {
    if (std.mem.indexOfAny(u8, name, "#.")) |i| return name[0..i];
    if (std.mem.lastIndexOf(u8, name, "::")) |i| return name[0..i];
    return "";
}
fn resolve(entries: []const Entry, current: []const u8, name: []const u8) ?usize {
    // Prefer lexical scope, then absolute names. Never guess ambiguous short names.
    var parent = if (std.mem.indexOfAny(u8, current, "#.") == null) current else scope(current);
    while (parent.len != 0) {
        for (entries, 0..) |entry, i| {
            const full = entry.definition.qualified_name;
            const separator: []const u8 = if (std.mem.startsWith(u8, name, "#") or std.mem.startsWith(u8, name, ".")) "" else "::";
            if (full.len == parent.len + separator.len + name.len and std.mem.startsWith(u8, full, parent) and std.mem.startsWith(u8, full[parent.len..], separator) and std.mem.endsWith(u8, full, name)) return i;
        }
        parent = scope(parent);
    }
    for (entries, 0..) |entry, i| if (std.mem.eql(u8, entry.definition.qualified_name, name)) return i;
    return null;
}
fn link(w: *std.Io.Writer, label: []const u8, index: usize, format: Format) !void {
    try w.writeAll(if (format == .html) "<a href=\"#" else "[");
    if (format == .html) {
        try anchor(w, index);
        try w.writeAll("\">");
        try escape(w, label, format);
        try w.writeAll("</a>");
    } else {
        try escape(w, label, format);
        try w.writeAll("](#");
        try anchor(w, index);
        try w.writeAll(")");
    }
}
// YARD {Class#method} references and bare qualified symbols/types are linked.
fn text(w: *std.Io.Writer, value: []const u8, entries: []const Entry, current: []const u8, format: Format) !void {
    var pos: usize = 0;
    while (pos < value.len) {
        if (value[pos] == '{') {
            if (std.mem.indexOfScalarPos(u8, value, pos + 1, '}')) |end| {
                const ref = value[pos + 1 .. end];
                const split = std.mem.indexOfScalar(u8, ref, ' ') orelse ref.len;
                if (resolve(entries, current, ref[0..split])) |idx| {
                    try link(w, if (split < ref.len) ref[split + 1 ..] else ref, idx, format);
                    pos = end + 1;
                    continue;
                }
            }
        }
        var end = pos;
        while (end < value.len and (std.ascii.isAlphanumeric(value[end]) or std.mem.indexOfScalar(u8, "_:#.?!", value[end]) != null)) : (end += 1) {}
        // A sentence's trailing period is punctuation, not a singleton separator.
        if (end > pos + 1 and value[end - 1] == '.') end -= 1;
        if (end > pos) {
            const word = value[pos..end];
            if (resolve(entries, current, word)) |idx| try link(w, word, idx, format) else try escape(w, word, format);
            pos = end;
        } else {
            try escape(w, value[pos .. pos + 1], format);
            pos += 1;
        }
    }
}

/// Writes a complete standalone page or Markdown document. Input text is always escaped.
pub fn generate(w: *std.Io.Writer, entries: []const Entry, title: []const u8, format: Format) !void {
    if (format == .html) {
        try w.writeAll(@embedFile("doc_templates/header.html"));
        try escape(w, title, format);
        try w.writeAll("</title></head><body><header><h1>");
    } else try w.writeAll("# ");
    try escape(w, title, format);
    try w.writeAll(if (format == .html) "</h1><label>Search documentation <input id=\"search\" type=\"search\"></label><ul id=\"results\"></ul></header><nav aria-label=\"Symbols\"><ul>" else "\n\n## Symbols\n\n");
    for (entries, 0..) |entry, i| {
        try w.writeAll(if (format == .html) "<li>" else "- ");
        try link(w, entry.definition.qualified_name, i, format);
        try w.writeAll(if (format == .html) "</li>" else "\n");
    }
    try w.writeAll(if (format == .html) "</ul></nav><main>" else "\n");
    if (entries.len == 0) try w.writeAll("No definitions found.\n");
    for (entries, 0..) |entry, i| {
        const d = entry.definition;
        try w.writeAll(if (format == .html) "<section id=\"" else "<a id=\"");
        try anchor(w, i);
        try w.writeAll(if (format == .html) "\"><h2>" else "\"></a>\n\n## ");
        try escape(w, d.qualified_name, format);
        try w.writeAll(if (format == .html) "</h2><pre class=\"signature\">" else "\n\n");
        try w.print("{s} ", .{if (d.kind == .method) "def" else @tagName(d.kind)});
        try escape(w, d.qualified_name, format);
        if (d.kind == .method) {
            try w.writeAll("(");
            for (d.parameters, 0..) |param, j| {
                if (j != 0) try w.writeAll(", ");
                try escape(w, param, format);
            }
            try w.writeAll(")");
        }
        try w.writeAll(if (format == .html) "</pre><p class=\"source\">" else "\n\nSource: ");
        try escape(w, entry.source, format);
        try w.print(":{d}\n", .{d.location.line});
        try w.writeAll(if (format == .html) "</p><div class=\"comment\">" else "\n");
        try text(w, d.comment.text, entries, d.qualified_name, format);
        try w.writeAll(if (format == .html) "</div>" else "\n\n");
        for (d.comment.tags) |tag| {
            try w.writeAll(if (format == .html) "<div class=\"tag\"><strong>" else "\n\n**");
            try escape(w, if (tag.kind == .unknown) tag.name else @tagName(tag.kind), format);
            try w.writeAll(if (format == .html) "</strong> " else "** ");
            if (tag.kind != .unknown) {
                try escape(w, tag.name, format);
                if (tag.name.len != 0 and tag.types.len == 0) try w.writeAll(" ");
            }
            if (tag.types.len != 0) {
                try w.writeAll(" [");
                try text(w, tag.types, entries, d.qualified_name, format);
                try w.writeAll("] ");
            }
            try w.writeAll(if (tag.kind == .example) (if (format == .markdown) "\n\n<pre>" else "<pre>") else "");
            if (tag.kind == .example) try escape(w, tag.text, .html) else try text(w, tag.text, entries, d.qualified_name, format);
            if (tag.kind == .example) try w.writeAll("</pre>");
            if (format == .html) try w.writeAll("</div>");
        }
        try w.writeAll(if (format == .html) "</section>" else "\n\n");
    }
    if (format == .html) {
        try w.writeAll("</main><script id=\"search-index\" type=\"application/json\">");
        try searchIndex(w, entries, .html);
        try w.writeAll(@embedFile("doc_templates/footer.html"));
    }
}
fn json(w: *std.Io.Writer, value: []const u8) !void {
    try w.writeByte('"');
    for (value) |c| switch (c) {
        '"', '\\' => {
            try w.writeByte('\\');
            try w.writeByte(c);
        },
        0...31, '<', '>', '&' => try w.print("\\u{X:0>4}", .{@as(u16, c)}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}
/// JSON safe for both a standalone file and an embedded script element.
pub fn searchIndex(w: *std.Io.Writer, entries: []const Entry, format: Format) !void {
    try w.writeAll("[");
    for (entries, 0..) |entry, i| {
        if (i != 0) try w.writeAll(",");
        try w.writeAll("{\"name\":");
        try json(w, entry.definition.qualified_name);
        try w.writeAll(",\"kind\":");
        try json(w, @tagName(entry.definition.kind));
        try w.writeAll(",\"summary\":");
        try json(w, entry.definition.comment.text);
        try w.print(",\"url\":\"index.{s}#symbol-{d}\"}}", .{ if (format == .html) "html" else "md", i });
    }
    try w.writeAll("]");
}

const fixtures = [_]Entry{
    .{ .source = "a.fola", .definition = .{ .kind = .class, .name = "Service", .qualified_name = "Shop::Service", .location = .none(), .comment = .{ .text = "Use {#fetch fetch it} or Other. <script>alert(1)</script>", .tags = &.{} } } },
    .{ .source = "a.fola", .definition = .{ .kind = .method, .name = "fetch", .qualified_name = "Shop::Service#fetch", .location = .none(), .parameters = &.{"key = \"<x>\""}, .comment = .{ .text = "See {Shop::Service} and {Missing}.", .tags = &.{
        .{ .kind = .param, .name = "key", .types = "Other", .text = "lookup" },
        .{ .kind = .example, .text = "Usage\n  fetch(\"<x>\")\n    .first" },
        .{ .kind = .@"return", .types = "Shop::Service", .text = "result" },
        .{ .kind = .raise, .types = "Error", .text = "failure" },
        .{ .kind = .unknown, .name = "see", .text = "Other" },
    } } } },
    .{ .source = "b.fola", .definition = .{ .kind = .class, .name = "Other", .qualified_name = "Other", .location = .none(), .comment = .{ .text = "</script>\n\"\\\t", .tags = &.{} } } },
};
fn contains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}
test "HTML template, scoped and cross-file links, signatures and safe text" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try generate(&out.writer, &fixtures, "API <unsafe>", .html);
    const html = out.written();
    try contains(html, "<!doctype html>");
    try contains(html, "API &lt;unsafe&gt;");
    try contains(html, "<a href=\"#symbol-1\">fetch it</a>");
    try contains(html, "<a href=\"#symbol-2\">Other</a>");
    try contains(html, "<a href=\"#symbol-0\">Shop::Service</a>");
    try contains(html, "{Missing}");
    try contains(html, "key = &quot;&lt;x&gt;&quot;");
    try contains(html, "&lt;script&gt;alert(1)&lt;/script&gt;");
    try contains(html, "  fetch(&quot;&lt;x&gt;&quot;)\n    .first");
    try contains(html, "id=\"search-index\"");
    try std.testing.expect(std.mem.indexOf(u8, html, "<script>alert") == null);
}
test "Markdown navigation, explicit anchors, annotations and escaped syntax" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try generate(&out.writer, &fixtures, "API [v1]", .markdown);
    try contains(out.written(), "# API \\[v1\\]");
    try contains(out.written(), "[fetch it](#symbol-1)");
    try contains(out.written(), "<a id=\"symbol-1\"></a>");
    try contains(out.written(), "**param** key [[Other](#symbol-2)] lookup");
    try contains(out.written(), "<pre>Usage\n  fetch(&quot;&lt;x&gt;&quot;)\n    .first</pre>");
}
test "search index round trips JSON, escapes script termination and uses correct output URLs" {
    for ([_]Format{ .html, .markdown }) |format| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try searchIndex(&out.writer, &fixtures, format);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 3), parsed.value.array.items.len);
        const last = parsed.value.array.items[2].object;
        try std.testing.expectEqualStrings(fixtures[2].definition.comment.text, last.get("summary").?.string);
        try std.testing.expectEqualStrings(if (format == .html) "index.html#symbol-2" else "index.md#symbol-2", last.get("url").?.string);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "</script>") == null);
    }
}
test "empty documentation and duplicate names have unique anchors" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try generate(&out.writer, &.{}, "Empty", .html);
    try contains(out.written(), "No definitions found.");
    try contains(out.written(), "application/json\">[]");
    out.clearRetainingCapacity();
    try generate(&out.writer, &.{ fixtures[0], fixtures[0] }, "Reopened", .html);
    try contains(out.written(), "section id=\"symbol-0\"");
    try contains(out.written(), "section id=\"symbol-1\"");
    try std.testing.expect(resolve(&fixtures, "Shop::Service#fetch", "Missing") == null);
}

test "references distinguish singleton methods and lexical namespaces" {
    const entries = [_]Entry{
        .{ .source = "api.fola", .definition = .{ .kind = .module, .name = "Shop", .qualified_name = "Shop", .location = .none(), .comment = .{ .text = "", .tags = &.{} } } },
        fixtures[0],
        fixtures[1],
        .{ .source = "api.fola", .definition = .{ .kind = .method, .method_kind = .singleton, .name = "build", .qualified_name = "Shop::Service.build", .location = .none(), .comment = .{ .text = "", .tags = &.{} } } },
    };
    try std.testing.expectEqual(@as(?usize, 3), resolve(&entries, "Shop::Service#fetch", ".build"));
    try std.testing.expectEqual(@as(?usize, 2), resolve(&entries, "Shop::Service.build", "#fetch"));
    try std.testing.expectEqual(@as(?usize, 1), resolve(&entries, "Shop::Service#fetch", "Service"));
    try std.testing.expectEqual(@as(?usize, 1), resolve(&entries, "Shop", "Service"));
    try std.testing.expectEqual(@as(?usize, null), resolve(&entries, "Shop", "build"));
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try text(&out.writer, "Shop::Service.", &entries, "Shop", .html);
    try std.testing.expectEqualStrings("<a href=\"#symbol-1\">Shop::Service</a>.", out.written());
}
