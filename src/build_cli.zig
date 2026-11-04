//! `fola build`: compile a Fola program into a standalone WebAssembly
//! module (see `compiler/wasm.zig` for how the module is assembled), for a
//! WASI host or, with `--target web`, for a web page.
const std = @import("std");
const fola = @import("fola");

const wasm = fola.wasm;

pub const usage =
    \\Usage: fola build [--target wasm32-wasi|web] [-o OUTPUT] [--runtime PATH] SCRIPT
    \\
    \\Compiles SCRIPT into a standalone WebAssembly module that runs on any
    \\WASI preview 1 host:
    \\
    \\  fola build --target wasm32-wasi -o app.wasm app.fola
    \\  wasmtime --dir . app.wasm [args...]
    \\
    \\or, with --target web, in a web page, where the `JS` module reaches the
    \\page's JavaScript and DOM:
    \\
    \\  fola build --target web -o site/app.html app.fola
    \\  # writes site/app.html, site/app.wasm and site/fola.mjs
    \\
    \\Options:
    \\  --target TARGET   wasm32-wasi (the default; also wasm32-wasip1), or
    \\                    web (also wasm32-web) for browsers.
    \\  -o OUTPUT         Where to write the module (default: SCRIPT with a
    \\                    .wasm extension). For the web target, an .html
    \\                    OUTPUT also gets a page that runs the module; the
    \\                    loader fola.mjs is always written beside it.
    \\  --runtime PATH    The runtime to build on (default: $FOLA_WASM_RUNTIME
    \\                    or $FOLA_WEB_RUNTIME, else fola-wasi.wasm or
    \\                    fola-web.wasm next to the fola executable; build them
    \\                    with `zig build wasm` and `zig build web`).
    \\
;

pub const Target = enum {
    wasi,
    web,

    fn runtimeName(t: Target) []const u8 {
        return switch (t) {
            .wasi => "fola-wasi.wasm",
            .web => "fola-web.wasm",
        };
    }

    fn runtimeVariable(t: Target) []const u8 {
        return switch (t) {
            .wasi => "FOLA_WASM_RUNTIME",
            .web => "FOLA_WEB_RUNTIME",
        };
    }
};

pub const supported_targets = [_]struct { []const u8, Target }{
    .{ "wasm32-wasi", .wasi },
    .{ "wasm32-wasip1", .wasi },
    .{ "web", .web },
    .{ "wasm32-web", .web },
};

/// The browser loader, written next to every module built for the web.
pub const web_loader = @embedFile("fola_web_loader");

