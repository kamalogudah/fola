//! Entry point of the native runtime, `fola-runtime`: the interpreter
//! without the developer tools (the REPL, `build`, `doc`, `spec`), which
//! `folac` copies into standalone executables (see `compiler/native.zig`).
//!
//! It runs, in order of precedence:
//!
//!   * the program appended to its own file, passing every argument to the
//!     script as `ARGV`;
//!   * `-e <code>`, with the remaining arguments as `ARGV`;
//!   * `<script.fola> [args...]`.
//!
//! Evaluation matches `fola run` (see `main.zig`). The runtime links no
//! system library beyond libc (none at all when built for musl), so it
//! leaves out what needs one: FFI calls (libffi) are unavailable, and native
//! extensions and SQLite load only where the platform can `dlopen`.
const std = @import("std");
const builtin = @import("builtin");
const fola = @import("fola");

/// Read by `vm/ffi.zig` (as `@import("root")`): runtimes don't link libffi.
pub const fola_ffi = false;

const prism = fola.prism;
const ast = fola.ast;
const eval_mod = fola.eval;
const native = fola.native;

const usage =
    \\usage: fola-runtime <script.fola> [args...]
    \\       fola-runtime -e <code> [args...]
    \\
    \\The runtime folac builds standalone executables from:
    \\  folac -o app app.fola
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;

    var stdout_buffer: [4096]u8 = undefined;
    // Streaming, as in `main.zig`: children share stdout's offset.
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
    var embedded = false;

    if (embeddedPayload(io, arena) catch |err| {
        try stderr.print("fola: can't read the embedded program: {s}\n", .{@errorName(err)});
        return 1;
    }) |bytes| {
        const payload = fola.wasm.decodePayload(bytes) catch {
            try stderr.writeAll("fola: the embedded program is corrupt\n");
            return 1;
        };
        script_name = payload.name;
        source = payload.source;
        script_args = if (args.len > 0) args[1..] else &.{};
        embedded = true;
    } else if (args.len >= 3 and std.mem.eql(u8, args[1], "-e")) {
        script_name = "-e";
        source = args[2];
        script_args = args[3..];
    } else if (args.len >= 2 and !std.mem.eql(u8, args[1], "-h") and !std.mem.eql(u8, args[1], "--help")) {
        script_name = args[1];
        script_args = args[2..];
        source = std.Io.Dir.cwd().readFileAlloc(io, script_name, arena, .limited(64 * 1024 * 1024)) catch |err| {
            try stderr.print("fola: can't read '{s}': {s}\n", .{ script_name, @errorName(err) });
            return 1;
        };
    } else {
        try stderr.writeAll(usage);
        return if (args.len >= 2) 0 else 2;
    }

    const prism_arena = prism.pm_arena_new();
    defer prism.pm_arena_free(prism_arena);
    const root = prism.parse(prism_arena, source);

    var tree = ast.Ast.init(arena);
    defer tree.deinit();
    var trans = fola.translator.Translator.init(arena, &tree, source);
    defer trans.deinit();
    const program = fola.translator.translate(&trans, root);
    for (trans.errors.items) |diag| {
        try stderr.print("{s}:{d}:{d}: {s}\n", .{ script_name, diag.line, diag.column, diag.message });
    }

    var checker = fola.type_checker.Checker.init(arena);
    defer checker.deinit();
    if (!try checker.check(program)) {
        for (checker.diagnostics.items) |diag| {
            try stderr.print("{s}:{d}:{d}: type error: {s}\n", .{ script_name, diag.loc.line, diag.loc.column, diag.message });
        }
        return 1;
    }

    // The collecting heap, as in `fola run`: `FOLA_GC=0` turns it off,
    // `FOLA_GC_STATS=1` reports on exit, `FOLA_GC_STRESS=N` collects every
    // N allocations.
    const use_gc = fola.gc_heap.supported and !std.mem.eql(u8, init.environ_map.get("FOLA_GC") orelse "1", "0");
    const heap: ?*fola.gc_heap.Heap = if (use_gc) try fola.gc_heap.Heap.create(std.heap.smp_allocator, @frameAddress()) else null;
    defer if (heap) |h| h.destroy();
    if (heap) |h| {
        if (init.environ_map.get("FOLA_GC_STRESS")) |setting| h.stress_interval = std.fmt.parseInt(usize, setting, 10) catch 0;
    }
    defer if (heap) |h| if (init.environ_map.get("FOLA_GC_STATS") != null) {
        const stats = h.stats;
        stderr.print("gc: {d} collections, {d:.1} MiB freed, {d:.1} MiB peak\n", .{
            stats.collections,
            @as(f64, @floatFromInt(stats.bytes_freed)) / (1024.0 * 1024.0),
            @as(f64, @floatFromInt(stats.peak_bytes)) / (1024.0 * 1024.0),
        }) catch {};
    };
    var tracking: fola.profiler.TrackingAllocator = .{ .child = std.heap.smp_allocator };
    const rt = if (heap) |h| h.allocator() else tracking.allocator();

    var env = fola.env.Environment.init(rt, null);
    defer env.deinit();
    if (heap) |h| {
        env.objects_allocator = std.heap.smp_allocator;
        h.after_sweep = .{ .context = &env, .func = pruneObjectRegistry };
    }
    env.io = io;
    env.home_dir = init.environ_map.get("HOME");
    env.tmp_dir = init.environ_map.get("TMPDIR");
    env.time_zone = init.environ_map.get("TZ");
    env.environ = init.environ_map;
    env.argv = script_args;
    env.script_path = script_name;
    env.active_path = script_name;
    env.data_offset = fola.loader.dataOffsetOf(source, root);
    // An embedded program has no file for `DATA` to reopen.
    if (embedded) if (env.data_offset) |offset| {
        env.data_text = source[offset..];
    };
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
        try reportError(err, &env, script_name, stderr);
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

/// The program appended to this executable, or null for a bare runtime.
fn embeddedPayload(io: std.Io, arena: std.mem.Allocator) !?[]u8 {
    // On Linux, `/proc/self/exe` is the very file this process runs, even
    // if it has since been replaced or deleted (as a rebuild does); a path
    // could name a newer file or none.
    const file = if (builtin.os.tag == .linux)
        try std.Io.Dir.openFileAbsolute(io, "/proc/self/exe", .{})
    else
        try std.Io.Dir.openFileAbsolute(io, try std.process.executablePathAlloc(io, arena), .{});
    defer file.close(io);
    const len = try file.length(io);
    if (len < native.trailer_len) return null;
    var tail: [native.trailer_len]u8 = undefined;
    if (try file.readPositionalAll(io, &tail, len - native.trailer_len) != tail.len) return error.EndOfStream;
    const range = try native.payloadRange(len, &tail) orelse return null;
    const bytes = try arena.alloc(u8, std.math.cast(usize, range.len) orelse return error.InvalidPayload);
    if (try file.readPositionalAll(io, bytes, range.offset) != bytes.len) return error.EndOfStream;
    return bytes;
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

fn pruneObjectRegistry(context: *anyopaque, heap: *fola.gc_heap.Heap) void {
    const env: *fola.env.Environment = @ptrCast(@alignCast(context));
    env.pruneObjects(heap, struct {
        fn isLive(heap_context: *anyopaque, ptr: *const anyopaque) bool {
            const h: *fola.gc_heap.Heap = @ptrCast(@alignCast(heap_context));
            return h.isAllocated(ptr);
        }
    }.isLive);
}
