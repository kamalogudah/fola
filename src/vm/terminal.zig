//! Pure terminal-output helpers for `Fola::CLI`'s UI classes: ANSI styles,
//! display width, aligned tables, progress-bar lines, and spinner frames.
//! The evaluator (`eval.zig`) owns the runtime objects; nothing here
//! touches a `Value`.

const std = @import("std");

// --- styles ------------------------------------------------------------------

const Style = struct { name: []const u8, code: u8 };

/// The style names `Color.colorize` and `set_color` accept, with their SGR
/// codes.
pub const styles = [_]Style{
    .{ .name = "clear", .code = 0 },          .{ .name = "bold", .code = 1 },
    .{ .name = "dim", .code = 2 },            .{ .name = "italic", .code = 3 },
    .{ .name = "underline", .code = 4 },      .{ .name = "blink", .code = 5 },
    .{ .name = "reverse", .code = 7 },        .{ .name = "black", .code = 30 },
    .{ .name = "red", .code = 31 },           .{ .name = "green", .code = 32 },
    .{ .name = "yellow", .code = 33 },        .{ .name = "blue", .code = 34 },
    .{ .name = "magenta", .code = 35 },       .{ .name = "cyan", .code = 36 },
    .{ .name = "white", .code = 37 },         .{ .name = "on_black", .code = 40 },
    .{ .name = "on_red", .code = 41 },        .{ .name = "on_green", .code = 42 },
    .{ .name = "on_yellow", .code = 43 },     .{ .name = "on_blue", .code = 44 },
    .{ .name = "on_magenta", .code = 45 },    .{ .name = "on_cyan", .code = 46 },
    .{ .name = "on_white", .code = 47 },      .{ .name = "bright_black", .code = 90 },
    .{ .name = "bright_red", .code = 91 },    .{ .name = "bright_green", .code = 92 },
    .{ .name = "bright_yellow", .code = 93 }, .{ .name = "bright_blue", .code = 94 },
    .{ .name = "bright_magenta", .code = 95 }, .{ .name = "bright_cyan", .code = 96 },
    .{ .name = "bright_white", .code = 97 },
};

/// The SGR code of the style `name`; `null` for an unknown one.
pub fn styleCode(name: []const u8) ?u8 {
    for (styles) |s| if (std.mem.eql(u8, s.name, name)) return s.code;
    return null;
}

/// `text` wrapped in the escape for `codes` and a reset; just `text` when
/// there are no codes.
pub fn writeStyled(writer: *std.Io.Writer, text: []const u8, codes: []const u8) std.Io.Writer.Error!void {
    if (codes.len == 0) return writer.writeAll(text);
    try writer.writeAll("\x1b[");
    for (codes, 0..) |code, i| try writer.print("{s}{d}", .{ if (i == 0) "" else ";", code });
    try writer.print("m{s}\x1b[0m", .{text});
}

/// The length of the ANSI escape sequence at `text[i]` (CSI `ESC [ ... X`
/// or a two-byte `ESC X`), or 0 if none starts there.
fn escapeLength(text: []const u8, i: usize) usize {
    if (text[i] != 0x1b or i + 1 >= text.len) return 0;
    if (text[i + 1] != '[') return 2;
    var j = i + 2;
    while (j < text.len) : (j += 1) {
        if (text[j] >= 0x40 and text[j] <= 0x7e) return j + 1 - i;
    }
    return text.len - i;
}

