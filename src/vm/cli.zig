//! Pure helpers for `Fola::CLI` (`require 'fola/cli'`): switch names,
//! value parsing, and help-table layout. The evaluator (`eval.zig`) owns
//! the runtime objects; nothing here touches a `Value`.

const std = @import("std");

/// The option types `option`/`class_option` accept.
pub const OptionType = enum { boolean, string, numeric, array, hash };

/// `name` as an option's key: dashes become underscores, so `dry-run` and
/// `dry_run` name the same option.
pub fn optionKey(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    const key = try allocator.dupe(u8, name);
    std.mem.replaceScalar(u8, key, '-', '_');
    return key;
}

/// The long switch for an option key: `dry_run` -> `--dry-run`.
pub fn switchName(allocator: std.mem.Allocator, key: []const u8) ![]const u8 {
    const out = try std.fmt.allocPrint(allocator, "--{s}", .{key});
    std.mem.replaceScalar(u8, out[2..], '_', '-');
    return out;
}

/// An alias as given (`"f"`, `:f`, `"-f"`, `"--loud"`) in switch form:
/// one letter gets `-`, a longer bare name `--`.
pub fn aliasSwitch(allocator: std.mem.Allocator, alias: []const u8) ![]const u8 {
    if (alias.len > 0 and alias[0] == '-') return allocator.dupe(u8, alias);
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ if (alias.len == 1) "-" else "--", alias });
}

/// Whether `token` reads as a number (`3`, `-2`, `1.5`, `-.5`, `1e3`).
pub fn looksNumeric(token: []const u8) bool {
    return parseNumeric(token) != null;
}

/// A parsed `type: :numeric` option value.
pub const Numeric = union(enum) { integer: i64, float: f64 };

/// `token` as an Integer, else a Float; `null` when it is neither.
pub fn parseNumeric(token: []const u8) ?Numeric {
    if (token.len == 0) return null;
    if (std.fmt.parseInt(i64, token, 10)) |i| return .{ .integer = i } else |_| {}
    // `parseFloat` takes `inf`/`nan`; a command line number has a digit.
    if (std.mem.indexOfAny(u8, token, "0123456789") == null) return null;
    for (token) |c| switch (c) {
        '0'...'9', '.', '-', '+', 'e', 'E' => {},
        else => return null,
    };
    const f = std.fmt.parseFloat(f64, token) catch return null;
    return .{ .float = f };
}

/// Whether `token` is a switch (`-v`, `--name`, `--name=x`) rather than a
/// value: it starts with `-`, isn't a lone `-` (stdin, by convention), and
/// isn't a negative number.
pub fn isSwitch(token: []const u8) bool {
    return token.len > 1 and token[0] == '-' and !looksNumeric(token);
}

/// A boolean switch's inline value (`--color=false`), or `null` if it
/// isn't one.
pub fn parseBoolean(text: []const u8) ?bool {
    const truthy = [_][]const u8{ "true", "yes", "y", "t", "1", "on" };
    const falsy = [_][]const u8{ "false", "no", "n", "f", "0", "off" };
    for (truthy) |word| if (std.ascii.eqlIgnoreCase(text, word)) return true;
    for (falsy) |word| if (std.ascii.eqlIgnoreCase(text, word)) return false;
    return null;
}

/// The placeholder after `--name=` in help: `N` for numbers, the
/// upcased key for strings, `one two three` for arrays, `key:value` for
/// hashes. Booleans take none.
pub fn defaultBanner(allocator: std.mem.Allocator, kind: OptionType, key: []const u8) ![]const u8 {
    return switch (kind) {
        .boolean => allocator.dupe(u8, ""),
        .numeric => allocator.dupe(u8, "N"),
        .array => allocator.dupe(u8, "one two three"),
        .hash => allocator.dupe(u8, "key:value"),
        .string => upcase(allocator, key),
    };
}

