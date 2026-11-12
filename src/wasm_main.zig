//! Entry point of the WebAssembly runtime, `fola-wasi.wasm`: the Fola
//! interpreter built for `wasm32-wasi` (`zig build wasm`).
//!
//! It runs, in order of precedence:
//!
//!   * the program `fola build` embedded in it (see `compiler/wasm.zig`),
//!     passing every argument to the script as `ARGV`;
//!   * `-e <code>`, with the remaining arguments as `ARGV`;
//!   * `<script.fola> [args...]`, read through WASI, so its directory must
//!     be preopened (`wasmtime --dir .  fola-wasi.wasm app.fola`).
//!
//! Evaluation matches `fola run` (see `main.zig`), minus what WASI can't
//! offer: the collecting heap (it scans the native stack, and WebAssembly
//! keeps locals off the linear memory it could scan), threads, `fork`,
//! signals, sockets, and native code (FFI and extensions).
//!
//! The same file is the browser runtime, `fola-web.wasm` (`zig build web`),
//! when built with `runtime_options.js`: that turns on the `JS` module's
//! bridge to the page (`vm/js.zig`) and exports `fola_js_callback`, through
//! which JavaScript calls Fola blocks. The interpreter then outlives `main`:
//! its state stays in place after the program finishes, so event listeners
//! and timers the program registered keep running Fola code.
const std = @import("std");
const fola = @import("fola");

/// Read by `vm/js.zig` (as `@import("root")`): whether to talk to a
/// JavaScript host.
pub const fola_js_bridge = @import("runtime_options").js;
const browser = fola_js_bridge;

comptime {
    if (browser) @export(&jsCallback, .{ .name = "fola_js_callback" });
}

fn jsCallback(id: i32, args: i32) callconv(.c) i32 {
    return fola.eval.jsInvokeCallback(id, args);
}

const prism = fola.prism;
const ast = fola.ast;
const eval_mod = fola.eval;

// The payload hooks. A bare runtime has no program; `fola build` swaps in
// bodies returning its size and copying it out of a passive data segment.
// The placeholders must look, to the optimizer, like what they become: a
// size it can't predict (a volatile read) and a copy that may write any
// amount through `dest` (a loop over that size). Otherwise LLVM proves the
// placeholder copy writes nothing and treats the buffer as still undefined
// after the call. `.never_inline` keeps each call a real call to the
// function `fola build` rewrites.
var placeholder_payload: [0]u8 = .{};
var placeholder_len: u32 = 0;

export fn fola_payload_size() u32 {
    return @as(*volatile u32, &placeholder_len).*;
}

export fn fola_payload_copy(dest: [*]u8) void {
    const len = @as(*volatile u32, &placeholder_len).*;
    const src: [*]volatile u8 = &placeholder_payload;
    for (0..len) |i| dest[i] = src[i];
}

const usage =
    \\usage: fola-wasi.wasm <script.fola> [args...]
    \\       fola-wasi.wasm -e <code> [args...]
    \\
    \\Run a Fola script in a WASI runtime, e.g.
    \\  wasmtime --dir . fola-wasi.wasm app.fola
    \\or compile one into a standalone module with
    \\  fola build --target wasm32-wasi app.fola -o app.wasm
    \\
;

// Output, and what reporting an error needs, outlive `main` in the browser
// runtime, where callbacks print after the program has finished.
var stdout_buffer: [4096]u8 = undefined;
var stdout_writer: std.Io.File.Writer = undefined;
var stderr_buffer: [1024]u8 = undefined;
var stderr_writer: std.Io.File.Writer = undefined;
var program_env: ?*fola.env.Environment = null;
var program_name: []const u8 = "fola";

pub fn main(init: std.process.Init) !u8 {
    if (!browser) return run(init);
    // The browser runtime never returns from `main`: it ends the program
    // with `proc_exit`, which the loader implements by throwing. Nothing
    // after that call runs, so the start code never frees what it handed
    // `main` (the arena holding the arguments and the payload, the `Io`
    // instance, the environment map), and the shadow stack keeps its
    // frame. Callbacks from the page then run against all of it intact.
    const status = run(init) catch |err| status: {
        std.log.err("{t}", .{err});
        break :status 1;
    };
    std.process.exit(status);
}

