//! `folac` (also `fola build`): bundle a script and interpreter into a
//! native executable for Linux or macOS (see `compiler/native.zig`), or
//! a WebAssembly module (see `compiler/wasm.zig`) for a WASI host or,
//! with `--target web`, for a web page.
const std = @import("std");
const fola = @import("fola");

const wasm = fola.wasm;
const native = fola.native;

pub const usage =
    \\Usage: folac [--aot] [--target TARGET] [--release] [--static] [--upx]
    \\             [-o OUTPUT] [--runtime PATH] SCRIPT
    \\       fola build [options] SCRIPT    (the same, targeting wasm32-wasi
    \\                                      unless --target says otherwise)
    \\
    \\Bundles SCRIPT as source with a prebuilt interpreter for the target.
    \\The result runs without a separate Fola installation. Supply other
    \\files loaded by the script at run time.
    \\
    \\  folac --target x86_64-linux --release --static -o myapp myapp.fola
    \\  folac --target aarch64-macos --release -o myapp-mac myapp.fola
    \\  folac --target wasm32-wasi -o myapp.wasm myapp.fola
    \\
    \\Targets:
    \\  native            This machine (the default for folac).
    \\  x86_64-linux, aarch64-linux
    \\                    Linux; uses dynamic glibc by default, or static musl
    \\                    with --static. Full triples such as
    \\                    x86_64-linux-musl work too.
    \\  x86_64-macos, aarch64-macos
    \\                    macOS; links only libSystem (it can't be static).
    \\  wasm32-wasi       A WebAssembly module for any WASI preview 1 host
    \\                    (the default for `fola build`; also wasm32-wasip1):
    \\                      wasmtime --dir . myapp.wasm [args...]
    \\  web               A module and loader for web pages (also wasm32-web);
    \\                    an .html OUTPUT also gets a page that runs it, and
    \\                    the loader fola.mjs is written beside it.
    \\
    \\Options:
    \\  --aot             Compile the supported subset to native code with Zig.
    \\  --emit-zig PATH   Keep generated Zig source at PATH (AOT only).
    \\  -I DIR            Add DIR to the static `require` load path (AOT only;
    \\                    may be repeated; `$FOLALIB` is also searched).
    \\  --release         Build on the optimized, stripped runtime (ReleaseFast,
    \\                    no symbols) instead of the debug one (safety checks
    \\                    and symbols, for stack traces).
    \\  --static          Select the statically linked musl runtime for Linux.
    \\                    Dynamic library loading is unavailable in this runtime.
    \\  --upx             Compress the executable with UPX ($FOLA_UPX, else
    \\                    `upx` on PATH; Linux targets only).
    \\  -o OUTPUT         Where to write the result (default: SCRIPT without
    \\                    its extension, or with .wasm for WebAssembly).
    \\  --runtime PATH    The runtime to build on. Native runtimes otherwise
    \\                    come from $FOLA_RUNTIME_DIR/TRIPLE/, else
    \\                    lib/fola/runtime/TRIPLE/ beside the bin directory
    \\                    folac is in (build them with `zig build runtimes`);
    \\                    WebAssembly ones from $FOLA_WASM_RUNTIME or
    \\                    $FOLA_WEB_RUNTIME, else fola-wasi.wasm or
    \\                    fola-web.wasm next to the executable (`zig build
    \\                    wasm`, `zig build web`).
    \\
;

/// Which command is running: the messages name it, and they differ in the
/// default target.
pub const Program = enum { build, folac };

/// The name messages start with.
var prog: []const u8 = "fola build";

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

/// How to build a native executable.
pub const NativeOptions = struct {
    release: bool = false,
    static: bool = false,
    upx: bool = false,
};

/// `fola build ARGS`.
pub fn run(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    return runAs(.build, init, allocator, args, stdout, stderr);
}

pub fn runAs(program: Program, init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    prog = switch (program) {
        .build => "fola build",
        .folac => "folac",
    };
    const io = init.io;
    var target: []const u8 = switch (program) {
        .build => "wasm32-wasi",
        .folac => "native",
    };
    var output: ?[]const u8 = null;
    var runtime_path: ?[]const u8 = null;
    var emit_zig: ?[]const u8 = null;
    var lib_paths: std.ArrayList([]const u8) = .empty;
    defer lib_paths.deinit(allocator);
    var target_was_set = false;
    var aot = false;
    var script: ?[]const u8 = null;
    var options: NativeOptions = .{};

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try stdout.writeAll(usage);
            try stdout.flush();
            return;
        }
        if (std.mem.startsWith(u8, arg, "-I")) {
            if (arg.len > 2) {
                try lib_paths.append(allocator, arg[2..]);
            } else {
                i += 1;
                if (i >= args.len) return usageError(stderr, "-I needs a value", .{});
                try lib_paths.append(allocator, args[i]);
            }
            continue;
        }
        const takes_value = std.mem.eql(u8, arg, "--target") or std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--runtime") or std.mem.eql(u8, arg, "--emit-zig");
        if (takes_value) {
            i += 1;
            if (i >= args.len) return usageError(stderr, "{s} needs a value", .{arg});
            const val = args[i];
            if (std.mem.eql(u8, arg, "--target")) {
                target = val;
                target_was_set = true;
            } else if (std.mem.eql(u8, arg, "-o")) output = val else if (std.mem.eql(u8, arg, "--runtime")) runtime_path = val else emit_zig = val;
        } else if (std.mem.startsWith(u8, arg, "--target=")) {
            target = arg["--target=".len..];
            target_was_set = true;
        } else if (std.mem.eql(u8, arg, "--release")) {
            options.release = true;
        } else if (std.mem.eql(u8, arg, "--aot")) {
            aot = true;
        } else if (std.mem.eql(u8, arg, "--static")) {
            options.static = true;
        } else if (std.mem.eql(u8, arg, "--upx")) {
            options.upx = true;
        } else if (std.mem.startsWith(u8, arg, "-") and arg.len > 1) {
            return usageError(stderr, "unknown option '{s}'", .{arg});
        } else if (script == null) {
            script = arg;
        } else return usageError(stderr, "only one script can be built at a time", .{});
    }
    const script_path = script orelse return usageError(stderr, "missing SCRIPT", .{});

    if (aot and (options.static or options.upx or runtime_path != null)) return usageError(stderr, "--aot cannot be combined with --static, --upx, or --runtime", .{});
    if (!aot and emit_zig != null) return usageError(stderr, "--emit-zig requires --aot", .{});
    if (!aot and lib_paths.items.len > 0) return usageError(stderr, "-I requires --aot", .{});

    // A WebAssembly target, or else a native one.
    const wasm_kind: ?Target = for (supported_targets) |t| {
        if (std.mem.eql(u8, t[0], target)) break t[1];
    } else null;
    const native_target: ?native.Target = if (wasm_kind != null) null else native.resolve(target, options.static) catch |err| {
        switch (err) {
            error.UnknownTarget => {
                try stderr.print("{s}: unsupported target '{s}' (supported: native, x86_64-linux, aarch64-linux, x86_64-macos, aarch64-macos, wasm32-wasi, web)\n", .{ prog, target });
            },
            error.StaticUnsupported => {
                try stderr.print("{s}: macOS executables can't be fully static (every program links libSystem); drop --static for '{s}'\n", .{ prog, target });
            },
        }
        try stderr.flush();
        return error.InvalidUsage;
    };
    if (wasm_kind != null and options.upx) return usageError(stderr, "--upx compresses native executables only, not '{s}' modules", .{target});
    if (native_target) |t| if (options.upx and std.mem.indexOf(u8, t.triple, "-macos") != null) {
        return usageError(stderr, "--upx can't compress macOS executables (UPX doesn't support current macOS)", .{});
    };

    const cwd = std.Io.Dir.cwd();
    const source = cwd.readFileAlloc(io, script_path, allocator, .limited(64 * 1024 * 1024)) catch |err| {
        try stderr.print("{s}: can't read '{s}': {s}\n", .{ prog, script_path, @errorName(err) });
        try stderr.flush();
        return err;
    };
    defer allocator.free(source);

    if (aot) {
        if (init.environ_map.get("FOLALIB")) |folalib| {
            var it = std.mem.tokenizeScalar(u8, folalib, ':');
            while (it.next()) |dir| try lib_paths.append(allocator, dir);
        }
        const aot_target = if (!target_was_set or std.mem.eql(u8, target, "native")) null else if (native_target) |t| t.triple else return usageError(stderr, "AOT requires a native target, not '{s}'", .{target});
        return @import("aot.zig").build(init, allocator, script_path, source, lib_paths.items, output, aot_target, options.release, emit_zig, stdout, stderr);
    }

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

    if (native_target) |t| return buildNative(init, allocator, t, options, script_path, source, output, runtime_path, stdout, stderr);
    const kind = wasm_kind.?;

    const runtime_file = try findRuntime(init, allocator, kind, runtime_path);
    defer allocator.free(runtime_file);
    const runtime = cwd.readFileAlloc(io, runtime_file, allocator, .limited(256 * 1024 * 1024)) catch |err| {
        try stderr.print("{s}: can't read the {s} runtime '{s}': {s}\n", .{ prog, if (kind == .web) "browser" else "WASI", runtime_file, @errorName(err) });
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
        try stderr.print("{s}: can't build on '{s}': {s}\n", .{ prog, runtime_file, why });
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

    try writeOutput(io, wasm_path, module, .default_file, stderr);
    if (kind == .wasi) {
        try stdout.print("Built {s} ({d} KiB, wasm32-wasi). Run it with: wasmtime --dir . {s}\n", .{ wasm_path, (module.len + 1023) / 1024, wasm_path });
        try stdout.flush();
        return;
    }

    const dir = std.fs.path.dirname(wasm_path);
    const loader_path = try std.fs.path.join(allocator, &.{ dir orelse ".", "fola.mjs" });
    defer allocator.free(loader_path);
    try writeOutput(io, loader_path, web_loader, .default_file, stderr);
    if (html_path) |page| {
        const html = try webPage(allocator, std.fs.path.basename(script_path), std.fs.path.basename(wasm_path));
        defer allocator.free(html);
        try writeOutput(io, page, html, .default_file, stderr);
    }
    try stdout.print("Built {s} ({d} KiB, web) and {s}", .{ wasm_path, (module.len + 1023) / 1024, loader_path });
    if (html_path) |page| try stdout.print(", with the page {s}", .{page});
    try stdout.print(".\nServe the directory over HTTP (e.g. `python3 -m http.server -d {s}`) and open {s}.\n", .{ dir orelse ".", if (html_path) |page| std.fs.path.basename(page) else "a page that imports fola.mjs" });
    try stdout.flush();
}

