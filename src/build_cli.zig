//! `fola build`: compile a Fola program into a standalone WebAssembly
//! module (see `compiler/wasm.zig` for how the module is assembled).
const std = @import("std");
const fola = @import("fola");

const wasm = fola.wasm;

pub const usage =
    \\Usage: fola build [--target wasm32-wasi] [-o OUTPUT] [--runtime PATH] SCRIPT
    \\
    \\Compiles SCRIPT into a standalone WebAssembly module that runs on any
    \\WASI preview 1 host:
    \\
    \\  fola build --target wasm32-wasi -o app.wasm app.fola
    \\  wasmtime --dir . app.wasm [args...]
    \\
    \\Options:
    \\  --target TARGET   The target to compile for. Only wasm32-wasi (the
    \\                    default) is supported.
    \\  -o OUTPUT         Where to write the module (default: SCRIPT with a
    \\                    .wasm extension).
    \\  --runtime PATH    The WASI runtime to build on (default:
    \\                    $FOLA_WASM_RUNTIME, else fola-wasi.wasm next to the
    \\                    fola executable; build it with `zig build wasm`).
    \\
;

pub const supported_targets = [_][]const u8{ "wasm32-wasi", "wasm32-wasip1" };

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

    for (supported_targets) |t| {
        if (std.mem.eql(u8, t, target)) break;
    } else {
        try stderr.print("fola build: unsupported target '{s}' (supported: wasm32-wasi)\n", .{target});
        try stderr.flush();
        return error.InvalidUsage;
    }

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

    const runtime_file = try findRuntime(init, allocator, runtime_path);
    defer allocator.free(runtime_file);
    const runtime = cwd.readFileAlloc(io, runtime_file, allocator, .limited(256 * 1024 * 1024)) catch |err| {
        try stderr.print("fola build: can't read the WASI runtime '{s}': {s}\n", .{ runtime_file, @errorName(err) });
        if (runtime_path == null) try stderr.writeAll("Build it with `zig build wasm`, or pass --runtime PATH.\n");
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
    const out_path = output orelse default_output;
    cwd.writeFile(io, .{ .sub_path = out_path, .data = module }) catch |err| {
        try stderr.print("fola build: can't write '{s}': {s}\n", .{ out_path, @errorName(err) });
        try stderr.flush();
        return err;
    };
    try stdout.print("Built {s} ({d} KiB, wasm32-wasi). Run it with: wasmtime --dir . {s}\n", .{ out_path, (module.len + 1023) / 1024, out_path });
    try stdout.flush();
}

fn usageError(stderr: *std.Io.Writer, comptime fmt: []const u8, args: anytype) error{ InvalidUsage, WriteFailed } {
    try stderr.print("fola build: " ++ fmt ++ "\n\n", args);
    try stderr.writeAll(usage);
    try stderr.flush();
    return error.InvalidUsage;
}

/// `--runtime`, else `$FOLA_WASM_RUNTIME`, else `fola-wasi.wasm` beside
/// the running executable (where `zig build wasm` installs it).
fn findRuntime(init: std.process.Init, allocator: std.mem.Allocator, explicit: ?[]const u8) ![]u8 {
    if (explicit) |path| return allocator.dupe(u8, path);
    if (init.environ_map.get("FOLA_WASM_RUNTIME")) |path| return allocator.dupe(u8, path);
    const dir = try std.process.executableDirPathAlloc(init.io, allocator);
    defer allocator.free(dir);
    return std.fs.path.join(allocator, &.{ dir, "fola-wasi.wasm" });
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