/// `text` without its ANSI escape sequences.
pub fn strip(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < text.len) {
        const skip = escapeLength(text, i);
        if (skip > 0) {
            i += skip;
            continue;
        }
        try out.append(allocator, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Columns a code point takes: 0 for combining marks, 2 for wide East
/// Asian characters and emoji, 1 otherwise.
fn codepointWidth(cp: u21) usize {
    if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return 0;
    if ((cp >= 0x300 and cp <= 0x36f) or cp == 0x200b or cp == 0x200d or (cp >= 0xfe00 and cp <= 0xfe0f)) return 0;
    const wide = (cp >= 0x1100 and cp <= 0x115f) or
        (cp >= 0x2e80 and cp <= 0x303e) or
        (cp >= 0x3041 and cp <= 0x33ff) or
        (cp >= 0x3400 and cp <= 0x4dbf) or
        (cp >= 0x4e00 and cp <= 0x9fff) or
        (cp >= 0xa000 and cp <= 0xa4cf) or
        (cp >= 0xac00 and cp <= 0xd7a3) or
        (cp >= 0xf900 and cp <= 0xfaff) or
        (cp >= 0xfe30 and cp <= 0xfe4f) or
        (cp >= 0xff00 and cp <= 0xff60) or
        (cp >= 0xffe0 and cp <= 0xffe6) or
        (cp >= 0x1f300 and cp <= 0x1f64f) or
        (cp >= 0x1f900 and cp <= 0x1f9ff) or
        (cp >= 0x20000 and cp <= 0x3fffd);
    return if (wide) 2 else 1;
}

/// The columns `text` fills on a terminal: escapes take none, wide
/// characters two. Invalid UTF-8 counts a column per byte.
pub fn displayWidth(text: []const u8) usize {
    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const skip = escapeLength(text, i);
        if (skip > 0) {
            i += skip;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            width += 1;
            i += 1;
            continue;
        };
        if (i + len > text.len) {
            width += 1;
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(text[i .. i + len]) catch {
            width += 1;
            i += 1;
            continue;
        };
        width += codepointWidth(cp);
        i += len;
    }
    return width;
}

// --- tables ------------------------------------------------------------------

/// How a table column's cells are aligned.
pub const Align = enum { left, right, center };

/// `plain` is space-separated columns (Thor's `print_table`); the others
/// draw borders.
pub const TableStyle = enum { plain, ascii, unicode, markdown };

const Border = struct {
    h: []const u8,
    v: []const u8,
    top: [3][]const u8,
    mid: [3][]const u8,
    bottom: [3][]const u8,
};

const ascii_border: Border = .{ .h = "-", .v = "|", .top = .{ "+", "+", "+" }, .mid = .{ "+", "+", "+" }, .bottom = .{ "+", "+", "+" } };
const unicode_border: Border = .{ .h = "─", .v = "│", .top = .{ "┌", "┬", "┐" }, .mid = .{ "├", "┼", "┤" }, .bottom = .{ "└", "┴", "┘" } };

/// A table for `print_table`/`Fola::CLI::Table`: optional headers, rows of
/// cells, and per-column alignment.
pub const Table = struct {
    headers: ?[]const []const u8 = null,
    rows: []const []const []const u8,
    /// Per column; columns past the end are left-aligned.
    aligns: []const Align = &.{},
    style: TableStyle = .plain,
    /// Spaces before each line.
    indent: usize = 0,
};

fn columnAlign(table: Table, column: usize) Align {
    return if (column < table.aligns.len) table.aligns[column] else .left;
}

fn cell(row: []const []const u8, column: usize) []const u8 {
    return if (column < row.len) row[column] else "";
}

fn writePadded(writer: *std.Io.Writer, text: []const u8, width: usize, alignment: Align, pad_end: bool) std.Io.Writer.Error!void {
    const slack = width -| displayWidth(text);
    const before = switch (alignment) {
        .left => 0,
        .right => slack,
        .center => slack / 2,
    };
    try writer.splatByteAll(' ', before);
    try writer.writeAll(text);
    if (pad_end) try writer.splatByteAll(' ', slack - before);
}

fn writeRule(writer: *std.Io.Writer, widths: []const usize, border: Border, corners: [3][]const u8, indent: usize) std.Io.Writer.Error!void {
    try writer.splatByteAll(' ', indent);
    try writer.writeAll(corners[0]);
    for (widths, 0..) |w, i| {
        if (i > 0) try writer.writeAll(corners[1]);
        for (0..w + 2) |_| try writer.writeAll(border.h);
    }
    try writer.writeAll(corners[2]);
    try writer.writeAll("\n");
}

fn writeBorderedRow(writer: *std.Io.Writer, table: Table, row: []const []const u8, widths: []const usize, v: []const u8) std.Io.Writer.Error!void {
    try writer.splatByteAll(' ', table.indent);
    try writer.writeAll(v);
    for (widths, 0..) |w, i| {
        try writer.writeAll(" ");
        try writePadded(writer, cell(row, i), w, columnAlign(table, i), true);
        try writer.writeAll(" ");
        try writer.writeAll(v);
    }
    try writer.writeAll("\n");
}

fn writePlainRow(writer: *std.Io.Writer, table: Table, row: []const []const u8, widths: []const usize) std.Io.Writer.Error!void {
    // The last non-empty cell isn't padded, so lines carry no trailing spaces.
    var last: usize = 0;
    for (0..widths.len) |i| if (cell(row, i).len > 0) {
        last = i + 1;
    };
    try writer.splatByteAll(' ', table.indent);
    for (0..last) |i| {
        if (i > 0) try writer.writeAll("  ");
        try writePadded(writer, cell(row, i), widths[i], columnAlign(table, i), i + 1 < last);
    }
    try writer.writeAll("\n");
}

/// Write `table`, every column as wide as its widest cell (by display
/// width, so colored and wide text line up).
pub fn writeTable(writer: *std.Io.Writer, allocator: std.mem.Allocator, table: Table) !void {
    var columns: usize = if (table.headers) |h| h.len else 0;
    for (table.rows) |row| columns = @max(columns, row.len);
    if (columns == 0) return;
    const widths = try allocator.alloc(usize, columns);
    defer allocator.free(widths);
    @memset(widths, if (table.style == .markdown) 3 else 0);
    if (table.headers) |h| for (h, 0..) |text, i| {
        widths[i] = @max(widths[i], displayWidth(text));
    };
    for (table.rows) |row| for (row, 0..) |text, i| {
        widths[i] = @max(widths[i], displayWidth(text));
    };

    switch (table.style) {
        .plain => {
            if (table.headers) |h| try writePlainRow(writer, table, h, widths);
            for (table.rows) |row| try writePlainRow(writer, table, row, widths);
        },
        .markdown => {
            const header: []const []const u8 = table.headers orelse &.{};
            try writeBorderedRow(writer, table, header, widths, "|");
            try writer.splatByteAll(' ', table.indent);
            try writer.writeAll("|");
            for (widths, 0..) |w, i| {
                const a = columnAlign(table, i);
                try writer.writeAll(if (a == .center) ":" else "-");
                try writer.splatByteAll('-', w);
                try writer.writeAll(if (a == .left) "-" else ":");
                try writer.writeAll("|");
            }
            try writer.writeAll("\n");
            for (table.rows) |row| try writeBorderedRow(writer, table, row, widths, "|");
        },
        .ascii, .unicode => {
            const border = if (table.style == .ascii) ascii_border else unicode_border;
            try writeRule(writer, widths, border, border.top, table.indent);
            if (table.headers) |h| {
                try writeBorderedRow(writer, table, h, widths, border.v);
                try writeRule(writer, widths, border, border.mid, table.indent);
            }
            for (table.rows) |row| try writeBorderedRow(writer, table, row, widths, border.v);
            try writeRule(writer, widths, border, border.bottom, table.indent);
        },
    }
}

// --- progress bars -----------------------------------------------------------

/// The progress bar format when the bar has a title.
pub const default_bar_format = ":title [:bar] :percent (:current/:total)";
/// The progress bar format when it has none.
pub const untitled_bar_format = "[:bar] :percent (:current/:total)";

/// The state of a progress bar (`Fola::CLI::ProgressBar`).
pub const Bar = struct {
    current: u64 = 0,
    total: u64,
    width: usize = 30,
    title: []const u8 = "",
    format: ?[]const u8 = null,
    complete: []const u8 = "=",
    incomplete: []const u8 = " ",
    head: []const u8 = ">",

    /// Whole percent done, rounded down; an empty bar (`total` 0) is done.
    pub fn percent(bar: Bar) u64 {
        if (bar.total == 0) return 100;
        return @min(bar.current, bar.total) * 100 / bar.total;
    }
};

/// Write `bar`'s line: its format with `:title`, `:bar`, `:percent`
/// (padded to four columns so the line doesn't shift), `:current`, and
/// `:total` filled in.
pub fn writeBar(writer: *std.Io.Writer, bar: Bar) std.Io.Writer.Error!void {
    const format = bar.format orelse if (bar.title.len > 0) default_bar_format else untitled_bar_format;
    const tokens = [_][]const u8{ ":title", ":bar", ":percent", ":current", ":total" };
    var i: usize = 0;
    outer: while (i < format.len) {
        if (format[i] == ':') for (tokens) |token| {
            if (!std.mem.startsWith(u8, format[i..], token)) continue;
            i += token.len;
            switch (token[1]) {
                't' => if (token[2] == 'i') try writer.writeAll(bar.title) else try writer.print("{d}", .{bar.total}),
                'b' => try writeBarFill(writer, bar),
                'p' => try writer.print("{d: >3}%", .{bar.percent()}),
                'c' => try writer.print("{d}", .{bar.current}),
                else => unreachable,
            }
            continue :outer;
        };
        try writer.writeByte(format[i]);
        i += 1;
    }
}

fn writeBarFill(writer: *std.Io.Writer, bar: Bar) std.Io.Writer.Error!void {
    const done = @min(bar.current, bar.total);
    const filled: usize = if (bar.total == 0) bar.width else @intCast(@as(u128, done) * bar.width / bar.total);
    const with_head = filled > 0 and filled < bar.width and bar.head.len > 0;
    for (0..filled) |k| try writer.writeAll(if (with_head and k == filled - 1) bar.head else bar.complete);
    for (filled..bar.width) |_| try writer.writeAll(bar.incomplete);
}

/// Redraw a line in place: a carriage return, `line`, and spaces over
/// whatever the last draw (`previous` columns wide) left past it. Returns
/// `line`'s width, the next draw's `previous`.
pub fn writeRedraw(writer: *std.Io.Writer, line: []const u8, previous: usize) std.Io.Writer.Error!usize {
    const width = displayWidth(line);
    try writer.writeAll("\r");
    try writer.writeAll(line);
    try writer.splatByteAll(' ', previous -| width);
    return width;
}

// --- spinners ----------------------------------------------------------------

/// The built-in spinner animations.
pub const SpinnerStyle = enum { line, dots, arrow, bounce, circle };

/// The frames `style` cycles through.
pub fn spinnerFrames(style: SpinnerStyle) []const []const u8 {
    return switch (style) {
        .line => &.{ "|", "/", "-", "\\" },
        .dots => &.{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" },
        .arrow => &.{ "←", "↖", "↑", "↗", "→", "↘", "↓", "↙" },
        .bounce => &.{ "⠁", "⠂", "⠄", "⠂" },
        .circle => &.{ "◐", "◓", "◑", "◒" },
    };
}

/// What a spinner shows when it finishes successfully.
pub const success_mark = "✔";
/// What a spinner shows when it fails.
pub const failure_mark = "✖";

// --- tests -------------------------------------------------------------------

test "styles, stripping, and width" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try writeStyled(&out.writer, "hi", &.{ styleCode("bold").?, styleCode("red").? });
    try std.testing.expectEqualStrings("\x1b[1;31mhi\x1b[0m", out.written());
    const plain = try strip(a, out.written());
    defer a.free(plain);
    try std.testing.expectEqualStrings("hi", plain);
    try std.testing.expectEqual(@as(usize, 2), displayWidth(out.written()));
    try std.testing.expectEqual(@as(usize, 4), displayWidth("日本"));
    try std.testing.expectEqual(@as(usize, 4), displayWidth("café"));
    try std.testing.expectEqual(@as(usize, 1), displayWidth("e\u{301}"));
    try std.testing.expect(styleCode("purple") == null);

    out.clearRetainingCapacity();
    try writeStyled(&out.writer, "plain", &.{});
    try std.testing.expectEqualStrings("plain", out.written());
}

fn renderTable(table: Table) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    try writeTable(&out.writer, std.testing.allocator, table);
    return out.toOwnedSlice();
}

const sample_rows = [_][]const []const u8{
    &.{ "Ada", "36" },
    &.{ "Grace", "112" },
};

test "plain tables align columns without trailing spaces" {
    const text = try renderTable(.{ .headers = &.{ "Name", "Age" }, .rows = &sample_rows, .aligns = &.{ .left, .right }, .indent = 2 });
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        \\  Name   Age
        \\  Ada     36
        \\  Grace  112
        \\
    , text);
    const ragged = try renderTable(.{ .rows = &.{ &.{ "a", "b", "c" }, &.{"long"} } });
    defer std.testing.allocator.free(ragged);
    try std.testing.expectEqualStrings("a     b  c\nlong\n", ragged);
}