/// Build a standalone native executable for `t`: the runtime for it, with
/// the program appended (`native.bundle`), compressed with UPX first when
/// asked.
fn buildNative(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    t: native.Target,
    options: NativeOptions,
    script_path: []const u8,
    source: []const u8,
    output: ?[]const u8,
    runtime_path: ?[]const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const runtime_file = try findNativeRuntime(init, allocator, t, options.release, runtime_path);
    defer allocator.free(runtime_file);
    const runtime = cwd.readFileAlloc(io, runtime_file, allocator, .limited(512 * 1024 * 1024)) catch |err| {
        try stderr.print("{s}: can't read the {s} runtime '{s}': {s}\n", .{ prog, t.triple, runtime_file, @errorName(err) });
        if (runtime_path == null) try stderr.print("Build it with `zig build runtimes -Druntime-targets={s}`, or pass --runtime PATH.\n", .{t.triple});
        try stderr.flush();
        return err;
    };
    defer allocator.free(runtime);

    // The runtime must be a bare one for this target's OS.
    const why: ?[]const u8 = if (native.Format.detect(runtime)) |format|
        if (format != t.format()) "it is an executable for another operating system" else if (native.hasTrailer(runtime)) "it already contains a program; use a bare fola-runtime" else null
    else
        "it is not a native executable";
    if (why) |reason| {
        try stderr.print("{s}: can't build on '{s}': {s}\n", .{ prog, runtime_file, reason });
        try stderr.flush();
        return error.CompilationFailed;
    }

    const default_output = try defaultNativeOutput(allocator, script_path, t);
    defer allocator.free(default_output);
    const out_path = output orelse default_output;
    const name = std.fs.path.basename(script_path);

    var size: usize = undefined;
    if (options.upx) {
        // Compress the bare runtime, then append the program: the trailer
        // must stay the file's last bytes, outside what UPX rewrites.
        try writeOutput(io, out_path, runtime, .executable_file, stderr);
        try compressWithUpx(init, allocator, out_path, stderr);
        const packed_runtime = cwd.readFileAlloc(io, out_path, allocator, .limited(512 * 1024 * 1024)) catch |err| {
            try stderr.print("{s}: can't read back '{s}': {s}\n", .{ prog, out_path, @errorName(err) });
            try stderr.flush();
            return err;
        };
        defer allocator.free(packed_runtime);
        const tail = try native.trailer(allocator, name, source);
        defer allocator.free(tail);
        const exe = try std.mem.concat(allocator, u8, &.{ packed_runtime, tail });
        defer allocator.free(exe);
        try writeOutput(io, out_path, exe, .executable_file, stderr);
        size = exe.len;
    } else {
        const exe = native.bundle(allocator, runtime, name, source) catch |err| switch (err) {
            error.OutOfMemory => return err,
            // Ruled out above.
            error.NotAnExecutable, error.AlreadyBundled => unreachable,
        };
        defer allocator.free(exe);
        try writeOutput(io, out_path, exe, .executable_file, stderr);
        size = exe.len;
    }

    const run_hint = if (std.fs.path.dirname(out_path) == null) "./" else "";
    try stdout.print("Built {s} ({d} KiB, {s}{s}{s}{s}). Run it with: {s}{s}\n", .{
        out_path,
        (size + 1023) / 1024,
        t.triple,
        if (t.static) ", static" else "",
        if (options.release) ", release" else ", debug",
        if (options.upx) ", UPX" else "",
        run_hint,
        out_path,
    });
    try stdout.flush();
}