pub fn run(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    const io = init.io;
    var target: []const u8 = "wasm32-wasi";
    var output: ?[]const u8 = null;
    var runtime_path: ?[]const u8 = null;
    var script: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try stdout.writeAll(usage);
            try stdout.flush();
            return;
        }
        const takes_value = std.mem.eql(u8, arg, "--target") or std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--runtime");
        if (takes_value) {
            i += 1;
            if (i >= args.len) return usageError(stderr, "{s} needs a value", .{arg});
            const val = args[i];
            if (std.mem.eql(u8, arg, "--target")) target = val else if (std.mem.eql(u8, arg, "-o")) output = val else runtime_path = val;
        } else if (std.mem.startsWith(u8, arg, "--target=")) {
            target = arg["--target=".len..];
        } else if (std.mem.startsWith(u8, arg, "-") and arg.len > 1) {
            return usageError(stderr, "unknown option '{s}'", .{arg});
        } else if (script == null) {
            script = arg;
        } else return usageError(stderr, "only one script can be built at a time", .{});
    }
    const script_path = script orelse return usageError(stderr, "missing SCRIPT", .{});

    const kind: Target = for (supported_targets) |t| {
        if (std.mem.eql(u8, t[0], target)) break t[1];
    } else {
        try stderr.print("fola build: unsupported target '{s}' (supported: wasm32-wasi, web)\n", .{target});
        try stderr.flush();
        return error.InvalidUsage;
    };

    const cwd = std.Io.Dir.cwd();
    const source = cwd.readFileAlloc(io, script_path, allocator, .limited(64 * 1024 * 1024)) catch |err| {
        try stderr.print("fola build: can't read '{s}': {s}\n", .{ script_path, @errorName(err) });
        try stderr.flush();
        return err;
    };
    defer allocator.free(source);

    // Reject what wouldn't run before shipping it: syntax errors and
    // constructs the translator doesn't support yet.
    const parsed = try fola.loader.parseSource(allocator, script_path, source);
    switch (parsed) {
        .syntax_error => |message| {
            defer allocator.free(message);
            try stderr.print("{s}\n", .{message});
            try stderr.flush();
            return error.CompilationFailed;
        },
        .parsed => |p| p.release(p.context),
    }

    const runtime_file = try findRuntime(init, allocator, kind, runtime_path);
    defer allocator.free(runtime_file);
    const runtime = cwd.readFileAlloc(io, runtime_file, allocator, .limited(256 * 1024 * 1024)) catch |err| {
        try stderr.print("fola build: can't read the {s} runtime '{s}': {s}\n", .{ if (kind == .web) "browser" else "WASI", runtime_file, @errorName(err) });
        if (runtime_path == null) try stderr.print("Build it with `zig build {s}`, or pass --runtime PATH.\n", .{if (kind == .web) "web" else "wasm"});
        try stderr.flush();
        return err;
    };
    defer allocator.free(runtime);

    const module = wasm.bundle(allocator, runtime, std.fs.path.basename(script_path), source) catch |err| {
        const why = switch (err) {
            error.InvalidModule => "it is not a valid WebAssembly module",
            error.NotAFolaRuntime => "it is not a Fola WASI runtime (no payload hooks)",
            error.AlreadyBundled => "it already contains a program; use the bare fola-wasi.wasm",
            error.PayloadTooLarge => "the script is too large",
            error.OutOfMemory => "out of memory",
        };
        try stderr.print("fola build: can't build on '{s}': {s}\n", .{ runtime_file, why });
        try stderr.flush();
        return error.CompilationFailed;
    };
    defer allocator.free(module);

    const default_output = try defaultOutput(allocator, script_path);
    defer allocator.free(default_output);
    const requested = output orelse default_output;
    // For the web, `-o app.html` names the page; the module goes beside it.
    const html_path: ?[]const u8 = if (kind == .web and std.ascii.eqlIgnoreCase(std.fs.path.extension(requested), ".html")) requested else null;
    const wasm_path = if (html_path) |page| try defaultOutput(allocator, page) else try allocator.dupe(u8, requested);
    defer allocator.free(wasm_path);

    try writeOutput(io, wasm_path, module, stderr);
    if (kind == .wasi) {
        try stdout.print("Built {s} ({d} KiB, wasm32-wasi). Run it with: wasmtime --dir . {s}\n", .{ wasm_path, (module.len + 1023) / 1024, wasm_path });
        try stdout.flush();
        return;
    }

    const dir = std.fs.path.dirname(wasm_path);
    const loader_path = try std.fs.path.join(allocator, &.{ dir orelse ".", "fola.mjs" });
    defer allocator.free(loader_path);
    try writeOutput(io, loader_path, web_loader, stderr);
    if (html_path) |page| {
        const html = try webPage(allocator, std.fs.path.basename(script_path), std.fs.path.basename(wasm_path));
        defer allocator.free(html);
        try writeOutput(io, page, html, stderr);
    }
    try stdout.print("Built {s} ({d} KiB, web) and {s}", .{ wasm_path, (module.len + 1023) / 1024, loader_path });
    if (html_path) |page| try stdout.print(", with the page {s}", .{page});
    try stdout.print(".\nServe the directory over HTTP (e.g. `python3 -m http.server -d {s}`) and open {s}.\n", .{ dir orelse ".", if (html_path) |page| std.fs.path.basename(page) else "a page that imports fola.mjs" });
    try stdout.flush();
}

/// Write `data` to `path`, creating the directories it goes in.
fn writeOutput(io: std.Io, path: []const u8, data: []const u8, stderr: *std.Io.Writer) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(io, dir) catch |err| {
        try stderr.print("fola build: can't create '{s}': {s}\n", .{ dir, @errorName(err) });
        try stderr.flush();
        return err;
    };
    cwd.writeFile(io, .{ .sub_path = path, .data = data }) catch |err| {
        try stderr.print("fola build: can't write '{s}': {s}\n", .{ path, @errorName(err) });
        try stderr.flush();
        return err;
    };
}