test "bordered tables" {
    const ascii = try renderTable(.{ .headers = &.{ "Name", "Age" }, .rows = &sample_rows, .aligns = &.{ .left, .right }, .style = .ascii });
    defer std.testing.allocator.free(ascii);
    try std.testing.expectEqualStrings(
        \\+-------+-----+
        \\| Name  | Age |
        \\+-------+-----+
        \\| Ada   |  36 |
        \\| Grace | 112 |
        \\+-------+-----+
        \\
    , ascii);
    const unicode = try renderTable(.{ .rows = &.{ &.{ "日本", "x" }, &.{ "ab", "\x1b[31my\x1b[0m" } }, .style = .unicode, .aligns = &.{.center} });
    defer std.testing.allocator.free(unicode);
    try std.testing.expectEqualStrings(
        \\┌──────┬───┐
        \\│ 日本 │ x │
        \\│  ab  │
    ++ " \x1b[31my\x1b[0m" ++
        \\ │
        \\└──────┴───┘
        \\
    , unicode);
    const markdown = try renderTable(.{ .headers = &.{ "Name", "Age" }, .rows = &sample_rows, .aligns = &.{ .left, .right }, .style = .markdown });
    defer std.testing.allocator.free(markdown);
    try std.testing.expectEqualStrings(
        \\| Name  | Age |
        \\|-------|----:|
        \\| Ada   |  36 |
        \\| Grace | 112 |
        \\
    , markdown);
}

