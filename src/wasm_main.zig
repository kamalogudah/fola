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
const std = @import("std");
const fola = @import("fola");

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

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    // Values the script creates live for the whole run (there is no
    // collector here), so allocate them from libc's malloc, which reuses
    // what the interpreter frees itself.
    const rt = std.heap.c_allocator;

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer: std.Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buffer);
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

    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var tree = ast.Ast.init(rt);
    defer tree.deinit();
    var trans = fola.translator.Translator.init(rt, &tree, source);
    defer trans.deinit();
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

    var env = fola.env.Environment.init(rt, null);
    defer env.deinit();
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
    fola.loader.install(&env);

    if (eval_mod.eval(program, &env, rt, stdout)) |_| {} else |err| if (err != error.ThreadKilled) {
        eval_mod.runExitTrap(&env, rt, stdout) catch {};
        try stdout.flush();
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
        return 1;
    }
    eval_mod.runExitTrap(&env, rt, stdout) catch |err| {
        try stdout.flush();
        try stderr.print("{s}: {s}\n", .{ script_name, eval_mod.errorMessage(err) });
        return 1;
    };
    try stdout.flush();
    return 0;
}