/// An ASCII-uppercased copy of `text`, caller-owned (option banners).
pub fn upcase(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    const out = try allocator.dupe(u8, text);
    for (out) |*c| c.* = std.ascii.toUpper(c.*);
    return out;
}

/// One row of a help table: the left column and the comment lines shown
/// after it (`# ...`), the first beside it and the rest under it.
pub const Row = struct {
    left: []const u8,
    notes: []const []const u8 = &.{},
};

/// Write `rows` indented two spaces, their notes aligned in one column.
pub fn writeTable(writer: *std.Io.Writer, rows: []const Row) std.Io.Writer.Error!void {
    var width: usize = 0;
    for (rows) |row| width = @max(width, row.left.len);
    for (rows) |row| {
        try writer.writeAll("  ");
        try writer.writeAll(row.left);
        if (row.notes.len == 0) {
            try writer.writeAll("\n");
            continue;
        }
        for (row.notes, 0..) |note, i| {
            const pad = if (i == 0) width - row.left.len else width + 2;
            try writer.splatByteAll(' ', pad);
            try writer.print("  # {s}\n", .{note});
        }
    }
}

/// Thor's "commands that start with `prefix`" lookup outcome.
pub const PrefixMatch = union(enum) { none, unique: usize, ambiguous };

/// The single name in `names` starting with `prefix`, if there is exactly
/// one.
pub fn matchPrefix(names: []const []const u8, prefix: []const u8) PrefixMatch {
    var found: ?usize = null;
    for (names, 0..) |name, i| {
        if (!std.mem.startsWith(u8, name, prefix)) continue;
        if (found != null) return .ambiguous;
        found = i;
    }
    return if (found) |i| .{ .unique = i } else .none;
}

// --- shell completion --------------------------------------------------------

/// A shell `fola completion` can write a completion script for.
pub const Shell = enum { bash, zsh, fish };

/// An option as completion offers it: every switch that names it
/// (`--force`, `--no-force`, `-f`), whether it takes a value, and the
/// values it allows (from `enum:`).
pub const CompletionOption = struct {
    switches: []const []const u8,
    description: []const u8 = "",
    takes_value: bool = false,
    values: []const []const u8 = &.{},
};

/// A command: its options, the words its arguments complete to (`help`
/// takes command names), and, for a subcommand, the nested commands.
pub const CompletionCommand = struct {
    name: []const u8,
    description: []const u8 = "",
    options: []const CompletionOption = &.{},
    arguments: []const []const u8 = &.{},
    sub: ?*const CompletionNode = null,
};

/// A CLI class: its commands and the class options every one takes.
pub const CompletionNode = struct {
    commands: []const CompletionCommand,
    options: []const CompletionOption = &.{},
};

/// What completes at one point in the command tree: `path` is the command
/// words typed so far (`"remote add"`), reached from `parent` by `name`.
const Level = struct {
    path: []const u8,
    parent: []const u8,
    name: []const u8,
    commands: []const CompletionCommand,
    options: []const CompletionOption,
    arguments: []const []const u8,
};

fn collectLevels(allocator: std.mem.Allocator, levels: *std.ArrayList(Level), path: []const u8, node: *const CompletionNode) !void {
    for (node.commands) |command| {
        const child = if (path.len == 0) command.name else try std.fmt.allocPrint(allocator, "{s} {s}", .{ path, command.name });
        if (command.sub) |sub| {
            try levels.append(allocator, .{ .path = child, .parent = path, .name = command.name, .commands = sub.commands, .options = sub.options, .arguments = &.{} });
            try collectLevels(allocator, levels, child, sub);
        } else {
            try levels.append(allocator, .{ .path = child, .parent = path, .name = command.name, .commands = &.{}, .options = command.options, .arguments = command.arguments });
        }
    }
}

/// A shell function name from the program name: anything but letters,
/// digits, and `_` becomes `_`.
fn identifier(allocator: std.mem.Allocator, program: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, program);
    for (out) |*c| if (!std.ascii.isAlphanumeric(c.*) and c.* != '_') {
        c.* = '_';
    };
    return out;
}

