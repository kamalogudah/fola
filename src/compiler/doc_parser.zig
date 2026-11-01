//! RDoc/YARD extraction from source and its translated AST.
//! Results own all text in an arena and remain valid after the source/AST is freed.
const std = @import("std");
const ast = @import("ast");
const prism = @import("prism.zig");
const PrismComment = opaque {};
extern fn pm_parser_comments_each(*const prism.pm_parser_t, *const fn (*const PrismComment, ?*anyopaque) callconv(.c) void, ?*anyopaque) void;
extern fn pm_comment_location(*const PrismComment) prism.pm_location_t;
fn markComment(comment: *const PrismComment, context: ?*anyopaque) callconv(.c) void {
    const marks: *[]bool = @ptrCast(@alignCast(context.?));
    const loc = pm_comment_location(comment);
    if (loc.start < marks.len) marks.*[loc.start] = true;
}

pub const TagKind = enum { param, @"return", raise, example, unknown };
pub const Tag = struct {
    kind: TagKind,
    name: []const u8 = "",
    types: []const u8 = "",
    text: []const u8 = "",
};
pub const Comment = struct { text: []const u8, tags: []const Tag };
pub const Definition = struct {
    kind: enum { method, class, module },
    name: []const u8,
    qualified_name: []const u8,
    location: ast.Location,
    method_kind: ast.MethodKind = .instance,
    /// Source spelling of each parameter (including defaults and annotations).
    parameters: []const []const u8 = &.{},
    comment: Comment,
};
pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    definitions: []const Definition,
    pub fn deinit(self: *Document) void {
        self.arena.deinit();
    }
};

/// Extract definitions in source order. Only immediately preceding, standalone
/// `#` lines attach; blank source lines and intervening code break association.
/// Undocumented definitions are included so generators can still link to them.
pub fn extract(backing: std.mem.Allocator, source: []const u8, root: ast.Node) !Document {
    var result = Document{ .arena = std.heap.ArenaAllocator.init(backing), .definitions = &.{} };
    errdefer result.deinit();
    const a = result.arena.allocator();
    const marks = try a.alloc(bool, source.len);
    @memset(marks, false);
    const pa = prism.pm_arena_new();
    defer prism.pm_arena_free(pa);
    const parser = prism.pm_parser_new(pa, source.ptr, source.len, null);
    defer prism.pm_parser_free(parser);
    _ = prism.pm_parse(parser);
    var comment_starts = marks;
    pm_parser_comments_each(parser, markComment, @ptrCast(&comment_starts));
    var builder = Builder{ .a = a, .source = source, .comment_starts = marks };
    try builder.walk(root, "");
    result.definitions = try builder.defs.toOwnedSlice(builder.a);
    return result;
}

const Builder = struct {
    a: std.mem.Allocator,
    source: []const u8,
    comment_starts: ?[]const bool = null,
    defs: std.ArrayList(Definition) = .empty,

    fn walk(self: *Builder, node: ast.Node, scope: []const u8) std.mem.Allocator.Error!void {
        var child_scope = scope;
        switch (node) {
            .def, .class_def, .module_def => {
                const loc = switch (node) {
                    inline else => |p| p.loc,
                };
                const name = switch (node) {
                    .def => |p| p.name,
                    .class_def => |p| p.name,
                    .module_def => |p| p.name,
                    else => unreachable,
                };
                const kind: @FieldType(Definition, "kind") = switch (node) {
                    .def => .method,
                    .class_def => .class,
                    else => .module,
                };
                const singleton = node == .def and node.def.kind == .singleton;
                const qualified = if (scope.len == 0) try self.a.dupe(u8, name) else try std.fmt.allocPrint(self.a, "{s}{s}{s}", .{ scope, if (kind == .method) (if (singleton) "." else "#") else "::", name });
                var params: std.ArrayList([]const u8) = .empty;
                if (node == .def) for (node.def.params) |param| {
                    // Locations retain the full spelling of defaults and types.
                    const start = @min(param.loc.offset, self.source.len);
                    const end = @min(start + param.loc.length, self.source.len);
                    try params.append(self.a, try self.a.dupe(u8, if (end > start) self.source[start..end] else param.name));
                };
                try self.defs.append(self.a, .{
                    .kind = kind,
                    .name = try self.a.dupe(u8, name),
                    .qualified_name = qualified,
                    .location = loc,
                    .method_kind = if (singleton) .singleton else .instance,
                    .parameters = try params.toOwnedSlice(self.a),
                    .comment = try parseComment(self.a, self.preceding(loc.offset)),
                });
                if (kind != .method) child_scope = qualified;
            },
            else => {},
        }
        // Visit all AST children, including definitions inside control flow.
        switch (node) {
            inline else => |payload| inline for (std.meta.fields(@TypeOf(payload.*))) |field| {
                const value = @field(payload.*, field.name);
                if (field.type == ast.Node) try self.walk(value, child_scope) else if (field.type == ?ast.Node) {
                    if (value) |child| try self.walk(child, child_scope);
                } else if (field.type == []ast.Node or field.type == []const ast.Node) {
                    for (value) |child| try self.walk(child, child_scope);
                } else if (field.type == []ast.ElsifBranch) {
                    for (value) |branch| {
                        try self.walk(branch.condition, child_scope);
                        try self.walk(branch.body, child_scope);
                    }
                }
            },
        }
    }

    fn preceding(self: *Builder, offset: usize) []const u8 {
        var end = @min(offset, self.source.len);
        while (end > 0 and self.source[end - 1] != '\n') : (end -= 1) {}
        // A definition following other code on its line has no leading docs.
        if (std.mem.trim(u8, self.source[end..@min(offset, self.source.len)], " \t\r").len != 0) return "";
        var start = end;
        while (start > 0) {
            const prev_end = start - 1;
            const prev_start = if (std.mem.lastIndexOfScalar(u8, self.source[0..prev_end], '\n')) |i| i + 1 else 0;
            const line = std.mem.trimStart(u8, self.source[prev_start..prev_end], " \t\r");
            if (!std.mem.startsWith(u8, line, "#") or std.mem.startsWith(u8, line, "#!")) break;
            if (self.comment_starts) |marks| {
                const hash = prev_start + (self.source[prev_start..prev_end].len - line.len);
                if (!marks[hash]) break;
            }
            start = prev_start;
        }
        return self.source[start..end];
    }
};