fn renderBar(bar: Bar) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    try writeBar(&out.writer, bar);
    return out.toOwnedSlice();
}

test "progress bar lines" {
    const a = std.testing.allocator;
    const start = try renderBar(.{ .total = 10, .width = 10 });
    defer a.free(start);
    try std.testing.expectEqualStrings("[          ]   0% (0/10)", start);
    const half = try renderBar(.{ .current = 5, .total = 10, .width = 10, .title = "Copying" });
    defer a.free(half);
    try std.testing.expectEqualStrings("Copying [====>     ]  50% (5/10)", half);
    const done = try renderBar(.{ .current = 12, .total = 10, .width = 4, .format = ":bar|:percent|:current/:total :unknown" });
    defer a.free(done);
    try std.testing.expectEqualStrings("====|100%|12/10 :unknown", done);
    const empty = try renderBar(.{ .total = 0, .width = 3, .complete = "#", .incomplete = "." });
    defer a.free(empty);
    try std.testing.expectEqualStrings("[###] 100% (0/0)", empty);
    const blocks = try renderBar(.{ .current = 1, .total = 4, .width = 4, .complete = "█", .incomplete = "░", .head = "" });
    defer a.free(blocks);
    try std.testing.expectEqualStrings("[█░░░]  25% (1/4)", blocks);
}

test "redraw pads over a longer previous line" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const first = try writeRedraw(&out.writer, "loading...", 0);
    const second = try writeRedraw(&out.writer, "done", first);
    try std.testing.expectEqual(@as(usize, 4), second);
    try std.testing.expectEqualStrings("\rloading...\rdone      ", out.written());
}

test "spinner frames" {
    try std.testing.expectEqual(@as(usize, 4), spinnerFrames(.line).len);
    try std.testing.expectEqualStrings("⠋", spinnerFrames(.dots)[0]);
}