/// A page that runs `wasm_name` with the loader beside it: the program's
/// output appears in `#output`, and `#app` is an empty element it can fill.
fn webPage(allocator: std.mem.Allocator, script_name: []const u8, wasm_name: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll(
        \\<!doctype html>
        \\<html lang="en">
        \\<head>
        \\<meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width, initial-scale=1">
        \\<title>
    );
    try writeHtmlEscaped(w, script_name);
    try w.writeAll(
        \\</title>
        \\<style>
        \\  body { font: 16px/1.5 system-ui, sans-serif; margin: 2rem auto; max-width: 48rem; padding: 0 1rem; }
        \\  #output { background: #f4f4f5; border-radius: 6px; padding: 1rem; white-space: pre-wrap; }
        \\  #output:empty { display: none; }
        \\  #output .stderr { color: #b91c1c; }
        \\  @media (prefers-color-scheme: dark) {
        \\    body { background: #18181b; color: #e4e4e7; }
        \\    #output { background: #27272a; }
        \\    #output .stderr { color: #f87171; }
        \\  }
        \\</style>
        \\</head>
        \\<body>
        \\<main id="app"></main>
        \\<pre id="output"></pre>
        \\<script type="module">
        \\  import { run } from './fola.mjs';
        \\  const output = document.getElementById('output');
        \\  const write = (cls) => (text) => {
        \\    const span = document.createElement('span');
        \\    span.className = cls;
        \\    span.textContent = text;
        \\    output.append(span);
        \\  };
        \\  run(new URL(
    );
    try writeJsString(w, wasm_name);
    try w.writeAll(
        \\, import.meta.url), { stdout: write('stdout'), stderr: write('stderr') });
        \\</script>
        \\</body>
        \\</html>
        \\
    );
    return out.toOwnedSlice();
}

fn writeHtmlEscaped(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| switch (c) {
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '&' => try w.writeAll("&amp;"),
        '"' => try w.writeAll("&quot;"),
        else => try w.writeByte(c),
    };
}

/// `text` as a JavaScript string literal that is also safe inside a
/// `<script>` element.
fn writeJsString(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('\'');
    for (text) |c| switch (c) {
        '\'', '\\' => {
            try w.writeByte('\\');
            try w.writeByte(c);
        },
        '<' => try w.writeAll("\\x3c"),
        0...0x1f => try w.print("\\x{x:0>2}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('\'');
}

fn usageError(stderr: *std.Io.Writer, comptime fmt: []const u8, args: anytype) error{ InvalidUsage, WriteFailed } {
    try stderr.print("fola build: " ++ fmt ++ "\n\n", args);
    try stderr.writeAll(usage);
    try stderr.flush();
    return error.InvalidUsage;
}

/// `--runtime`, else `$FOLA_WASM_RUNTIME` (`$FOLA_WEB_RUNTIME` for the
/// web), else `fola-wasi.wasm` (`fola-web.wasm`) beside the running
/// executable, where `zig build` installs them.
fn findRuntime(init: std.process.Init, allocator: std.mem.Allocator, target: Target, explicit: ?[]const u8) ![]u8 {
    if (explicit) |path| return allocator.dupe(u8, path);
    if (init.environ_map.get(target.runtimeVariable())) |path| return allocator.dupe(u8, path);
    const dir = try std.process.executableDirPathAlloc(init.io, allocator);
    defer allocator.free(dir);
    return std.fs.path.join(allocator, &.{ dir, target.runtimeName() });
}

/// `app.fola` -> `app.wasm`, in the same directory.
fn defaultOutput(allocator: std.mem.Allocator, script_path: []const u8) ![]u8 {
    const ext = std.fs.path.extension(script_path);
    const stem = script_path[0 .. script_path.len - ext.len];
    return std.fmt.allocPrint(allocator, "{s}.wasm", .{stem});
}

test "build CLI: default output swaps the extension" {
    const gpa = std.testing.allocator;
    const a = try defaultOutput(gpa, "dir/app.fola");
    defer gpa.free(a);
    try std.testing.expectEqualStrings("dir/app.wasm", a);
    const b = try defaultOutput(gpa, "noext");
    defer gpa.free(b);
    try std.testing.expectEqualStrings("noext.wasm", b);
}

test "build CLI: the web page loads the module beside it, escaped" {
    const gpa = std.testing.allocator;
    const page = try webPage(gpa, "<app>.fola", "it's.wasm");
    defer gpa.free(page);
    try std.testing.expect(std.mem.indexOf(u8, page, "<title>&lt;app&gt;.fola</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "new URL('it\\'s.wasm', import.meta.url)") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "import { run } from './fola.mjs';") != null);
}

test "build CLI: the embedded loader is the browser loader" {
    try std.testing.expect(std.mem.indexOf(u8, web_loader, "export async function run(") != null);
}