/// Parse a contiguous RDoc block, preserving markup and example indentation.
/// Unknown annotations are retained rather than silently discarded.
/// Allocations belong to `allocator` (normally the document arena).
pub fn parseComment(allocator: std.mem.Allocator, block: []const u8) !Comment {
    var body: std.ArrayList(u8) = .empty;
    var tags: std.ArrayList(Tag) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, block, "\r\n"), '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trimStart(u8, std.mem.trimEnd(u8, raw, "\r"), " \t");
        if (std.mem.startsWith(u8, line, "#")) line = line[1..];
        if (std.mem.startsWith(u8, line, " ")) line = line[1..];
        if (std.mem.startsWith(u8, line, "@")) {
            const stop = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
            const label = line[1..stop];
            var rest = std.mem.trim(u8, line[stop..], " \t");
            var tag = Tag{ .kind = if (std.mem.eql(u8, label, "param")) .param else if (std.mem.eql(u8, label, "return")) .@"return" else if (std.mem.eql(u8, label, "raise")) .raise else if (std.mem.eql(u8, label, "example")) .example else .unknown };
            if (tag.kind == .unknown) tag.name = try allocator.dupe(u8, label);
            // YARD accepts both `@param [Type] name` and `@param name [Type]`.
            if (tag.kind == .param and !std.mem.startsWith(u8, rest, "[")) tag.name = try takeWord(allocator, &rest);
            if (std.mem.startsWith(u8, rest, "[")) {
                var depth: usize = 0;
                for (rest, 0..) |ch, i| {
                    if (ch == '[') depth += 1;
                    if (ch == ']') {
                        depth -= 1;
                        if (depth == 0) {
                            tag.types = try allocator.dupe(u8, rest[1..i]);
                            rest = std.mem.trimStart(u8, rest[i + 1 ..], " \t");
                            break;
                        }
                    }
                }
            }
            if (tag.kind == .param and tag.name.len == 0) tag.name = try takeWord(allocator, &rest);
            tag.text = try allocator.dupe(u8, rest);
            try tags.append(allocator, tag);
        } else if (tags.items.len > 0) {
            const tag = &tags.items[tags.items.len - 1];
            const old = tag.text;
            tag.text = try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ old, line });
            allocator.free(old);
        } else {
            if (body.items.len > 0) try body.append(allocator, '\n');
            try body.appendSlice(allocator, line);
        }
    }
    return .{ .text = try body.toOwnedSlice(allocator), .tags = try tags.toOwnedSlice(allocator) };
}

fn takeWord(a: std.mem.Allocator, rest: *[]const u8) ![]const u8 {
    const end = std.mem.indexOfAny(u8, rest.*, " \t") orelse rest.len;
    const word = try a.dupe(u8, rest.*[0..end]);
    rest.* = std.mem.trimStart(u8, rest.*[end..], " \t");
    return word;
}

