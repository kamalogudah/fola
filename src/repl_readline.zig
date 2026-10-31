//! Readline owns editing, history, wrapping and completion menus. Color overlays
//! are limited to a single ASCII screen line so cursor geometry stays intact.
const std = @import("std");
const fola = @import("fola");
const support = @import("repl_support.zig");
extern "c" var rl_attempted_completion_function: ?*const fn ([*:0]const u8, c_int, c_int) callconv(.c) ?[*:null]?[*:0]u8;
extern "c" var rl_completer_word_break_characters: [*:0]const u8;
extern "c" var rl_attempted_completion_over: c_int;
extern "c" var rl_line_buffer: [*:0]u8;
extern "c" var rl_point: c_int;
extern "c" var rl_prompt: ?[*:0]const u8;
extern "c" var rl_redisplay_function: ?*const fn () callconv(.c) void;
extern "c" fn rl_redisplay() void;
extern "c" fn rl_get_screen_size(*c_int, *c_int) void;
extern "c" fn rl_completion_matches([*:0]const u8, *const fn ([*:0]const u8, c_int) callconv(.c) ?[*:0]u8) ?[*:null]?[*:0]u8;
extern "c" fn strdup([*:0]const u8) ?[*:0]u8;
extern "c" fn write(c_int, [*]const u8, usize) isize;

var environment: ?*fola.env.Environment = null;
var candidates: std.ArrayList([]const u8) = .empty;
var candidate_index: usize = 0;
var old_breaks: [*:0]const u8 = "";
var old_completion: @TypeOf(rl_attempted_completion_function) = null;
var old_display: @TypeOf(rl_redisplay_function) = null;

pub fn install(env: *fola.env.Environment, color: bool) void {
    environment = env;
    old_breaks = rl_completer_word_break_characters;
    rl_completer_word_break_characters = " \t\n\"\\'`@$><=;|&{(.";
    old_completion = rl_attempted_completion_function;
    old_display = rl_redisplay_function;
    rl_attempted_completion_function = complete;
    if (color) rl_redisplay_function = redisplay;
}
pub fn uninstall() void {
    rl_attempted_completion_function = old_completion;
    rl_redisplay_function = old_display;
    environment = null;
    rl_completer_word_break_characters = old_breaks;
}
fn complete(text: [*:0]const u8, start: c_int, _: c_int) callconv(.c) ?[*:null]?[*:0]u8 {
    rl_attempted_completion_over = 1; // Never fall back to unrelated filenames.
    const env = environment orelse return null;
    candidates = support.completions(std.heap.c_allocator, env, std.mem.span(rl_line_buffer)[0..@intCast(start)], std.mem.span(text)) catch return null;
    defer candidates.deinit(std.heap.c_allocator);
    candidate_index = 0;
    return rl_completion_matches(text, generate);
}
fn generate(_: [*:0]const u8, _: c_int) callconv(.c) ?[*:0]u8 {
    if (candidate_index >= candidates.items.len) return null;
    const name = candidates.items[candidate_index];
    candidate_index += 1;
    const terminated = std.heap.c_allocator.dupeZ(u8, name) catch return null;
    defer std.heap.c_allocator.free(terminated);
    return strdup(terminated);
}
fn redisplay() callconv(.c) void {
    rl_redisplay();
    const line = std.mem.span(rl_line_buffer);
    const prompt = if (rl_prompt) |p| std.mem.span(p) else "";
    var rows: c_int = 0;
    var columns: c_int = 0;
    rl_get_screen_size(&rows, &columns);
    if (columns <= 0 or line.len + prompt.len >= @as(usize, @intCast(columns))) return;
    for (line) |c| if (c < 32 or c >= 127) return;
    var output: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer output.deinit();
    output.writer.print("\r{s}", .{prompt}) catch return;
    support.highlight(&output.writer, line) catch return;
    output.writer.writeAll("\x1b[0m\x1b[K\r") catch return;
    const column = prompt.len + @as(usize, @intCast(@max(rl_point, 0)));
    if (column > 0) output.writer.print("\x1b[{d}C", .{column}) catch return;
    _ = write(1, output.written().ptr, output.written().len);
}