var tracking_allocator: fola.profiler.TrackingAllocator = undefined;

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    // Values the script creates live for the whole run (there is no
    // collector here), so allocate them from libc's malloc, which reuses
    // what the interpreter frees itself. The wrapper reports allocations to
    // `Profile`'s memory profiler. It lives for the whole run: JavaScript
    // callbacks keep allocating through `rt` after `run` returns.
    tracking_allocator = .{ .child = std.heap.c_allocator };
    const rt = tracking_allocator.allocator();

    stdout_writer = .initStreaming(.stdout(), io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    stderr_writer = .initStreaming(.stderr(), io, &stderr_buffer);
    const stderr = &stderr_writer.interface;
    defer stderr.flush() catch {};

    const args = try init.minimal.args.toSlice(arena);

    var script_name: []const u8 = undefined;
    var source: []const u8 = undefined;
    var script_args: []const []const u8 = undefined;

    const payload_size = @call(.never_inline, fola_payload_size, .{});
    if (payload_size > 0) {
        const bytes = try arena.alloc(u8, payload_size);
        @call(.never_inline, fola_payload_copy, .{bytes.ptr});
        const payload = fola.wasm.decodePayload(bytes) catch {
            try stderr.writeAll("fola: the embedded program is corrupt\n");
            return 1;
        };
        script_name = payload.name;
        source = payload.source;
        script_args = if (args.len > 0) args[1..] else &.{};
    } else if (args.len >= 3 and std.mem.eql(u8, args[1], "-e")) {
        script_name = "-e";
        source = args[2];
        script_args = args[3..];
    } else if (args.len >= 2 and !std.mem.eql(u8, args[1], "-h") and !std.mem.eql(u8, args[1], "--help")) {
        script_name = args[1];
        script_args = args[2..];
        const at = fola.wasi.resolve(script_name);
        source = at.dir.readFileAlloc(io, at.path, arena, .limited(64 * 1024 * 1024)) catch |err| {
            try stderr.print("fola: can't read '{s}': {s} (is its directory preopened, e.g. `--dir .`?)\n", .{ script_name, @errorName(err) });
            return 1;
        };
    } else {
        try stderr.writeAll(usage);
        return if (args.len >= 2) 0 else 2;
    }

    // In the browser runtime the program's state is never freed: closures
    // the page holds as listeners point into the tree and the environment.
    const prism_arena = prism.pm_arena_new();
    defer if (!browser) prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    const tree = try rt.create(ast.Ast);
    tree.* = ast.Ast.init(rt);
    defer if (!browser) {
        tree.deinit();
        rt.destroy(tree);
    };
    var trans = fola.translator.Translator.init(rt, tree, source);
    defer if (!browser) trans.deinit();
    const program = fola.translator.translate(&trans, root);
    for (trans.errors.items) |diag| {
        try stderr.print("{s}:{d}:{d}: {s}\n", .{ script_name, diag.line, diag.column, diag.message });
    }

    var checker = fola.type_checker.Checker.init(rt);
    defer checker.deinit();
    if (!try checker.check(program)) {
        for (checker.diagnostics.items) |diag| {
            try stderr.print("{s}:{d}:{d}: type error: {s}\n", .{ script_name, diag.loc.line, diag.loc.column, diag.message });
        }
        return 1;
    }

    const env = try rt.create(fola.env.Environment);
    env.* = fola.env.Environment.init(rt, null);
    defer if (!browser) {
        env.deinit();
        rt.destroy(env);
    };
    env.io = io;
    env.home_dir = init.environ_map.get("HOME");
    env.tmp_dir = init.environ_map.get("TMPDIR");
    env.time_zone = init.environ_map.get("TZ");
    env.environ = init.environ_map;
    env.argv = script_args;
    env.script_path = script_name;
    env.active_path = script_name;
    env.data_offset = fola.loader.dataOffsetOf(source, root);
    if (init.environ_map.get("FOLALIB")) |folalib| {
        var lib_paths: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, folalib, ':');
        while (it.next()) |dir| try lib_paths.append(arena, dir);
        env.lib_paths = lib_paths.items;
    }
    fola.loader.install(env);

    program_env = env;
    program_name = script_name;
    if (browser) {
        fola.js.session = .{ .allocator = rt, .writer = stdout, .report = reportCallbackError };
        fola.js.active = true;
    }
    defer fola.js.active = false;

    if (eval_mod.eval(program, env, rt, stdout)) |_| {} else |err| if (err != error.ThreadKilled) {
        eval_mod.runExitTrap(env, rt, stdout) catch {};
        try stdout.flush();
        try reportError(err, env, script_name, stderr);
        return 1;
    }
    eval_mod.runExitTrap(env, rt, stdout) catch |err| {
        try stdout.flush();
        try stderr.print("{s}: {s}\n", .{ script_name, eval_mod.errorMessage(err) });
        return 1;
    };
    try stdout.flush();
    return 0;
}

/// Print an error that escaped the program, as `fola run` does.
fn reportError(err: fola.eval.EvalError, env: *fola.env.Environment, script_name: []const u8, stderr: *std.Io.Writer) !void {
    switch (err) {
        error.RaisedException => {
            const message = switch (env.pending_exception) {
                .object => |o| if (o.ivars.get("@message")) |m| switch (m) {
                    .string => |s| s,
                    else => o.class.name,
                } else o.class.name,
                else => "unhandled exception",
            };
            try stderr.print("{s}: {s}\n", .{ script_name, message });
            if (env.pending_exception == .object) {
                if (env.pending_exception.object.ivars.get("@backtrace")) |trace| {
                    if (trace == .array) for (trace.array.items) |entry| {
                        if (entry == .string) try stderr.print("\tfrom {s}\n", .{entry.string});
                    };
                }
            }
        },
        error.Thrown => try stderr.print("{s}: uncaught throw\n", .{script_name}),
        else => try stderr.print("{s}: {s}\n", .{ script_name, eval_mod.errorMessage(err) }),
    }
}

/// An exception escaped a Fola block JavaScript called from the event loop
/// (a listener, a timer): report it and let the page carry on.
fn reportCallbackError(err: anyerror) void {
    const env = program_env orelse return;
    stdout_writer.interface.flush() catch {};
    const stderr = &stderr_writer.interface;
    // Callbacks fail with the interpreter's own errors (`jsInvokeCallback`).
    reportError(@errorCast(err), env, program_name, stderr) catch {};
    stderr.flush() catch {};
    env.pending_exception = .nil;
    env.current_exception = .nil;
}