test "RDoc markup, YARD types, continuations and examples" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const doc = try parseComment(arena.allocator(),
        \\# = Heading
        \\#
        \\# A paragraph with +code+.
        \\# @param [Hash{String => Array[Integer]}, nil] values input
        \\#   continued
        \\# @param limit [Integer] maximum
        \\# @return [Array<String>] results
        \\# @raise [ArgumentError] invalid values
        \\# @example Usage
        \\#   service.call({})
        \\#     .first
        \\# @see Other
    );
    try std.testing.expectEqualStrings("= Heading\n\nA paragraph with +code+.", doc.text);
    try std.testing.expectEqual(@as(usize, 6), doc.tags.len);
    try std.testing.expectEqualStrings("values", doc.tags[0].name);
    try std.testing.expectEqualStrings("Hash{String => Array[Integer]}, nil", doc.tags[0].types);
    try std.testing.expectEqualStrings("input\n  continued", doc.tags[0].text);
    try std.testing.expectEqualStrings("limit", doc.tags[1].name);
    try std.testing.expectEqualStrings("Integer", doc.tags[1].types);
    try std.testing.expectEqual(TagKind.@"return", doc.tags[2].kind);
    try std.testing.expectEqual(TagKind.raise, doc.tags[3].kind);
    try std.testing.expectEqualStrings("Usage\n  service.call({})\n    .first", doc.tags[4].text);
    try std.testing.expectEqualStrings("see", doc.tags[5].name);
}

test "extract associates comments with real AST definitions and preserves signatures" {
    const translator = @import("translator.zig");
    const source =
        \\# Namespace
        \\module Shop
        \\  # A service
        \\  class Service
        \\    # Fetch something
        \\    # @param [String] key lookup key
        \\    # @return [String, nil] result
        \\    def fetch(key, limit = 2, *args, strict: true, **options, &block)
        \\      "# not a doc"
        \\    end
        \\    # Constructor
        \\    def self.build()
        \\    end
        \\    # Detached
        \\
        \\    def undocumented
        \\    end
        \\    value = 1 # inline
        \\    def other
        \\    end
        \\  end
        \\end
    ;
    const pa = prism.pm_arena_new();
    defer prism.pm_arena_free(pa);
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    var trans = translator.Translator.init(std.testing.allocator, &tree, source);
    defer trans.deinit();
    const root = translator.translate(&trans, prism.parse(pa, source));
    try std.testing.expect(!trans.hasErrors());
    var doc = try extract(std.testing.allocator, source, root);
    defer doc.deinit();
    try std.testing.expectEqual(@as(usize, 6), doc.definitions.len);
    try std.testing.expectEqualStrings("Namespace", doc.definitions[0].comment.text);
    try std.testing.expectEqualStrings("Shop::Service", doc.definitions[1].qualified_name);
    const method = doc.definitions[2];
    try std.testing.expectEqualStrings("Shop::Service#fetch", method.qualified_name);
    try std.testing.expectEqualStrings("Fetch something", method.comment.text);
    try std.testing.expectEqual(@as(usize, 6), method.parameters.len);
    try std.testing.expectEqualStrings("limit = 2", method.parameters[1]);
    try std.testing.expectEqualStrings("*args", method.parameters[2]);
    try std.testing.expectEqualStrings("**options", method.parameters[4]);
    try std.testing.expectEqualStrings("&block", method.parameters[5]);
    try std.testing.expectEqualStrings("Shop::Service.build", doc.definitions[3].qualified_name);
    try std.testing.expectEqualStrings("", doc.definitions[4].comment.text);
    try std.testing.expectEqualStrings("", doc.definitions[5].comment.text);
}

test "CRLF, shebang, malformed annotations and empty comments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try parseComment(a, "# Text\r\n# @return [broken\r\n# @param\r\n");
    try std.testing.expectEqualStrings("Text", doc.text);
    try std.testing.expectEqualStrings("[broken", doc.tags[0].text);
    try std.testing.expectEqualStrings("", doc.tags[1].name);
    var b = Builder{ .a = a, .source = "#!/usr/bin/env fola\r\n# Doc\r\ndef x\r\nend" };
    try std.testing.expectEqualStrings("# Doc\r\n", b.preceding(std.mem.indexOf(u8, b.source, "def").?));
}

test "comment-looking lines in embedded documentation do not attach" {
    const translator = @import("translator.zig");
    const source = "=begin\n# Fake documentation\n=end\n# Real documentation\ndef real\nend\n";
    const pa = prism.pm_arena_new();
    defer prism.pm_arena_free(pa);
    var tree = ast.Ast.init(std.testing.allocator);
    defer tree.deinit();
    var trans = translator.Translator.init(std.testing.allocator, &tree, source);
    defer trans.deinit();
    const root = translator.translate(&trans, prism.parse(pa, source));
    var doc = try extract(std.testing.allocator, source, root);
    defer doc.deinit();
    try std.testing.expectEqualStrings("Real documentation", doc.definitions[0].comment.text);
}