/// `text` inside single quotes for any of the three shells.
fn writeSingleQuoted(writer: *std.Io.Writer, text: []const u8, shell: Shell) std.Io.Writer.Error!void {
    try writer.writeByte('\'');
    for (text) |c| {
        if (c == '\'') {
            try writer.writeAll(if (shell == .fish) "\\'" else "'\\''");
        } else if (c == '\\' and shell == .fish) {
            try writer.writeAll("\\\\");
        } else if (c == '\n') {
            try writer.writeByte(' ');
        } else {
            try writer.writeByte(c);
        }
    }
    try writer.writeByte('\'');
}

/// A completion script for `program` in `shell`. The script is static: it
/// lists the commands and switches of `root` (and of each subcommand), and
/// finds where the command line is by the words typed so far that aren't
/// switches.
pub fn writeCompletion(writer: *std.Io.Writer, allocator: std.mem.Allocator, shell: Shell, program: []const u8, root: *const CompletionNode) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var levels: std.ArrayList(Level) = .empty;
    try levels.append(arena, .{ .path = "", .parent = "", .name = "", .commands = root.commands, .options = root.options, .arguments = &.{} });
    try collectLevels(arena, &levels, "", root);
    const id = try identifier(arena, program);
    switch (shell) {
        .bash => try writeBash(writer, program, id, levels.items),
        .zsh => try writeZsh(writer, arena, program, id, levels.items),
        .fish => try writeFish(writer, arena, program, id, levels.items),
    }
}

fn writeBash(writer: *std.Io.Writer, program: []const u8, id: []const u8, levels: []const Level) !void {
    try writer.print(
        \\# bash completion for {0s}
        \\# Load it with: source <({0s} completion bash)
        \\_fola_{1s}() {{
        \\  local cur="${{COMP_WORDS[COMP_CWORD]}}"
        \\  local cmdpath="" word i words
        \\  for ((i = 1; i < COMP_CWORD; i++)); do
        \\    word="${{COMP_WORDS[i]}}"
        \\    [[ "$word" == -* ]] && continue
        \\    case "$cmdpath|$word" in
        \\
    , .{ program, id });
    for (levels[1..]) |level| {
        try writer.print("      \"{s}|{s}\") cmdpath=\"{s}\" ;;\n", .{ level.parent, level.name, level.path });
    }
    try writer.writeAll(
        \\    esac
        \\  done
        \\  case "$cmdpath" in
        \\
    );
    for (levels) |level| {
        try writer.print("    \"{s}\") words=\"", .{level.path});
        var first = true;
        for (level.commands) |command| {
            try writer.print("{s}{s}", .{ if (first) "" else " ", command.name });
            first = false;
        }
        for (level.arguments) |arg| {
            try writer.print("{s}{s}", .{ if (first) "" else " ", arg });
            first = false;
        }
        for (level.options) |option| for (option.switches) |sw| {
            try writer.print("{s}{s}", .{ if (first) "" else " ", sw });
            first = false;
        };
        if (level.commands.len == 0) try writer.print("{s}--help", .{if (first) "" else " "});
        try writer.writeAll("\" ;;\n");
    }
    try writer.print(
        \\    *) words="" ;;
        \\  esac
        \\  COMPREPLY=($(compgen -W "$words" -- "$cur"))
        \\}}
        \\complete -o default -F _fola_{s} {s}
        \\
    , .{ id, program });
}

/// A `_describe` entry, `name:description`, with colons in the name escaped.
fn writeZshEntry(writer: *std.Io.Writer, arena: std.mem.Allocator, name: []const u8, description: []const u8) !void {
    var entry: std.Io.Writer.Allocating = .init(arena);
    for (name) |c| {
        if (c == ':') try entry.writer.writeByte('\\');
        try entry.writer.writeByte(c);
    }
    if (description.len > 0) try entry.writer.print(":{s}", .{description});
    try writer.writeAll(" ");
    try writeSingleQuoted(writer, entry.written(), .zsh);
}