/// Run UPX on `path` in place.
fn compressWithUpx(init: std.process.Init, allocator: std.mem.Allocator, path: []const u8, stderr: *std.Io.Writer) !void {
    const upx = init.environ_map.get("FOLA_UPX") orelse "upx";
    const result = std.process.run(allocator, init.io, .{ .argv = &.{ upx, "--best", "-q", path } }) catch |err| {
        try stderr.print("{s}: can't run UPX ('{s}'): {s}. Install it (https://upx.github.io) or point $FOLA_UPX at it.\n", .{ prog, upx, @errorName(err) });
        try stderr.flush();
        return error.CompilationFailed;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        try stderr.print("{s}: UPX failed to compress '{s}':\n{s}", .{ prog, path, result.stderr });
        try stderr.flush();
        return error.CompilationFailed;
    }
}

/// Write `data` to `path`, creating the directories it goes in. An
/// existing file is replaced rather than rewritten, so its old permissions
/// don't stick and a running copy of it isn't disturbed.
fn writeOutput(io: std.Io, path: []const u8, data: []const u8, permissions: std.Io.File.Permissions, stderr: *std.Io.Writer) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(io, dir) catch |err| {
        try stderr.print("{s}: can't create '{s}': {s}\n", .{ prog, dir, @errorName(err) });
        try stderr.flush();
        return err;
    };
    cwd.deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => {
            try stderr.print("{s}: can't replace '{s}': {s}\n", .{ prog, path, @errorName(err) });
            try stderr.flush();
            return err;
        },
    };
    cwd.writeFile(io, .{ .sub_path = path, .data = data, .flags = .{ .permissions = permissions } }) catch |err| {
        try stderr.print("{s}: can't write '{s}': {s}\n", .{ prog, path, @errorName(err) });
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
    try stderr.print("{s}: ", .{prog});
    try stderr.print(fmt ++ "\n\n", args);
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

/// The native runtime for `t`: `--runtime`, else
/// `$FOLA_RUNTIME_DIR/TRIPLE/fola-runtime[-debug]`, else the same under
/// `lib/fola/runtime/` in the prefix the running executable is installed
/// in (`bin/folac` -> `lib/fola/runtime/`), where `zig build` puts them.
fn findNativeRuntime(init: std.process.Init, allocator: std.mem.Allocator, t: native.Target, release: bool, explicit: ?[]const u8) ![]u8 {
    if (explicit) |path| return allocator.dupe(u8, path);
    const file = try std.fmt.allocPrint(allocator, "{s}{s}", .{ native.runtimeName(release), t.exe_suffix });
    defer allocator.free(file);
    if (init.environ_map.get("FOLA_RUNTIME_DIR")) |dir| return std.fs.path.join(allocator, &.{ dir, t.triple, file });
    const bin = try std.process.executableDirPathAlloc(init.io, allocator);
    defer allocator.free(bin);
    const prefix = std.fs.path.dirname(bin) orelse bin;
    return std.fs.path.join(allocator, &.{ prefix, "lib", "fola", "runtime", t.triple, file });
}

/// `app.fola` -> `app` (`app.fola.out` for a script without an extension,
/// so it isn't overwritten), in the same directory.
fn defaultNativeOutput(allocator: std.mem.Allocator, script_path: []const u8, t: native.Target) ![]u8 {
    const ext = std.fs.path.extension(script_path);
    if (ext.len == 0) return std.fmt.allocPrint(allocator, "{s}.out{s}", .{ script_path, t.exe_suffix });
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ script_path[0 .. script_path.len - ext.len], t.exe_suffix });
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

test "build CLI: native output drops the extension" {
    const gpa = std.testing.allocator;
    const linux = try native.resolve("x86_64-linux", true);
    const a = try defaultNativeOutput(gpa, "dir/app.fola", linux);
    defer gpa.free(a);
    try std.testing.expectEqualStrings("dir/app", a);
    const b = try defaultNativeOutput(gpa, "app", linux);
    defer gpa.free(b);
    try std.testing.expectEqualStrings("app.out", b);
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