fn writeZsh(writer: *std.Io.Writer, arena: std.mem.Allocator, program: []const u8, id: []const u8, levels: []const Level) !void {
    try writer.print(
        \\#compdef {0s}
        \\# zsh completion for {0s}
        \\# Load it with: source <({0s} completion zsh)
        \\_fola_{1s}() {{
        \\  local cmdpath="" word i
        \\  for ((i = 2; i < CURRENT; i++)); do
        \\    word="${{words[i]}}"
        \\    [[ "$word" == -* ]] && continue
        \\    case "$cmdpath|$word" in
        \\
    , .{ program, id });
    for (levels[1..]) |level| {
        try writer.print("      \"{s}|{s}\") cmdpath=\"{s}\" ;;\n", .{ level.parent, level.name, level.path });
    }
    try writer.writeAll(
        \\    esac
        \\  done
        \\  local -a commands switches
        \\  case "$cmdpath" in
        \\
    );
    for (levels) |level| {
        try writer.print("    \"{s}\")\n", .{level.path});
        if (level.commands.len > 0 or level.arguments.len > 0) {
            try writer.writeAll("      commands=(");
            for (level.commands) |command| try writeZshEntry(writer, arena, command.name, command.description);
            for (level.arguments) |arg| try writeZshEntry(writer, arena, arg, "");
            try writer.writeAll(" )\n");
        }
        try writer.writeAll("      switches=(");
        for (level.options) |option| for (option.switches) |sw| try writeZshEntry(writer, arena, sw, option.description);
        if (level.commands.len == 0) try writeZshEntry(writer, arena, "--help", "Show help");
        try writer.writeAll(" )\n      ;;\n");
    }
    try writer.print(
        \\  esac
        \\  if [[ "${{words[CURRENT]}}" == -* ]]; then
        \\    _describe -t options 'option' switches
        \\  elif (( ${{#commands}} )); then
        \\    _describe -t commands 'command' commands
        \\  else
        \\    _files
        \\  fi
        \\}}
        \\if [[ "${{zsh_eval_context[-1]}}" == loadautofunc ]]; then
        \\  _fola_{0s} "$@"
        \\else
        \\  compdef _fola_{0s} {1s}
        \\fi
        \\
    , .{ id, program });
}

fn writeFish(writer: *std.Io.Writer, arena: std.mem.Allocator, program: []const u8, id: []const u8, levels: []const Level) !void {
    try writer.print(
        \\# fish completion for {0s}
        \\# Load it with: {0s} completion fish | source
        \\function __fola_{1s}_path
        \\    set -l cmdpath ""
        \\    for word in (commandline -opc)[2..-1]
        \\        string match -q -- '-*' $word; and continue
        \\        switch "$cmdpath|$word"
        \\
    , .{ program, id });
    for (levels[1..]) |level| {
        try writer.print("            case \"{s}|{s}\"\n                set cmdpath \"{s}\"\n", .{ level.parent, level.name, level.path });
    }
    try writer.print(
        \\        end
        \\    end
        \\    echo $cmdpath
        \\end
        \\function __fola_{0s}_at
        \\    set -l cmdpath (__fola_{0s}_path)
        \\    test "$cmdpath" = "$argv[1]"
        \\end
        \\complete -c {1s} -f
        \\
    , .{ id, program });
    for (levels) |level| {
        var condition: std.Io.Writer.Allocating = .init(arena);
        try condition.writer.print("__fola_{s}_at ", .{id});
        try writeSingleQuoted(&condition.writer, level.path, .fish);
        const cond = condition.written();
        for (level.commands) |command| {
            try writer.print("complete -c {s} -n ", .{program});
            try writeSingleQuoted(writer, cond, .fish);
            try writer.print(" -a {s}", .{command.name});
            if (command.description.len > 0) {
                try writer.writeAll(" -d ");
                try writeSingleQuoted(writer, command.description, .fish);
            }
            try writer.writeAll("\n");
        }
        for (level.arguments) |arg| {
            try writer.print("complete -c {s} -n ", .{program});
            try writeSingleQuoted(writer, cond, .fish);
            try writer.print(" -a {s}\n", .{arg});
        }
        for (level.options) |option| {
            try writer.print("complete -c {s} -n ", .{program});
            try writeSingleQuoted(writer, cond, .fish);
            for (option.switches) |sw| {
                if (std.mem.startsWith(u8, sw, "--")) {
                    try writer.print(" -l {s}", .{sw[2..]});
                } else if (sw.len == 2) {
                    try writer.print(" -s {s}", .{sw[1..]});
                } else {
                    try writer.print(" -o {s}", .{sw[1..]});
                }
            }
            if (option.values.len > 0) {
                try writer.writeAll(" -x -a ");
                var joined: std.Io.Writer.Allocating = .init(arena);
                for (option.values, 0..) |v, i| try joined.writer.print("{s}{s}", .{ if (i == 0) "" else " ", v });
                try writeSingleQuoted(writer, joined.written(), .fish);
            } else if (option.takes_value) {
                try writer.writeAll(" -r");
            }
            if (option.description.len > 0) {
                try writer.writeAll(" -d ");
                try writeSingleQuoted(writer, option.description, .fish);
            }
            try writer.writeAll("\n");
        }
        if (level.commands.len == 0) {
            try writer.print("complete -c {s} -n ", .{program});
            try writeSingleQuoted(writer, cond, .fish);
            try writer.writeAll(" -l help -d 'Show help'\n");
        }
    }
}

test "option keys and switch names" {
    const a = std.testing.allocator;
    const key = try optionKey(a, "dry-run");
    defer a.free(key);
    try std.testing.expectEqualStrings("dry_run", key);
    const sw = try switchName(a, "dry_run");
    defer a.free(sw);
    try std.testing.expectEqualStrings("--dry-run", sw);
    const short = try aliasSwitch(a, "f");
    defer a.free(short);
    try std.testing.expectEqualStrings("-f", short);
    const long = try aliasSwitch(a, "loud");
    defer a.free(long);
    try std.testing.expectEqualStrings("--loud", long);
    const given = try aliasSwitch(a, "-q");
    defer a.free(given);
    try std.testing.expectEqualStrings("-q", given);
}

test "numeric and switch tokens" {
    try std.testing.expectEqual(@as(i64, 42), parseNumeric("42").?.integer);
    try std.testing.expectEqual(@as(i64, -3), parseNumeric("-3").?.integer);
    try std.testing.expectEqual(@as(f64, 1.5), parseNumeric("1.5").?.float);
    try std.testing.expect(parseNumeric("abc") == null);
    try std.testing.expect(parseNumeric("inf") == null);
    try std.testing.expect(parseNumeric("") == null);
    try std.testing.expect(isSwitch("-v"));
    try std.testing.expect(isSwitch("--name=x"));
    try std.testing.expect(!isSwitch("-"));
    try std.testing.expect(!isSwitch("-5"));
    try std.testing.expect(!isSwitch("file"));
    try std.testing.expectEqual(@as(?bool, false), parseBoolean("No"));
    try std.testing.expectEqual(@as(?bool, true), parseBoolean("true"));
    try std.testing.expect(parseBoolean("maybe") == null);
}

test "help tables align their notes" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeTable(&out.writer, &.{
        .{ .left = "app greet NAME", .notes = &.{"Greet someone"} },
        .{ .left = "app help", .notes = &.{ "Describe", "Default: x" } },
        .{ .left = "app bare" },
    });
    try std.testing.expectEqualStrings(
        \\  app greet NAME  # Greet someone
        \\  app help        # Describe
        \\                  # Default: x
        \\  app bare
        \\
    , out.written());
}

test "unique prefixes" {
    const names = [_][]const u8{ "greet", "grow", "list" };
    try std.testing.expectEqual(PrefixMatch{ .unique = 2 }, matchPrefix(&names, "l"));
    try std.testing.expectEqual(PrefixMatch.ambiguous, matchPrefix(&names, "gr"));
    try std.testing.expectEqual(PrefixMatch.none, matchPrefix(&names, "x"));
}

fn completionFixture() CompletionNode {
    const S = struct {
        const verbose: CompletionOption = .{ .switches = &.{ "--verbose", "--no-verbose", "-v" }, .description = "Print more" };
        const remote: CompletionNode = .{ .commands = &.{
            .{ .name = "add", .description = "Add a remote", .options = &.{ verbose, .{ .switches = &.{"--fetch"}, .takes_value = true } } },
        } };
        const commands = [_]CompletionCommand{
            .{ .name = "greet", .description = "Greet someone's friend", .options = &.{ verbose, .{ .switches = &.{ "--level", "-l" }, .takes_value = true, .values = &.{ "low", "high" } } } },
            .{ .name = "help", .description = "Describe commands", .arguments = &.{ "greet", "help", "remote" } },
            .{ .name = "remote", .description = "Manage remotes", .sub = &remote },
        };
    };
    return .{ .commands = &S.commands, .options = &.{S.verbose} };
}

fn renderCompletion(shell: Shell) ![]u8 {
    const root = completionFixture();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    try writeCompletion(&out.writer, std.testing.allocator, shell, "my-app", &root);
    return out.toOwnedSlice();
}

test "bash completion walks the command tree" {
    const text = try renderCompletion(.bash);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        \\# bash completion for my-app
        \\# Load it with: source <(my-app completion bash)
        \\_fola_my_app() {
        \\  local cur="${COMP_WORDS[COMP_CWORD]}"
        \\  local cmdpath="" word i words
        \\  for ((i = 1; i < COMP_CWORD; i++)); do
        \\    word="${COMP_WORDS[i]}"
        \\    [[ "$word" == -* ]] && continue
        \\    case "$cmdpath|$word" in
        \\      "|greet") cmdpath="greet" ;;
        \\      "|help") cmdpath="help" ;;
        \\      "|remote") cmdpath="remote" ;;
        \\      "remote|add") cmdpath="remote add" ;;
        \\    esac
        \\  done
        \\  case "$cmdpath" in
        \\    "") words="greet help remote --verbose --no-verbose -v" ;;
        \\    "greet") words="--verbose --no-verbose -v --level -l --help" ;;
        \\    "help") words="greet help remote --help" ;;
        \\    "remote") words="add" ;;
        \\    "remote add") words="--verbose --no-verbose -v --fetch --help" ;;
        \\    *) words="" ;;
        \\  esac
        \\  COMPREPLY=($(compgen -W "$words" -- "$cur"))
        \\}
        \\complete -o default -F _fola_my_app my-app
        \\
    , text);
}

test "zsh completion describes commands and switches" {
    const text = try renderCompletion(.zsh);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "#compdef my-app\n"));
    try std.testing.expect(std.mem.indexOf(u8, text, "      commands=( 'greet:Greet someone'\\''s friend' 'help:Describe commands' 'remote:Manage remotes' )\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "    \"remote add\")\n      switches=( '--verbose:Print more' '--no-verbose:Print more' '-v:Print more' '--fetch' '--help:Show help' )\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "      \"remote|add\") cmdpath=\"remote add\" ;;\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "  compdef _fola_my_app my-app\nfi\n"));
}

test "fish completion has a condition per level" {
    const text = try renderCompletion(.fish);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "complete -c my-app -n '__fola_my_app_at \\'\\'' -a greet -d 'Greet someone\\'s friend'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "complete -c my-app -n '__fola_my_app_at \\'greet\\'' -l level -s l -x -a 'low high'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "complete -c my-app -n '__fola_my_app_at \\'remote add\\'' -l fetch -r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "complete -c my-app -n '__fola_my_app_at \\'remote add\\'' -l help -d 'Show help'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "            case \"remote|add\"\n                set cmdpath \"remote add\"\n") != null);
}
